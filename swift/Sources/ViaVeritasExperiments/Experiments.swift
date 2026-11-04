import Foundation
import ViaVeritasCore

/// Feature values for this device, with a client key: the API evaluates the rules and answers only this device's values
/// (never the rules, nor anyone else's), kept on the device so the next start reads them at once, even offline. Read with
/// a typed getter and a fallback; reading a value an experiment gave reports the exposure, once per variant.
public final class Experiments: @unchecked Sendable {
    public struct Options {
        /// Values are read again this often while the app is open (s, 5 minutes); 0 only on `refresh()` and coming back.
        public var refreshInterval: TimeInterval = 300
        /// Coming back to the screen reads them again when they are older than this (s, a minute).
        public var foregroundAfter: TimeInterval = 60
        public init(refreshInterval: TimeInterval = 300, foregroundAfter: TimeInterval = 60) {
            self.refreshInterval = refreshInterval
            self.foregroundAfter = foregroundAfter
        }
    }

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
    private let listeners = Listeners()

    public init(client: ViaVeritas, options: Options = Options()) throws {
        guard client.keyKind == .client else { throw ViaVeritasError(message: "Experiments takes a client key (vvpk_…); a server key evaluates with LocalExperiments", status: 0, code: nil, retryAfter: nil) }
        self.client = client
        self.options = options
        restore()
        cleanup.append(client.onContextChange { [weak self] in self?.refreshInBackground() })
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
    public func ready(timeout: TimeInterval = 3) async {
        let first = started!
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await first.value }
            group.addTask { try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000)) }
            await group.next()
            group.cancelAll()
        }
    }

    /// Reads the values again now; on failure the ones held stay.
    public func refresh() async {
        let (task, owner) = lock.sync { () -> (Task<Void, Never>, Bool) in
            if let loading { return (loading, false) }
            let task = Task { await self.load() }
            loading = task
            return (task, true)
        }
        await task.value
        if owner { lock.sync { loading = nil } }
    }

    private func refreshInBackground() { Task { await self.refresh() } }

    private func load() async {
        do {
            let context = client.context()
            let response = try await client.request("POST", "experiments/v1/evaluate", body: .object(["context": .object(context)]))
            guard let body = response.body?.objectValue else { return }
            let features = (body["features"]?.objectValue ?? [:]).compactMapValues(Evaluation.init(json:))
            lock.sync { readAt = Date() }
            apply(features, body["version"]?.stringValue)
            let kept: JSONValue = ["device_id": .string(client.deviceId), "version": version.map(JSONValue.string) ?? .null, "features": .object(features.mapValues(\.json))]
            if let data = try? kept.data(), let text = String(data: data, encoding: .utf8) { client.storage.set(client.storageKey("experiments"), text) }
        } catch {
            client.logger.warn("could not read the feature values; keeping those held: \(error)")
        }
    }

    private func restore() {
        guard let text = client.storage.get(client.storageKey("experiments")), let data = text.data(using: .utf8),
              let kept = (try? JSONValue.parse(data))?.objectValue, kept["device_id"]?.stringValue == client.deviceId else { return }
        apply((kept["features"]?.objectValue ?? [:]).compactMapValues(Evaluation.init(json:)), kept["version"]?.stringValue)
    }

    private func apply(_ next: [String: Evaluation], _ nextVersion: String?) {
        lock.lock()
        let keys = Set(next.keys).union(features.keys)
        let changed = keys.filter { next[$0] != features[$0] }.sorted()
        features = next
        version = nextVersion
        lock.unlock()
        listeners.emit(changed)
    }

    /// How a feature was decided for this device, without reporting an exposure; nil before its first read.
    public func evaluation(_ key: String) -> Evaluation? { lock.lock(); defer { lock.unlock() }; return features[key] }

    /// Every value held, without reporting exposures.
    public func all() -> [String: JSONValue] { lock.lock(); defer { lock.unlock() }; return features.mapValues { $0.value ?? .null } }

    public var rulesetVersion: String? { lock.lock(); defer { lock.unlock() }; return version }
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

    public func bool(_ key: String, default fallback: Bool) -> Bool { Read.bool(read(key), fallback) }
    public func string(_ key: String, default fallback: String) -> String { Read.string(read(key), fallback) }
    public func number(_ key: String, default fallback: Double) -> Double { Read.number(read(key), fallback) }
    public func json(_ key: String, default fallback: JSONValue) -> JSONValue { Read.json(read(key), fallback) }

    /// Called with the keys whose values changed.
    @discardableResult
    public func onChange(_ listener: @escaping ([String]) -> Void) -> () -> Void { listeners.add(listener) }

    /// An event the app's metrics count (`purchase`, with its amount).
    public func track(_ name: String, amount: Double? = nil, properties: [String: JSONValue] = [:]) {
        client.enqueue(eventsRoute, trackEvent(name, amount: amount, properties: properties).merging(eventDevice(client.attributes)) { own, _ in own })
    }

    /// Who uses the device from now on: the values are read again for them, and the API is told.
    public func identify(_ userId: String?) {
        client.setUserId(userId)
        if let userId { client.enqueue(eventsRoute, ["type": "identify", "user_id": .string(userId)].merging(eventDevice(client.attributes)) { own, _ in own }) }
    }

    /// Stops reading values; the client goes on (`client.close()` sends what waits).
    public func close() {
        timer?.cancel()
        lock.lock(); let all = cleanup; cleanup = []; lock.unlock()
        all.forEach { $0() }
    }
}
