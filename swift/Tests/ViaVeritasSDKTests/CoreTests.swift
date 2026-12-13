import XCTest
@testable import ViaVeritasSDK

final class CoreTests: XCTestCase {
    let key = "vvpk_live_abcdefghijklmnopqrstuvwxyz012345"

    func options(_ api: FakeAPI, storage: KeyValueStorage = MemoryStorage(), userId: String? = nil, attributes: [String: JSONValue] = [:]) -> ViaVeritasOptions {
        ViaVeritasOptions(userId: userId, attributes: attributes, storage: storage, lifecycle: NoLifecycle(), transport: api.transport, flushInterval: 0, logger: SilentLogger())
    }

    func testKeysSayTheirKindAndEnvironment() {
        XCTAssertEqual(AppKey.parse("vvpk_live_abc"), AppKey(kind: .client, environment: .production))
        XCTAssertEqual(AppKey.parse("vvsk_test_abc"), AppKey(kind: .server, environment: .development))
        XCTAssertNil(AppKey.parse("vvsk_dev_abc"))
        XCTAssertNil(AppKey.parse("vvsk_stg_abc"))
        XCTAssertNil(AppKey.parse("sk_live_abc"))
        XCTAssertNil(AppKey.parse("vvpk_prod_abc"))
        XCTAssertThrowsError(try ViaVeritas(key: "nope", options: options(FakeAPI { _ in (200, nil, [:]) })))
    }

    func testTheDeviceIdIsMadeOnceAndKept() throws {
        let storage = MemoryStorage()
        let api = FakeAPI { _ in (202, [:], [:]) }
        let first = try ViaVeritas(key: key, options: options(api, storage: storage))
        XCTAssertEqual(first.deviceId.count, 36)
        let second = try ViaVeritas(key: key, options: options(api, storage: storage))
        XCTAssertEqual(second.deviceId, first.deviceId)
    }

    func testRequestsCarryTheKeyAndTheSDK() async throws {
        let api = FakeAPI { _ in (200, ["ok": true], ["ETag": "\"v1\""]) }
        var opts = options(api)
        opts.baseURL = "https://api.example.test/"
        opts.headers = ["x-app-package": "com.shop"]
        let client = try ViaVeritas(key: key, options: opts)
        let result = try await client.request("GET", "/experiments/v1/config", etag: "v0")
        let seen = api.seen[0]
        XCTAssertEqual(seen.url, "https://api.example.test/experiments/v1/config")
        XCTAssertEqual(seen.headers["Authorization"], "Bearer \(key)")
        XCTAssertEqual(seen.headers["If-None-Match"], "\"v0\"")
        XCTAssertEqual(seen.headers["x-app-package"], "com.shop")
        XCTAssertTrue(seen.headers["x-viaveritas-sdk"]?.hasPrefix("swift/") ?? false)
        XCTAssertEqual(result.body, ["ok": true])
        XCTAssertEqual(result.etag, "\"v1\"")
    }

    func testARefusalRejectsWithItsCode() async throws {
        let api = FakeAPI { _ in (401, ["message": "unknown app key", "message_code": "app.key-invalid"], [:]) }
        let client = try ViaVeritas(key: key, options: options(api))
        do {
            _ = try await client.request("POST", "experiments/v1/evaluate", body: [:])
            XCTFail("should refuse")
        } catch let error as ViaVeritasError {
            XCTAssertEqual(error.status, 401)
            XCTAssertEqual(error.code, "app.key-invalid")
            XCTAssertFalse(error.retryable)
        }
    }

    func testEventsAreBatchedKeptThroughAFailureAndSentLater() async throws {
        let storage = MemoryStorage()
        let up = Flag()
        let api = FakeAPI { _ in up.value ? (202, ["accepted": 1], [:]) : (503, ["message": "down"], [:]) }
        let client = try ViaVeritas(key: key, options: options(api, storage: storage, userId: "u1"))
        client.enqueue("experiments/v1/events", ["type": "track", "name": "purchase"])
        client.enqueue("experiments/v1/events", ["type": "track", "name": "signup"])
        await client.flush()
        XCTAssertEqual(api.seen.count, 1)
        let events = api.events
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events[0]["device_id"], .string(client.deviceId))
        XCTAssertEqual(events[0]["user_id"], "u1")
        XCTAssertNotNil(events[0]["timestamp"]?.stringValue)
        await client.close()

