import Foundation

/// Feature values for this device, with a client key: the API evaluates the rules and answers only this device's values
/// (never the rules, nor anyone else's), kept on the device so the next start reads them at once, even offline. Read with
/// a typed getter and a fallback; reading a value an experiment gave reports the exposure, once per variant.
///
/// On start, the values kept from the last run (when they were this device's and this user's) are served at once, then
/// read from the API. They are read again every ``Options/refreshInterval`` (5 minutes), when the app comes back to the
/// screen and they are over ``Options/foregroundAfter`` (a minute) old, when the user or the attributes change, and on
/// ``refresh()``. A read that fails keeps the values held, and nothing it does throws. A read whose answer comes after
/// the user or the attributes changed is made again, so one user's values never reach another; a change of user drops
/// the values held at once (the getters answer their fallback) until the new user's are read.
///
/// It is safe to use from any thread or task. Reads run in background tasks, so ``onChange(_:)`` listeners are called
/// off the main actor. Use it in apps; on a server, with a server key, use ``LocalExperiments``.
///
/// ```swift
/// let client = try ViaVeritas(key: "vvpk_live_…")
/// let flags = try Experiments(client: client)
/// await flags.ready()                                    // the first read, or 3 s with the values kept
///
/// if flags.bool("new-checkout", default: false) { showNewCheckout() }
/// let label = flags.string("button-label", default: "Buy")
/// flags.onChange { keys in Task { @MainActor in render() } }
/// flags.track("purchase", amount: 24.9)
/// ```
public final class Experiments: @unchecked Sendable {
    /// How often values are read again.
    public struct Options {
        /// Values are read again this often while the app is open (seconds, 5 minutes); 0 reads them only on start, on
        /// ``Experiments/refresh()``, on coming back to the screen and when the user or the attributes change.
        public var refreshInterval: TimeInterval = 300
        /// Coming back to the screen reads the values again when they are older than this (seconds, a minute).
        public var foregroundAfter: TimeInterval = 60
        /// Makes the options.
        ///
        /// - Parameters:
        ///   - refreshInterval: Values are read again this often (seconds); 0 for never on a timer.
        ///   - foregroundAfter: Coming back reads them again when they are older than this (seconds).
        public init(refreshInterval: TimeInterval = 300, foregroundAfter: TimeInterval = 60) {
            self.refreshInterval = refreshInterval
            self.foregroundAfter = foregroundAfter
        }
    }

    /// The app's connection this reads through, and whose events it queues.
    public let client: ViaVeritas
    private let options: Options
    private let lock = NSLock()
    private var features: [String: Evaluation] = [:]
    private var version: String?
    private var readAt = Date.distantPast
    private var exposed = Set<String>()
    private var cleanup: [() -> Void] = []
    private var timer: Task<Void, Never>?
    private var loading: Task<Void, Never>?
    private var started: Task<Void, Never>!
    private var generation = 0
    private var user: String?
    private let listeners = Listeners()
    private static let tries = 5

