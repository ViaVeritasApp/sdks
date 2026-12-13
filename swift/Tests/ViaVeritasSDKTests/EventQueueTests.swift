import XCTest
@testable import ViaVeritasSDK

final class EventQueueTests: XCTestCase {
    /// The API for the queue: answers each batch from a handler, and remembers the batches it was sent.
    final class Sink: @unchecked Sendable {
        private let lock = NSLock()
        private var batches: [[QueuedEvent]] = []
        private var sizes: [Int] = []
        private let answer: @Sendable ([QueuedEvent]) async -> Int

        init(_ answer: @escaping @Sendable ([QueuedEvent]) async -> Int) { self.answer = answer }

        var sent: [[QueuedEvent]] { lock.sync { batches } }
        var bodies: [Int] { lock.sync { sizes } }
        var delivered: [String] { sent.flatMap { $0.compactMap { $0["name"]?.stringValue } } }

        var send: EventQueue.Sender {
            { [self] _, body in
                let events = (try JSONValue.parse(body))["events"]?.arrayValue?.compactMap(\.objectValue) ?? []
                let status = await answer(events)
                lock.sync {
                    sizes.append(body.count)
                    if (200..<300).contains(status) { batches.append(events) }
                }
                if !(200..<300).contains(status) { throw ViaVeritasError(message: "HTTP \(status)", status: status, code: nil, retryAfter: nil) }
            }
        }
    }

    func queue(_ sink: Sink, storage: KeyValueStorage = MemoryStorage(), flushAt: Int = 10_000, maxQueued: Int = 1_000) -> EventQueue {
        EventQueue(send: sink.send, storage: storage, storageKey: "events", flushAt: flushAt, maxQueued: maxQueued, logger: SilentLogger())
    }

    func event(_ name: String, padding: Int = 0) -> QueuedEvent {
        var event: QueuedEvent = ["type": "track", "device_id": "d1", "name": .string(name)]
        if padding > 0 { event["properties"] = ["pad": .string(String(repeating: "x", count: padding))] }
        return event
    }

    func testAFullRouteDropsTheNewEventNeverOneWaiting() async {
        let sink = Sink { _ in 202 }
        let queue = queue(sink, maxQueued: 3)
        for name in ["a", "b", "c", "d", "e"] { queue.push("r", event(name)) }
        XCTAssertEqual(queue.size, 3)
        await queue.flush()
        XCTAssertEqual(sink.delivered, ["a", "b", "c"])
        queue.push("r", event("f"))
        await queue.flush()
        XCTAssertEqual(sink.delivered, ["a", "b", "c", "f"])
    }

    func testARouteHoldsAtMost1MBOfEvents() throws {
        let queue = queue(Sink { _ in 202 })
        let one = try JSONValue.object(event("big", padding: 30_000)).data().count
        for _ in 0..<40 { queue.push("r", event("big", padding: 30_000)) }
        XCTAssertLessThanOrEqual(queue.size * one, EventQueue.maxQueuedBytes)
        XCTAssertGreaterThan((queue.size + 1) * one, EventQueue.maxQueuedBytes)
    }

    func testBatchesStayWithin500EventsAnd1MB() async {
        let sink = Sink { _ in 202 }
        let queue = queue(sink, maxQueued: 2_000)
        for index in 0..<600 { queue.push("r", event("e\(index)")) }
        await queue.flush()
        XCTAssertEqual(sink.sent.map(\.count), [500, 100])

        let big = Sink { _ in 202 }
        let other = self.queue(big)
        for index in 0..<30 { other.push("r", event("b\(index)", padding: 30_000)) }
        other.push("s", event("small"))
        for index in 0..<10 { other.push("s", event("b\(index)", padding: 30_000)) }
        await other.flush()
        XCTAssertGreaterThan(big.sent.count, 1)
        XCTAssertTrue(big.bodies.allSatisfy { $0 <= EventQueue.maxBatchBytes })
        XCTAssertEqual(big.delivered.count, 41)
    }

    func testAnEventTheAPIRefusesIsDroppedAloneAndTheOthersSent() async {
        let sink = Sink { events in events.contains { $0["name"] == "bad" } ? 400 : 202 }
        let queue = queue(sink)
        for name in ["a", "b", "c", "bad", "d", "e", "f", "g"] { queue.push("r", event(name)) }
        await queue.flush()
        XCTAssertEqual(sink.delivered, ["a", "b", "c", "d", "e", "f", "g"])
        XCTAssertEqual(queue.size, 0)
    }

    func testAnEventTheServerFailsIsDroppedAloneOnceOthersGotThrough() async {
        let sink = Sink { events in events.contains { $0["name"] == "bad" } ? 503 : 202 }
        let queue = queue(sink)
        for name in ["a", "b", "bad", "c"] { queue.push("r", event(name)) }
        for _ in 0..<20 where queue.size > 0 { await queue.flush(force: true) }
        XCTAssertEqual(sink.delivered, ["a", "b", "c"])
        XCTAssertEqual(queue.size, 0)
    }

    func testEventsTheServerAlwaysFailsAreKeptWhileNothingGetsThrough() async {
        let sink = Sink { _ in 503 }
        let queue = queue(sink)
        queue.push("r", event("a"))
        queue.push("r", event("b"))
        for _ in 0..<30 { await queue.flush(force: true) }
        XCTAssertEqual(queue.size, 2)
        XCTAssertEqual(sink.bodies.count, 30)
    }

