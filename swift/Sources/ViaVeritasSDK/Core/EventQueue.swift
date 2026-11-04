import Foundation

/// An event as a route takes it: its fields as JSON, with `timestamp` (ISO 8601) when it carries its own time.
public typealias QueuedEvent = [String: JSONValue]

/// Events waiting to be sent, per route: batched (500 a request), sent on an interval, when enough wait, and when the
/// app leaves the screen; kept in storage so a closed app sends them next time. A batch the network or the server failed
/// waits 1 s doubling to a minute (or the API's `Retry-After`); one the API refuses is dropped.
final class EventQueue: @unchecked Sendable {
    typealias Sender = @Sendable (String, [QueuedEvent]) async throws -> Void

    private static let maxBatch = 500
    private static let oldest: TimeInterval = 7 * 24 * 60 * 60

    private let send: Sender
    private let storage: KeyValueStorage
    private let storageKey: String
    private let flushAt: Int
    private let maxQueued: Int
    private let logger: ViaVeritasLogger
    private let lock = NSLock()
    private var queues: [String: [QueuedEvent]] = [:]
    private var order: [String] = []
    private var flushing = false
    private var failures = 0
    private var notBefore = Date.distantPast

    init(send: @escaping Sender, storage: KeyValueStorage, storageKey: String, flushAt: Int, maxQueued: Int, logger: ViaVeritasLogger) {
        self.send = send
        self.storage = storage
        self.storageKey = storageKey
        self.flushAt = flushAt
        self.maxQueued = maxQueued
        self.logger = logger
        restore()
    }

    var size: Int { lock.lock(); defer { lock.unlock() }; return queues.values.reduce(0) { $0 + $1.count } }

    func push(_ route: String, _ event: QueuedEvent) {
        lock.lock()
        if queues[route] == nil { order.append(route) }
        var queue = queues[route] ?? []
        queue.append(event)
        if queue.count > maxQueued { queue.removeFirst(queue.count - maxQueued) }
        queues[route] = queue
        let total = queues.values.reduce(0) { $0 + $1.count }
        lock.unlock()
        persist()
        if total >= flushAt { Task { await self.flush() } }
    }

    /// Sends what waits, a batch at a time, until done or a failure stops it. `force` ignores the backoff (the app leaving).
    func flush(force: Bool = false) async {
        let start = lock.sync { () -> Bool in
            if flushing || (!force && Date() < notBefore) { return false }
            flushing = true
            return true
        }
        guard start else { return }
        defer { lock.sync { flushing = false }; persist() }

        for route in snapshotRoutes() {
            while let batch = nextBatch(route) {
                do {
                    try await send(route, batch)
                    lock.sync { failures = 0; notBefore = .distantPast }
                } catch let error as ViaVeritasError where error.retryable {
                    lock.sync {
                        failures += 1
                        notBefore = Date().addingTimeInterval(error.retryAfter ?? min(60, pow(2, Double(failures - 1))))
                    }
                    logger.warn("events not sent, trying again later: \(error.message)")
                    return
                } catch {
                    logger.error("events refused and dropped: \(error)")
                }
                drop(route, batch.count)
            }
        }
    }

    private func snapshotRoutes() -> [String] { lock.lock(); defer { lock.unlock() }; return order }

    private func nextBatch(_ route: String) -> [QueuedEvent]? {
        lock.lock(); defer { lock.unlock() }
        guard let queue = queues[route], !queue.isEmpty else { return nil }
        return Array(queue.prefix(Self.maxBatch))
    }

    private func drop(_ route: String, _ count: Int) {
        lock.lock(); defer { lock.unlock() }
        guard var queue = queues[route] else { return }
        queue.removeFirst(min(count, queue.count))
        queues[route] = queue
    }

    private func restore() {
        guard let text = storage.get(storageKey), let data = text.data(using: .utf8), let saved = (try? JSONValue.parse(data))?.objectValue else { return }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let oldest = Date().addingTimeInterval(-Self.oldest)
        for (route, events) in saved {
            let kept = (events.arrayValue ?? []).compactMap(\.objectValue).filter { event in
                guard let at = event["timestamp"]?.stringValue, let date = formatter.date(from: at) else { return true }
                return date >= oldest
            }
            if !kept.isEmpty {
                queues[route] = kept
                order.append(route)
            }
        }
    }

    func persist() {
        lock.lock()
        let waiting = queues.filter { !$0.value.isEmpty }
        lock.unlock()
        if waiting.isEmpty { storage.remove(storageKey); return }
        let value = JSONValue.object(waiting.mapValues { .array($0.map(JSONValue.object)) })
        if let data = try? value.data(), let text = String(data: data, encoding: .utf8) { storage.set(storageKey, text) }
    }
}
