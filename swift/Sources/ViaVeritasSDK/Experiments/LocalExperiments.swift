import Foundation

/// Feature values evaluated on a server, with a server key: the app's whole ruleset is downloaded (`ETag`, 304 while
/// unchanged) and every device evaluated here, with the same engine and test vectors as the API. Each device evaluated is
/// told to the API once a day (an `identify` event), which is how a server's devices count toward the month's.
///
/// Every call takes the device it is for, so one instance serves every device, from any thread or task. Reading a value
/// counts the device (one `identify` event per device a UTC day) and reports an experiment's exposure once per device,
/// feature, experiment and variant. Before the first download every getter answers its default. Never ship a server
/// key in an app.
///
/// A device's context is a dictionary of its attributes. Nothing is filled in for it: not the client's own attributes,
/// not the API's `platform` or `country`. Give each device what its rules target: `device_id` (required: what buckets it
/// and counts it), `user_id`, `platform`, `country`, `language`, `app_version`, `os_version` and the app's own.
///
/// The `device_id` must be an id your server issued or authenticated, never one a request makes up: every new one counts
/// toward the organization's monthly devices. Without one that is text of 1 to 255 characters the value is still
/// answered, but nothing is counted, remembered or reported for it, and its tracked events are dropped. A `user_id` goes
/// with events only when it is text of 1 to 255 characters.
///
/// ```swift
/// let flags = try LocalExperiments(client: try ViaVeritas(key: serverKey))
/// await flags.ready()
///
/// let device: [String: JSONValue] = ["device_id": .string(deviceId), "user_id": .string(userId), "country": "GR"]
/// if flags.bool("new-checkout", default: false, context: device) { renderNewCheckout() }
/// flags.track(device, "purchase", amount: 24.9)
/// ```
public final class LocalExperiments: @unchecked Sendable {
    /// The app's connection this downloads through, and whose events it queues.
    public let client: ViaVeritas
    private let lock = NSLock()
    private var ruleset: Ruleset?
    private var version: String?
    private var exposed = Set<String>()
    private var seen = Set<String>()
    private var seenDay = ""
    private var timer: Task<Void, Never>?
    private var started: Task<Void, Never>!
    private let listeners = Listeners()
    private static let seenMax = 50_000

