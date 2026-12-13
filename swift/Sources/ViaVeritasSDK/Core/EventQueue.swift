import Foundation

/// An event as a route takes it: its fields as JSON, with `timestamp` (ISO 8601) when it carries its own time.
public typealias QueuedEvent = [String: JSONValue]

/// A device id an event may carry: text of 1 to 255 characters once trimmed, as the API takes it.
func isEventDeviceId(_ value: JSONValue?) -> Bool {
    guard case let .string(id) = value else { return false }
    return (1...255).contains(id.trimmingCharacters(in: .whitespacesAndNewlines).utf16.count)
}

/// A user id an event may carry: text of 1 to 255 characters.
func isEventUserId(_ value: JSONValue?) -> Bool {
    guard case let .string(id) = value else { return false }
    return (1...255).contains(id.utf16.count)
}

/// Events waiting to be sent, per route: batched (500 events and 1 MB a request), sent on an interval, when enough wait,
/// and when the app leaves the screen; kept in storage so a closed app sends them next time. An event without a
/// `device_id` of 1 to 255 characters, that can't be written as JSON, or over 32 KB is dropped before it is queued, and
/// a full route (1000 events or 1 MB) drops the new event. A batch the network or the server failed waits 1 s doubling
/// to a minute (or the API's `Retry-After`); one the API refuses as malformed is split until the event refused alone is
/// dropped; any other refusal drops the batch.
final class EventQueue: @unchecked Sendable {
    /// Sends one batch's body (`{"events":[…]}`) to its route; throws ``ViaVeritasError``.
    typealias Sender = @Sendable (String, Data) async throws -> Void

    static let maxBatch = 500
    static let maxBatchBytes = 1_000_000
    static let maxQueuedBytes = 1_000_000
    static let maxEventBytes = 32_768
    private static let oldest: TimeInterval = 7 * 24 * 60 * 60
    private static let saveDelay: UInt64 = 250_000_000
    private static let serverFailuresToSplit = 3

    private struct Route {
        var events: [Data] = []
        var bytes = 0
        var limit = EventQueue.maxBatch
        var serverFailures = 0
        var sentSinceSplit = false
        var full = false

        func fits(_ event: Data, _ maxQueued: Int) -> Bool {
            events.count < maxQueued && bytes + event.count <= EventQueue.maxQueuedBytes
        }
    }

    private enum Outcome {
        case sent, malformed, refused, serverFailed, retry
    }

    private let send: Sender
    private let storage: KeyValueStorage
    private let storageKey: String
    private let flushAt: Int
    private let maxQueued: Int
    private let logger: ViaVeritasLogger
    private let lock = NSLock()
    private let saving = NSLock()
    private var routes: [String: Route] = [:]
    private var order: [String] = []
    private var flushing = false
    private var failures = 0
    private var notBefore = Date.distantPast
    private var saveTask: Task<Void, Never>?

    init(send: @escaping Sender, storage: KeyValueStorage, storageKey: String, flushAt: Int, maxQueued: Int, logger: ViaVeritasLogger) {
        self.send = send
        self.storage = storage
        self.storageKey = storageKey
        self.flushAt = flushAt
        self.maxQueued = maxQueued
        self.logger = logger
        restore()
    }

    var size: Int { lock.sync { routes.values.reduce(0) { $0 + $1.events.count } } }

    func push(_ route: String, _ event: QueuedEvent) {
        guard let data = Self.encode(event, logger) else { return }
        let (added, warn, total) = lock.sync { () -> (Bool, Bool, Int) in
            if routes[route] == nil { order.append(route) }
            var queue = routes[route] ?? Route()
            let added = queue.fits(data, maxQueued)
            let warn = !added && !queue.full
            if added {
                queue.events.append(data)
                queue.bytes += data.count
            }
            queue.full = !added
            routes[route] = queue
            return (added, warn, routes.values.reduce(0) { $0 + $1.events.count })
        }
        if warn { logger.warn("the events queue is full; new events are dropped until there is room") }
        guard added else { return }
        save()
        if total >= flushAt { Task { await self.flush() } }
    }

    /// Sends what waited when it started, a batch at a time, until done or a failure stops it. `force` ignores the backoff
    /// (the app leaving).
    func flush(force: Bool = false) async {
        let start = lock.sync { () -> Bool in
            if flushing || (!force && Date() < notBefore) { return false }
            flushing = true
            return true
        }
        guard start else { return }
        await drain()
        lock.sync { flushing = false }
        persist()
    }

    /// Sends what waits and keeps the rest in storage now.
    func close() async {
        await flush()
        persist()
    }

    private func drain() async {
        let waiting = lock.sync { order.map { ($0, routes[$0]?.events.count ?? 0) } }
        for (route, count) in waiting {
            var remaining = count
            while remaining > 0, let (size, body) = nextBatch(route, upTo: remaining) {
                let outcome = await attempt(route, body)
                let (removed, stop, dropped) = settle(route, size, outcome)
                if let dropped { logger.error(dropped) }
                remaining -= removed
                if stop { return }
            }
        }
    }

    private func attempt(_ route: String, _ body: Data) async -> Outcome {
        do {
            try await send(route, body)
            return .sent
        } catch let error as ViaVeritasError {
            switch error.status {
            case 400, 413:
                logger.warn("events refused as malformed: \(error.message)")
                return .malformed
            case 0, 408, 429:
                backoff(error)
                return .retry
            case 500...:
                backoff(error)
                return .serverFailed
            default:
                logger.error("events refused and dropped (\(error.code ?? String(error.status))): \(error.message)")
                return .refused
            }
        } catch {
            logger.warn("events could not be sent: \(error)")
            return .malformed
        }
    }