        up.value = true
        let next = try ViaVeritas(key: key, options: options(api, storage: storage))
        await next.flush()
        XCTAssertEqual(api.seen.count, 2)
        XCTAssertEqual(api.seen[1].body?["events"]?.arrayValue?.count, 2)
        XCTAssertEqual(api.seen[1].body?["events"]?.arrayValue?[1]["name"], "signup")
    }

    func testABatchTheAPIRefusesIsDropped() async throws {
        let api = FakeAPI { _ in (400, ["message": "bad"], [:]) }
        let client = try ViaVeritas(key: key, options: options(api))
        client.enqueue("r", ["type": "track", "name": "x"])
        await client.flush()
        await client.flush()
        XCTAssertEqual(api.seen.count, 1)
    }

    func testAttributesChangeByPatch() throws {
        let client = try ViaVeritas(key: key, options: options(FakeAPI { _ in (200, nil, [:]) }, attributes: ["app_version": "1.2.0", "plan": "pro"]))
        let told = Counter()
        client.onContextChange { told.add() }
        client.setAttributes(["plan": .null, "country": "GR"])
        let context = client.context()
        XCTAssertNil(context["plan"])
        XCTAssertEqual(context["country"], "GR")
        XCTAssertEqual(context["device_id"], .string(client.deviceId))
        client.setUserId("u2")
        XCTAssertEqual(client.context()["user_id"], "u2")
        XCTAssertEqual(told.value, 2)
    }

    func testNumbersReadAsJavaScriptReadsThem() {
        XCTAssertEqual(jsString(5), "5")
        XCTAssertEqual(jsString(1.5), "1.5")
        XCTAssertEqual(jsString(-0.25), "-0.25")
        XCTAssertEqual(jsString(1e21), "1e+21")
        XCTAssertEqual(jsNumber(" 17 "), 17)
        XCTAssertEqual(jsNumber("0x10"), 16)
        XCTAssertEqual(jsNumber(""), 0)
        XCTAssertTrue(jsNumber("abc").isNaN)
        XCTAssertTrue(jsNumber("inf").isNaN)
        XCTAssertEqual(canonicalJSON(["b": 1, "a": [true, .null, "x"]]), #"{"a":[true,null,"x"],"b":1}"#)
    }

    func testNumberTextOver1024CharactersIsNotANumber() {
        XCTAssertEqual(jsNumber(String(repeating: "0", count: 1023) + "7"), 7)
        XCTAssertTrue(jsNumber(String(repeating: "0", count: 1024) + "7").isNaN)
    }

    func testNaNAndTheInfinitiesAreWrittenAsNull() throws {
        let value: JSONValue = ["a": .number(.nan), "b": [.number(.infinity), .number(-.infinity)], "c": 1.5]
        XCTAssertEqual(try JSONValue.parse(value.data()), ["a": .null, "b": [.null, .null], "c": 1.5])
    }

    func testARequestGivesUpWhenItsAnswerTakesTooLong() async throws {
        var opts = options(FakeAPI { _ in (200, nil, [:]) })
        opts.timeout = 0.2
        opts.transport = { request in
            try await Task.sleep(nanoseconds: 5_000_000_000)
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let client = try ViaVeritas(key: key, options: opts)
        let started = Date()
        do {
            _ = try await client.request("GET", "experiments/v1/config")
            XCTFail("should give up")
        } catch let error as ViaVeritasError {
            XCTAssertEqual(error.status, 0)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }

    func testAnAnswerOver10MBFailsAsTheNetwork() async throws {
        var opts = options(FakeAPI { _ in (200, nil, [:]) })
        opts.transport = { request in
            (Data(count: 10_485_761), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let client = try ViaVeritas(key: key, options: opts)
        do {
            _ = try await client.request("GET", "experiments/v1/config")
            XCTFail("should fail")
        } catch let error as ViaVeritasError {
            XCTAssertEqual(error.status, 0)
        }
    }

    func testRetryAfterIsReadOnlyWhenFiniteAndCappedAtAnHour() async throws {
        let header = Box("")
        let api = FakeAPI { _ in (429, nil, ["Retry-After": header.value]) }
        let client = try ViaVeritas(key: key, options: options(api))
        for (sent, read) in [("30", 30.0), ("99999", 3_600), ("nan", nil), ("inf", nil), ("-5", nil), ("0", nil), ("soon", nil)] as [(String, Double?)] {
            header.value = sent
            do {
                _ = try await client.request("GET", "experiments/v1/config")
            } catch let error as ViaVeritasError {
                XCTAssertEqual(error.retryAfter, read, sent)
            }
        }
    }

    func testEventsAreCheckedAgainstWhatTheAPITakesBeforeTheyAreQueued() async throws {
        let api = FakeAPI { _ in (202, [:], [:]) }
        let client = try ViaVeritas(key: key, options: options(api, userId: String(repeating: "u", count: 256)))
        client.enqueue("experiments/v1/events", ["type": "track", "name": "long user"])
        client.enqueue("experiments/v1/events", ["type": "track", "name": "empty user", "user_id": ""])
        client.enqueue("experiments/v1/events", ["type": "track", "name": "no device", "device_id": ""])
        client.enqueue("experiments/v1/events", ["type": "track", "name": "blank device", "device_id": "   "])
        client.enqueue("experiments/v1/events", ["type": "track", "name": "long device", "device_id": .string(String(repeating: "d", count: 256))])
        client.enqueue("experiments/v1/events", ["type": "track", "name": "number device", "device_id": 5])
        client.enqueue("experiments/v1/events", ["type": "track", "name": "too big", "properties": ["x": .string(String(repeating: "x", count: 33_000))]])
        client.enqueue("experiments/v1/events", ["type": "track", "name": "not finite", "amount": .number(.nan)])
        await client.flush()
        let events = api.events
        XCTAssertEqual(events.map { $0["name"]?.stringValue }, ["long user", "empty user", "not finite"])
        XCTAssertTrue(events.allSatisfy { $0["user_id"] == nil })
        XCTAssertEqual(events[2]["amount"], .null)
    }
}

final class Box: @unchecked Sendable {
    private let lock = NSLock()
    private var held: String
    init(_ value: String) { held = value }
    var value: String {
        get { lock.lock(); defer { lock.unlock() }; return held }
        set { lock.lock(); held = newValue; lock.unlock() }
    }
}

final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return flag }
        set { lock.lock(); flag = newValue; lock.unlock() }
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    func add() { lock.lock(); count += 1; lock.unlock() }
}

struct SilentLogger: ViaVeritasLogger {
    func debug(_ message: String) {}
    func warn(_ message: String) {}
    func error(_ message: String) {}
}