    /// Starts downloading the app's rules. Nothing waits for it; ``ready(timeout:)`` does.
    ///
    /// - Parameters:
    ///   - client: The app's connection, made with a server key (`vvsk_…`).
    ///   - refreshInterval: The rules are asked for again this often (seconds, 30), answered `304` while they haven't
    ///     changed; 0 asks only on start and on ``refresh()``.
    /// - Throws: ``ViaVeritasError`` (status 0) when the client's key is a client key: an app reads its values with
    ///   ``Experiments``.
    public init(client: ViaVeritas, refreshInterval: TimeInterval = 30) throws {
        guard client.keyKind == .server else { throw ViaVeritasError(message: "LocalExperiments takes a server key (vvsk_…); never ship one in an app", status: 0, code: nil, retryAfter: nil) }
        self.client = client
        if refreshInterval > 0 {
            let interval = UInt64(refreshInterval * 1_000_000_000)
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

    /// Waits for the first download of the rules, at most `timeout` seconds. Until it lands every getter answers its
    /// default, so wait for it before serving. It returns even when the download fails.
    ///
    /// - Parameter timeout: How long to wait at most (seconds, 5).
    public func ready(timeout: TimeInterval = 5) async {
        let first = started!
        await within(timeout, otherwise: ()) { await first.value }
    }

    /// Asks for the rules again now, without waiting for the interval. On failure, or a ruleset format this SDK doesn't
    /// know, the rules held stay, and the failure is logged.
    public func refresh() async {
        do {
            let held = lock.sync { version }
            let response = try await client.request("GET", "experiments/v1/config", etag: held)
            guard response.status != 304, let body = response.body?.objectValue, let raw = body["ruleset"] else { return }
            guard let next = Ruleset(json: raw) else {
                client.logger.warn("could not read the ruleset downloaded (its format or a value); keeping the one held")
                return
            }
            let keys = lock.sync { () -> Set<String> in
                defer { ruleset = next; version = body["version"]?.stringValue }
                return Set(next.features.keys).union(ruleset.map { Array($0.features.keys) } ?? [])
            }
            listeners.emit(keys.sorted())
        } catch {
            client.logger.warn("could not download the ruleset; keeping the one held: \(error)")
        }
    }

    /// The version of the rules held; nil before the first download.
    public var rulesetVersion: String? { lock.lock(); defer { lock.unlock() }; return version }
    /// A number that goes up each time new rules arrive.
    public var revision: Int { listeners.revision }

    /// How a feature is decided for a device, without counting the device or reporting an exposure: for debugging, or
    /// to show which variant a device is in. See ``Experiments/evaluation(_:)`` for what each reason means.
    ///
    /// - Parameters:
    ///   - key: The feature's key.
    ///   - context: The device.
    /// - Returns: The evaluation; `unknown` with a nil value before the rules are held or for an unknown key.
    public func evaluate(_ key: String, _ context: [String: JSONValue]) -> Evaluation {
        lock.lock(); let held = ruleset; lock.unlock()
        guard let held else { return Evaluation(value: nil, reason: "unknown") }
        return evaluateFeature(held, key, context)
    }

    private func read(_ key: String, _ context: [String: JSONValue]) -> JSONValue? {
        let evaluation = evaluate(key, context)
        guard isEventDeviceId(context["device_id"]), case let .string(deviceId) = context["device_id"] else { return evaluation.value }
        let day = String(ISO8601DateFormatter().string(from: Date()).prefix(10))
        lock.lock()
        if day != seenDay || seen.count >= Self.seenMax { seen = []; seenDay = day }
        let first = seen.insert(deviceId).inserted
        var report = false
        if evaluation.reason == "experiment", let experiment = evaluation.experimentId, let variant = evaluation.variant {
            if exposed.count >= Self.seenMax { exposed = [] }
            report = exposed.insert("\(deviceId):\(key):\(experiment):\(variant)").inserted
        }
        lock.unlock()
        if first { client.enqueue(eventsRoute, (["type": "identify"] as QueuedEvent).merging(device(context)) { own, _ in own }) }
        if report { client.enqueue(eventsRoute, exposureEvent(key, evaluation).merging(device(context)) { own, _ in own }) }
        return evaluation.value
    }

    private func device(_ context: [String: JSONValue]) -> QueuedEvent {
        var out = eventDevice(context)
        out["device_id"] = context["device_id"]
        if isEventUserId(context["user_id"]) { out["user_id"] = context["user_id"] }
        return out
    }

    /// A feature's value for a device as yes or no: a feature flag, evaluated here with the rules held.
    ///
    /// Reading counts the device (an `identify` event the first time it is seen each UTC day) and, when the value came
    /// from an experiment, reports the exposure once per device, feature, experiment and variant.
    ///
    /// ```swift
    /// if flags.bool("new-checkout", default: false, context: ["device_id": .string(deviceId), "country": "GR"]) { … }
    /// ```
    ///
    /// - Parameters:
    ///   - key: The feature's key, as the portal shows it.
    ///   - fallback: What to answer when the value is missing (before the first download, an unknown key, null) or
    ///     isn't a boolean.
    ///   - context: The device it is for.
    /// - Returns: The feature's value, or `fallback`.
    public func bool(_ key: String, default fallback: Bool, context: [String: JSONValue]) -> Bool { Read.bool(read(key, context), fallback) }

    /// A feature's value for a device as text. Counts the device and reports an experiment's exposure as
    /// ``bool(_:default:context:)`` does.
    ///
    /// - Parameters:
    ///   - key: The feature's key.
    ///   - fallback: What to answer when the value is missing, null, or isn't text.
    ///   - context: The device it is for.
    /// - Returns: The feature's value, or `fallback`.
    public func string(_ key: String, default fallback: String, context: [String: JSONValue]) -> String { Read.string(read(key, context), fallback) }

    /// A feature's value for a device as a number. Counts the device and reports an experiment's exposure as
    /// ``bool(_:default:context:)`` does.
    ///
    /// - Parameters:
    ///   - key: The feature's key.
    ///   - fallback: What to answer when the value is missing, null, or isn't a finite number.
    ///   - context: The device it is for.
    /// - Returns: The feature's value, or `fallback`.
    public func number(_ key: String, default fallback: Double, context: [String: JSONValue]) -> Double { Read.number(read(key, context), fallback) }

    /// A feature's value for a device as any JSON value, as it is. Counts the device and reports an experiment's
    /// exposure as ``bool(_:default:context:)`` does.
    ///
    /// - Parameters:
    ///   - key: The feature's key.
    ///   - fallback: What to answer when the value is missing or `.null`.
    ///   - context: The device it is for.
    /// - Returns: The feature's value, or `fallback`.
    public func json(_ key: String, default fallback: JSONValue, context: [String: JSONValue]) -> JSONValue { Read.json(read(key, context), fallback) }

    /// Listens for new rules arriving.
    ///
    /// - Parameter listener: Called with every feature's key, those before and after, sorted, since any device's value
    ///   may have changed; called from the task the download ran in.
    /// - Returns: A closure that stops listening.
    @discardableResult
    public func onChange(_ listener: @escaping ([String]) -> Void) -> () -> Void { listeners.add(listener) }

    /// Records an event of a device that the app's metrics count (`purchase`, `signup`), sent with the next batch.
    ///
    /// - Parameters:
    ///   - context: The device it happened on; its `device_id`, `user_id`, `platform`, `app_version`, `os_version`,
    ///     `language` and `country` go with the event. Without a `device_id` of 1 to 255 characters the event is dropped
    ///     (logged).
    ///   - name: The event's name, 1 to 128 characters (UTF-16 code units), as the experiment's metrics name it; a longer
    ///     one is cut to 128.
    ///   - amount: What Sum and Average metrics add up; sent only when finite.
    ///   - properties: Details of the event: the first 50 the API takes, by name, are sent, as
    ///     ``Experiments/track(_:amount:properties:)`` takes them.
    public func track(_ context: [String: JSONValue], _ name: String, amount: Double? = nil, properties: [String: JSONValue] = [:]) {
        guard isEventDeviceId(context["device_id"]) else {
            client.logger.warn("a tracked event was dropped: its device_id isn't text of 1 to 255 characters")
            return
        }
        client.enqueue(eventsRoute, trackEvent(name, amount: amount, properties: properties).merging(device(context)) { own, _ in own })
    }

    /// Stops asking for the rules again. The rules held still answer; ``ViaVeritas/close()`` sends the events that wait.
    public func close() { timer?.cancel() }
}