    private func backoff(_ error: ViaVeritasError) {
        let wait = lock.sync { () -> TimeInterval in
            failures += 1
            let wait = retryWait(error.retryAfter) ?? min(60, pow(2, Double(min(failures - 1, 6))))
            notBefore = Date().addingTimeInterval(wait)
            return wait
        }
        logger.warn("events not sent, trying again in \(Int(wait.rounded(.up))) s: \(error.message)")
    }

    /// What an answer does to the route: how many events left its front, whether the drain stops, and why an event was
    /// dropped alone.
    private func settle(_ route: String, _ size: Int, _ outcome: Outcome) -> (removed: Int, stop: Bool, dropped: String?) {
        lock.sync { () -> (Int, Bool, String?) in
            guard var queue = routes[route] else { return (size, false, nil) }
            defer { routes[route] = queue }
            func remove(_ count: Int) {
                let gone = queue.events.prefix(count)
                queue.bytes -= gone.reduce(0) { $0 + $1.count }
                queue.events.removeFirst(gone.count)
                queue.serverFailures = 0
                queue.full = false
            }
            switch outcome {
            case .sent:
                remove(size)
                failures = 0
                notBefore = .distantPast
                queue.sentSinceSplit = true
                if queue.events.isEmpty { queue.limit = Self.maxBatch }
                return (size, false, nil)
            case .malformed:
                if size > 1 {
                    queue.limit = (size + 1) / 2
                    return (0, false, nil)
                }
                remove(1)
                queue.limit = Self.maxBatch
                return (1, false, "an event the API refused was dropped")
            case .refused:
                remove(size)
                queue.limit = Self.maxBatch
                return (size, false, nil)
            case .serverFailed:
                queue.serverFailures += 1
                guard queue.serverFailures >= Self.serverFailuresToSplit else { return (0, true, nil) }
                queue.serverFailures = 0
                if size > 1 {
                    if queue.limit == Self.maxBatch { queue.sentSinceSplit = false }
                    queue.limit = (size + 1) / 2
                    return (0, true, nil)
                }
                let split = queue.limit < Self.maxBatch
                queue.limit = Self.maxBatch
                guard split && queue.sentSinceSplit else { return (0, true, nil) }
                remove(1)
                return (1, true, "an event the server failed three times running was dropped")
            case .retry:
                return (0, true, nil)
            }
        }
    }

    /// The batch at the route's front, as its body: at most the route's limit, 500 events and 1 MB.
    private func nextBatch(_ route: String, upTo remaining: Int) -> (Int, Data)? {
        let events = lock.sync { () -> ArraySlice<Data>? in
            guard let queue = routes[route], !queue.events.isEmpty else { return nil }
            return queue.events.prefix(min(queue.limit, Self.maxBatch, remaining))
        }
        guard let events else { return nil }
        let tail = Data("]}".utf8)
        var body = Data(#"{"events":["#.utf8)
        var count = 0
        for event in events {
            if count > 0 {
                if body.count + 1 + event.count + tail.count > Self.maxBatchBytes { break }
                body.append(UInt8(ascii: ","))
            }
            body.append(event)
            count += 1
        }
        body.append(tail)
        return (count, body)
    }

    /// The event as the API takes it, written as JSON once; nil (logged) when it can't be sent.
    private static func encode(_ event: QueuedEvent, _ logger: ViaVeritasLogger) -> Data? {
        guard isEventDeviceId(event["device_id"]) else {
            logger.warn("an event was dropped: its device_id isn't text of 1 to 255 characters")
            return nil
        }
        var event = event
        if event["user_id"] != nil, !isEventUserId(event["user_id"]) { event["user_id"] = nil }
        guard let data = try? JSONValue.object(event).data() else {
            logger.warn("an event was dropped: it can't be written as JSON")
            return nil
        }
        guard data.count <= maxEventBytes else {
            logger.warn("an event was dropped: it is over 32 KB")
            return nil
        }
        return data
    }

    private func restore() {
        guard let text = storage.get(storageKey), let data = text.data(using: .utf8), let saved = (try? JSONValue.parse(data))?.objectValue else { return }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let oldest = Date().addingTimeInterval(-Self.oldest)
        for (route, events) in saved {
            var queue = Route()
            for event in (events.arrayValue ?? []).compactMap(\.objectValue) {
                if let at = event["timestamp"]?.stringValue, let date = formatter.date(from: at), date < oldest { continue }
                guard let data = Self.encode(event, logger) else { continue }
                guard queue.fits(data, maxQueued) else { break }
                queue.events.append(data)
                queue.bytes += data.count
            }
            if !queue.events.isEmpty {
                routes[route] = queue
                order.append(route)
            }
        }
    }

    private func save() {
        lock.sync {
            if saveTask != nil { return }
            saveTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: Self.saveDelay)
                if !Task.isCancelled { self?.persist() }
            }
        }
    }

    /// Writes what waits to storage now.
    func persist() {
        saving.sync {
            let waiting = lock.sync { () -> [(String, [Data])] in
                saveTask?.cancel()
                saveTask = nil
                return order.compactMap { route in routes[route].flatMap { $0.events.isEmpty ? nil : (route, $0.events) } }
            }
            if waiting.isEmpty { storage.remove(storageKey); return }
            var text = Data("{".utf8)
            for (index, (route, events)) in waiting.enumerated() {
                if index > 0 { text.append(UInt8(ascii: ",")) }
                text.append((try? JSONValue.string(route).data()) ?? Data(#""""#.utf8))
                text.append(contentsOf: Array(":[".utf8))
                text.append(Data(events.joined(separator: Data(",".utf8))))
                text.append(UInt8(ascii: "]"))
            }
            text.append(UInt8(ascii: "}"))
            storage.set(storageKey, String(decoding: text, as: UTF8.self))
        }
    }
}