    /// Starts reading the device's values: the kept ones at once, then the API's. Nothing waits for it; ``ready(timeout:)``
    /// does.
    ///
    /// - Parameters:
    ///   - client: The app's connection, made with a client key (`vvpk_…`).
    ///   - options: How often values are read again.
    /// - Throws: ``ViaVeritasError`` (status 0) when the client's key is a server key: a server evaluates with
    ///   ``LocalExperiments``.
    public init(client: ViaVeritas, options: Options = Options()) throws {
        guard client.keyKind == .client else { throw ViaVeritasError(message: "Experiments takes a client key (vvpk_…); a server key evaluates with LocalExperiments", status: 0, code: nil, retryAfter: nil) }
        self.client = client
        self.options = options
        user = client.userId
        restore()
        cleanup.append(client.onContextChange { [weak self] in self?.contextChanged() })
        cleanup.append(client.onForeground { [weak self] in
            guard let self else { return }
            self.lock.lock(); let old = Date().timeIntervalSince(self.readAt) > self.options.foregroundAfter; self.lock.unlock()
            if old { self.refreshInBackground() }
        })
        if options.refreshInterval > 0 {
            let interval = UInt64(options.refreshInterval * 1_000_000_000)
            timer = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: interval)
                    await self?.refresh()
                }
            }
        }
        started = Task { [weak self] in await self?.refresh() }
    }

    deinit { timer?.cancel() }

    /// Waits for the first read from the API, at most `timeout` seconds; the values kept from last time serve meanwhile.
    ///
    /// Calling it is optional: the getters answer at once, with the values kept or the fallback. Wait for it before
    /// reading a value that must not change on screen (a first screen's layout). It returns even when the read fails.
    ///
    /// ```swift
    /// await flags.ready()
    /// render(layout: flags.string("home-layout", default: "grid"))
    /// ```
    ///
    /// - Parameter timeout: How long to wait at most (seconds, 3).
    public func ready(timeout: TimeInterval = 3) async {
        let first = started!
        await within(timeout, otherwise: ()) { await first.value }
    }

    /// Reads the values again now, without waiting for the interval. A call made while a read is under way shares it,
    /// and gets the values of the user and attributes set when it returns. On failure the values held stay, and the
    /// failure is logged.
    public func refresh() async {
        let task = lock.sync { () -> Task<Void, Never> in
            if let loading { return loading }
            let task = Task {
                await self.load()
                self.lock.sync { self.loading = nil }
            }
            loading = task
            return task
        }
        await task.value
    }

    private func refreshInBackground() { Task { await self.refresh() } }

    private func contextChanged() {
        let dropped = lock.sync { () -> [String] in
            generation += 1
            let now = client.userId
            guard now != user else { return [] }
            user = now
            defer { features = [:]; version = nil }
            return features.keys.sorted()
        }
        listeners.emit(dropped)
        refreshInBackground()
    }

    private func load() async {
        do {
            for _ in 0..<Self.tries {
                let asked = lock.sync { generation }
                let context = client.context()
                let response = try await client.request("POST", "experiments/v1/evaluate", body: .object(["context": .object(context)]))
                guard let body = response.body?.objectValue else { return }
                let features = (body["features"]?.objectValue ?? [:]).compactMapValues(Evaluation.init(json:))
                let version = body["version"]?.stringValue
                guard apply(features, version, readAt: asked) else { continue }
                let user = context["user_id"]?.stringValue
                let kept: JSONValue = [
                    "device_id": .string(client.deviceId), "user_id": user.map(JSONValue.string) ?? .null,
                    "version": version.map(JSONValue.string) ?? .null, "features": .object(features.mapValues(\.json)),
                ]
                if let data = try? kept.data(), let text = String(data: data, encoding: .utf8) { client.storage.set(client.storageKey("experiments"), text) }
                return
            }
            client.logger.warn("the user or the attributes kept changing during each read; keeping the values held")
        } catch {
            client.logger.warn("could not read the feature values; keeping those held: \(error)")
        }
    }

    private func restore() {
        guard let text = client.storage.get(client.storageKey("experiments")), let data = text.data(using: .utf8),
              let kept = (try? JSONValue.parse(data))?.objectValue, kept["device_id"]?.stringValue == client.deviceId,
              kept["user_id"]?.stringValue == user else { return }
        apply((kept["features"]?.objectValue ?? [:]).compactMapValues(Evaluation.init(json:)), kept["version"]?.stringValue)
    }

    /// Holds `next` as the values; for a read (`asked`, the context's generation it was asked at), only when the context
    /// is still the one it was asked for.
    @discardableResult
    private func apply(_ next: [String: Evaluation], _ nextVersion: String?, readAt asked: Int? = nil) -> Bool {
        let changed = lock.sync { () -> [String]? in
            if let asked {
                guard asked == generation else { return nil }
                readAt = Date()
            }
            let keys = Set(next.keys).union(features.keys)
            defer { features = next; version = nextVersion }
            return keys.filter { next[$0] != features[$0] }.sorted()
        }
        guard let changed else { return false }
        listeners.emit(changed)
        return true
    }

    /// How a feature was decided for this device, without reporting an exposure: for debugging, or to show which
    /// variant a device is in.
    ///
    /// ``Evaluation/reason`` says why: `override` (a test device), `disabled` (the feature is off), `prerequisite`
    /// (another feature it needs didn't match), `force`, `rollout` or `experiment` (the rule ``Evaluation/ruleId`` took
    /// the device), `default` (no rule did), `quota` (the organization's monthly devices ran out: the default), or
    /// `unknown` (no such feature). An experiment's also names ``Evaluation/experimentId`` and ``Evaluation/variant``.
    ///
    /// - Parameter key: The feature's key.
    /// - Returns: The evaluation, or nil before the first read, or for a key the API didn't answer.
    public func evaluation(_ key: String) -> Evaluation? { lock.lock(); defer { lock.unlock() }; return features[key] }

    /// Every value held, by feature key, without reporting exposures.
    ///
    /// - Returns: The values; empty before the first read.
    public func all() -> [String: JSONValue] { lock.lock(); defer { lock.unlock() }; return features.mapValues { $0.value ?? .null } }

    /// The version of the app's rules the values came from; nil before the first read.
    public var rulesetVersion: String? { lock.lock(); defer { lock.unlock() }; return version }
    /// A number that goes up each time any value changes: what a UI's state can compare.
    public var revision: Int { listeners.revision }

    private func read(_ key: String) -> JSONValue? {
        lock.lock()
        let evaluation = features[key]
        var report = false
        if let evaluation, evaluation.reason == "experiment", let experiment = evaluation.experimentId, let variant = evaluation.variant {
            report = exposed.insert("\(key):\(experiment):\(variant)").inserted
        }
        lock.unlock()
        if report, let evaluation {
            client.enqueue(eventsRoute, exposureEvent(key, evaluation).merging(eventDevice(client.attributes)) { own, _ in own })
        }
        return evaluation?.value
    }

    /// A feature's value for this device as yes or no: a feature flag.
    ///
    /// Answers at once from the values held, never waiting for the API. When the value came from an experiment, the
    /// first read of each variant reports an exposure (what the experiment's results count); reading it again doesn't.
    ///
    /// ```swift
    /// if flags.bool("new-checkout", default: false) { showNewCheckout() }
    /// ```
    ///
    /// - Parameters:
    ///   - key: The feature's key, as the portal shows it.
    ///   - fallback: What to answer when the value is missing (before the first read, an unknown key, null) or isn't a
    ///     boolean.
    /// - Returns: The feature's value, or `fallback`.
    public func bool(_ key: String, default fallback: Bool) -> Bool { Read.bool(read(key), fallback) }

    /// A feature's value for this device as text: remote config, a variant's label.
    ///
    /// Answers at once from the values held; an experiment's value reports its exposure once per variant, as
    /// ``bool(_:default:)`` does.
    ///
    /// - Parameters:
    ///   - key: The feature's key.
    ///   - fallback: What to answer when the value is missing, null, or isn't text.
    /// - Returns: The feature's value, or `fallback`.
    public func string(_ key: String, default fallback: String) -> String { Read.string(read(key), fallback) }

    /// A feature's value for this device as a number: a limit, a price, a delay.
    ///
    /// Answers at once from the values held; an experiment's value reports its exposure once per variant, as
    /// ``bool(_:default:)`` does.
    ///
    /// - Parameters:
    ///   - key: The feature's key.
    ///   - fallback: What to answer when the value is missing, null, or isn't a finite number.
    /// - Returns: The feature's value, or `fallback`.
    public func number(_ key: String, default fallback: Double) -> Double { Read.number(read(key), fallback) }

    /// A feature's value for this device as any JSON value: an object, a list, or a scalar, as it is.
    ///
    /// Answers at once from the values held; an experiment's value reports its exposure once per variant, as
    /// ``bool(_:default:)`` does.
    ///
    /// ```swift
    /// let onboarding = flags.json("onboarding", default: ["steps": 3])
    /// ```
    ///
    /// - Parameters:
    ///   - key: The feature's key.
    ///   - fallback: What to answer when the value is missing or `.null`.
    /// - Returns: The feature's value, or `fallback`.
    public func json(_ key: String, default fallback: JSONValue) -> JSONValue { Read.json(read(key), fallback) }

    /// Listens for values changing: after a read from the API. The values kept from last time are restored in the
    /// initializer, before any listener can be added.
    ///
    /// - Parameter listener: Called with the keys whose values (or how they were decided) changed, sorted, from the
    ///   task the read ran in (not the main actor).
    /// - Returns: A closure that stops listening.
    @discardableResult
    public func onChange(_ listener: @escaping ([String]) -> Void) -> () -> Void { listeners.add(listener) }

    /// Records an event the app's metrics count (`purchase`, `signup`), sent with the next batch.
    ///
    /// The event carries the device's id, the user's id, the time, and the device's `platform`, `app_version`,
    /// `os_version`, `language` and `country` (never the app's own attributes).
    ///
    /// ```swift
    /// flags.track("purchase", amount: 24.9, properties: ["sku": "A-1"])
    /// ```
    ///
    /// - Parameters:
    ///   - name: The event's name, as the experiment's metrics name it: 1 to 128 characters (UTF-16 code units). A
    ///     longer one is cut to 128 on a character boundary; an empty one is sent, and the API refuses it.
    ///   - amount: What Sum and Average metrics add up (a price, a duration); sent only when finite.
    ///   - properties: Details of the event: the first 50 by name that the API takes are sent, each a name of 1 to 64
    ///     characters and a value that is text (up to 1024 characters), a finite number, yes or no, or `.null`; any
    ///     other is left out.
    public func track(_ name: String, amount: Double? = nil, properties: [String: JSONValue] = [:]) {
        client.enqueue(eventsRoute, trackEvent(name, amount: amount, properties: properties).merging(eventDevice(client.attributes)) { own, _ in own })
    }

    /// Sets who uses the device from now on, and tells the API: the values are read again for them, and an `identify`
    /// event links the device to the user.
    ///
    /// Call it when a user signs in, and with nil when they sign out (the values are read again; no event is sent).
    ///
    /// - Parameter userId: The signed-in user's id, or nil.
    public func identify(_ userId: String?) {
        client.setUserId(userId)
        if let userId { client.enqueue(eventsRoute, ["type": "identify", "user_id": .string(userId)].merging(eventDevice(client.attributes)) { own, _ in own }) }
    }

    /// Stops reading values: the interval, and listening to the client. The values held still answer, and the client
    /// goes on (``ViaVeritas/close()`` sends what waits).
    public func close() {
        timer?.cancel()
        lock.lock(); let all = cleanup; cleanup = []; lock.unlock()
        all.forEach { $0() }
    }
}
