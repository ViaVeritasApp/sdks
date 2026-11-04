import Foundation
import ViaVeritasCore

/// Feature values evaluated on a server, with a server key: the app's whole ruleset is downloaded (`ETag`, 304 while
/// unchanged) and every device evaluated here, with the same engine and test vectors as the API. Each device evaluated is
/// told to the API once a day (an `identify` event), which is how a server's devices count toward the month's.
public final class LocalExperiments: @unchecked Sendable {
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

    /// `refreshInterval`: the ruleset is asked for again this often (s, 30).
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

    public func ready(timeout: TimeInterval = 5) async {
        let first = started!
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await first.value }
            group.addTask { try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000)) }
            await group.next()
            group.cancelAll()
        }
    }

    /// Asks for the ruleset again now; on failure, or a format this SDK doesn't know, the one held stays.
    public func refresh() async {
        do {
            let held = lock.sync { version }
            let response = try await client.request("GET", "experiments/v1/config", etag: held)
            guard response.status != 304, let body = response.body?.objectValue, let raw = body["ruleset"], let next = Ruleset(json: raw) else { return }
            let keys = lock.sync { () -> Set<String> in
                defer { ruleset = next; version = body["version"]?.stringValue }
                return Set(next.features.keys).union(ruleset.map { Array($0.features.keys) } ?? [])
            }
            listeners.emit(keys.sorted())
        } catch {
            client.logger.warn("could not download the ruleset; keeping the one held: \(error)")
        }
    }

    /// The version of the ruleset held; nil before the first download.
    public var rulesetVersion: String? { lock.lock(); defer { lock.unlock() }; return version }
    public var revision: Int { listeners.revision }

    /// How a feature is decided for a device, without reporting anything; `unknown` before the ruleset is held.
    public func evaluate(_ key: String, _ context: [String: JSONValue]) -> Evaluation {
        lock.lock(); let held = ruleset; lock.unlock()
        guard let held else { return Evaluation(value: nil, reason: "unknown") }
        return evaluateFeature(held, key, context)
    }

    private func read(_ key: String, _ context: [String: JSONValue]) -> JSONValue? {
        let evaluation = evaluate(key, context)
        guard case let .string(deviceId) = context["device_id"] else { return evaluation.value }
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
        if case let .string(user) = context["user_id"], !user.isEmpty { out["user_id"] = .string(user) }
        return out
    }

    public func bool(_ key: String, default fallback: Bool, context: [String: JSONValue]) -> Bool { Read.bool(read(key, context), fallback) }
    public func string(_ key: String, default fallback: String, context: [String: JSONValue]) -> String { Read.string(read(key, context), fallback) }
    public func number(_ key: String, default fallback: Double, context: [String: JSONValue]) -> Double { Read.number(read(key, context), fallback) }
    public func json(_ key: String, default fallback: JSONValue, context: [String: JSONValue]) -> JSONValue { Read.json(read(key, context), fallback) }

    /// Called with every feature's key when a new ruleset arrives.
    @discardableResult
    public func onChange(_ listener: @escaping ([String]) -> Void) -> () -> Void { listeners.add(listener) }

    /// An event of a device that the app's metrics count.
    public func track(_ context: [String: JSONValue], _ name: String, amount: Double? = nil, properties: [String: JSONValue] = [:]) {
        client.enqueue(eventsRoute, trackEvent(name, amount: amount, properties: properties).merging(device(context)) { own, _ in own })
    }

    public func close() { timer?.cancel() }
}