    func testALoneEventTheServerFailsAfterASuccessIsKept() async {
        let down = Flag()
        let sink = Sink { _ in down.value ? 503 : 202 }
        let queue = queue(sink)
        queue.push("r", event("a"))
        await queue.flush()
        down.value = true
        queue.push("r", event("b"))
        for _ in 0..<10 { await queue.flush(force: true) }
        XCTAssertEqual(queue.size, 1)
        down.value = false
        await queue.flush(force: true)
        XCTAssertEqual(sink.delivered, ["a", "b"])
    }

    func testOtherRefusalsDropTheBatch() async {
        let sink = Sink { _ in 403 }
        let queue = queue(sink)
        queue.push("r", event("a"))
        queue.push("r", event("b"))
        await queue.flush()
        XCTAssertEqual(queue.size, 0)
        XCTAssertEqual(sink.bodies.count, 1)
    }

    func testNoUnsentEventIsLostWhenTheQueueFillsDuringASend() async throws {
        let first = Flag()
        let sink = Sink { _ in
            if !first.value {
                first.value = true
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
            return 202
        }
        let queue = queue(sink, maxQueued: 5)
        for name in ["a", "b", "c"] { queue.push("r", event(name)) }
        let sending = Task { await queue.flush() }
        try await Task.sleep(nanoseconds: 100_000_000)
        for name in ["d", "e", "f", "g", "h"] { queue.push("r", event(name)) }
        await sending.value
        await queue.flush()
        XCTAssertEqual(sink.delivered, ["a", "b", "c", "d", "e"])
        XCTAssertEqual(queue.size, 0)
    }

    func testAFlushSendsWhatWaitedWhenItStarted() async throws {
        let sink = Sink { _ in
            try? await Task.sleep(nanoseconds: 200_000_000)
            return 202
        }
        let queue = queue(sink)
        for name in ["a", "b"] { queue.push("r", event(name)) }
        let sending = Task { await queue.flush() }
        try await Task.sleep(nanoseconds: 50_000_000)
        queue.push("r", event("c"))
        await sending.value
        XCTAssertEqual(sink.sent.map(\.count), [2])
        XCTAssertEqual(queue.size, 1)
    }

    func testRetryAfterIsTakenOnlyWhenFiniteAndAtMostAnHour() {
        XCTAssertEqual(retryWait(30), 30)
        XCTAssertEqual(retryWait(999_999), 3_600)
        XCTAssertNil(retryWait(0))
        XCTAssertNil(retryWait(-5))
        XCTAssertNil(retryWait(.nan))
        XCTAssertNil(retryWait(.infinity))
        XCTAssertNil(retryWait(nil))
    }

    func testAThrottledBatchWaitsForItsRetryAfter() async {
        let calls = Counter()
        let queue = EventQueue(
            send: { _, _ in
                calls.add()
                throw ViaVeritasError(message: "slow down", status: 429, code: nil, retryAfter: 1e300)
            },
            storage: MemoryStorage(), storageKey: "events", flushAt: 10_000, maxQueued: 1_000, logger: SilentLogger()
        )
        queue.push("r", event("a"))
        await queue.flush()
        await queue.flush()
        XCTAssertEqual(calls.value, 1)
        await queue.flush(force: true)
        XCTAssertEqual(calls.value, 2)
    }

    func testEventsTakenBackFromStorageAreCheckedAgain() async throws {
        let storage = MemoryStorage()
        let old = "2020-01-01T00:00:00.000Z"
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let now = formatter.string(from: Date())
        var events: [JSONValue] = [
            ["type": "track", "device_id": "d1", "name": "kept", "timestamp": .string(now)],
            ["type": "track", "device_id": "", "name": "no device"],
            ["type": "track", "device_id": "d1", "name": "too old", "timestamp": .string(old)],
            ["type": "track", "device_id": .string(String(repeating: "d", count: 256)), "name": "long device"],
        ]
        for index in 0..<5 { events.append(["type": "track", "device_id": "d1", "name": .string("n\(index)")]) }
        let saved: JSONValue = ["r": .array(events)]
        storage.set("events", String(decoding: try saved.data(), as: UTF8.self))

        let sink = Sink { _ in 202 }
        let queue = queue(sink, storage: storage, maxQueued: 4)
        XCTAssertEqual(queue.size, 4)
        await queue.flush()
        XCTAssertEqual(sink.delivered, ["kept", "n0", "n1", "n2"])
    }

    func testStorageIsWrittenAtMostEvery250ms() async throws {
        let storage = CountingStorage()
        let queue = queue(Sink { _ in 202 }, storage: storage)
        for index in 0..<200 { queue.push("r", event("e\(index)")) }
        XCTAssertEqual(storage.writes, 0)
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(storage.writes, 1)
        let kept = try JSONValue.parse(Data(storage.get("events")!.utf8))
        XCTAssertEqual(kept["r"]?.arrayValue?.count, 200)
    }

    func testTheQueueIsKeptOnClose() async throws {
        let storage = MemoryStorage()
        let queue = queue(Sink { _ in 503 }, storage: storage)
        queue.push("r", event("a"))
        await queue.close()
        let kept = try JSONValue.parse(Data(storage.get("events")!.utf8))
        XCTAssertEqual(kept["r"]?.arrayValue?.first?["name"], "a")
    }
}

final class CountingStorage: KeyValueStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]
    private var count = 0
    var writes: Int { lock.sync { count } }
    func get(_ key: String) -> String? { lock.sync { values[key] } }
    func set(_ key: String, _ value: String) { lock.sync { values[key] = value; count += 1 } }
    func remove(_ key: String) { lock.sync { values[key] = nil; count += 1 } }
}
