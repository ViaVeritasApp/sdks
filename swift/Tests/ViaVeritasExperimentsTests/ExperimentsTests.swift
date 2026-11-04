import XCTest
import ViaVeritasCore
@testable import ViaVeritasExperiments

final class ExperimentsTests: XCTestCase {
    let clientKey = "vvpk_live_abcdefghijklmnopqrstuvwxyz012345"
    let serverKey = "vvsk_live_abcdefghijklmnopqrstuvwxyz0123456789abcd"
    let experiment = "11111111-1111-4111-8111-111111111111"
    let rule = "22222222-2222-4222-8222-222222222222"

    var evaluated: JSONValue {
        ["version": "v1", "features": [
            "new-checkout": ["value": true, "reason": "rollout", "rule_id": .string(rule)],
            "button-label": ["value": "Buy now", "reason": "experiment", "rule_id": .string(rule), "experiment_id": .string(experiment), "variant": "treatment"],
            "limit": ["value": 5, "reason": "default"],
            "theme": ["value": ["dark": true], "reason": "force", "rule_id": .string(rule)],
        ]]
    }

    func client(_ api: Fake, key: String? = nil, storage: KeyValueStorage = MemoryStorage(), attributes: [String: JSONValue] = [:]) throws -> ViaVeritas {
        try ViaVeritas(key: key ?? clientKey, options: ViaVeritasOptions(attributes: attributes, storage: storage, lifecycle: NoLifecycle(), transport: api.transport, flushInterval: 0, logger: Quiet()))
    }

    func testAClientKeyReadsItsValuesTyped() async throws {
        let body = evaluated
        let api = Fake { $0.url.hasSuffix("/evaluate") ? (200, body, [:]) : (202, [:], [:]) }
        let client = try client(api, attributes: ["app_version": "2.0.0", "platform": "android"])
        let flags = try Experiments(client: client, options: .init(refreshInterval: 0))
        await flags.ready()

        let context = api.seen[0].body?["context"]?.objectValue
        XCTAssertEqual(context?["app_version"], "2.0.0")
        XCTAssertEqual(context?["device_id"], .string(client.deviceId))
        XCTAssertTrue(flags.bool("new-checkout", default: false))
        XCTAssertEqual(flags.string("new-checkout", default: "x"), "x")
        XCTAssertEqual(flags.number("limit", default: 1), 5)
        XCTAssertEqual(flags.json("theme", default: [:]), ["dark": true])
        XCTAssertEqual(flags.string("missing", default: "fallback"), "fallback")
        XCTAssertEqual(flags.rulesetVersion, "v1")
        flags.close()
    }

    func testAnExperimentValueReportsItsExposureOnce() async throws {
        let body = evaluated
        let api = Fake { $0.url.hasSuffix("/evaluate") ? (200, body, [:]) : (202, ["accepted": 1], [:]) }
        let client = try client(api, attributes: ["platform": "ios", "app_version": "3.1", "plan": "pro", "country": "gr"])
        let flags = try Experiments(client: client, options: .init(refreshInterval: 0))
        await flags.ready()
        _ = flags.string("button-label", default: "Buy")
        _ = flags.string("button-label", default: "Buy")
        _ = flags.bool("new-checkout", default: false)
        flags.track("purchase", amount: 12.5, properties: ["sku": "a1"])
        await client.flush()

        let events = api.events
        XCTAssertEqual(events.count, 2)
        var exposure = events[0]
        XCTAssertNotNil(exposure.removeValue(forKey: "timestamp"))
        // What the SDK finds itself on this machine.
        exposure["os_version"] = nil
        exposure["language"] = nil
        XCTAssertEqual(exposure, ["type": "exposure", "feature": "button-label", "value": "Buy now", "rule_id": .string(rule), "experiment_id": .string(experiment), "variant": "treatment", "device_id": .string(client.deviceId), "platform": "ios", "app_version": "3.1", "country": "GR"])
        XCTAssertEqual(events[1]["name"], "purchase")
        XCTAssertEqual(events[1]["amount"], 12.5)
        XCTAssertEqual(events[1]["properties"], ["sku": "a1"])
        XCTAssertNil(events[1]["plan"])
        flags.close()
    }

    func testValuesKeptFromLastTimeAreReadAtOnce() async throws {
        let storage = MemoryStorage()
        let body = evaluated
        let first = try client(Fake { _ in (200, body, [:]) }, storage: storage)
        let flags = try Experiments(client: first, options: .init(refreshInterval: 0))
        await flags.ready()
        flags.close()

        let offline = try client(Fake { _ in (503, nil, [:]) }, storage: storage)
        let again = try Experiments(client: offline, options: .init(refreshInterval: 0))
        XCTAssertTrue(again.bool("new-checkout", default: false))
        again.close()
    }

    func testEachClassTakesItsOwnKindOfKey() throws {
        let api = Fake { _ in (200, nil, [:]) }
        XCTAssertThrowsError(try Experiments(client: try client(api, key: serverKey)))
        XCTAssertThrowsError(try LocalExperiments(client: try client(api)))
    }

    func testAServerKeyDownloadsOnceEvaluatesHereAndCountsEachDeviceOnce() async throws {
        let ruleset: JSONValue = [
            "format": 2, "app_id": "app", "environment": ["id": "env", "name": "Production", "kind": "production"],
            "attributes": ["platform": "string", "app_version": "version"],
            "features": ["new-checkout": [
                "type": "boolean", "default": false, "enabled": true, "prerequisites": [],
                "rules": [["id": .string(rule), "type": "force", "conditions": ["attribute": "app_version", "operator": "gte", "value": "2.0"], "value": true]],
            ]],
            "segments": [:], "overrides": [:], "holdout": .null,
        ]
        let api = Fake { seen in
            if seen.url.hasSuffix("/config") {
                return seen.headers["If-None-Match"] == "\"r1\"" ? (304, nil, ["ETag": "\"r1\""]) : (200, ["version": "r1", "ruleset": ruleset], ["ETag": "\"r1\""])
            }
            return (202, [:], [:])
        }
        let client = try client(api, key: serverKey)
        let local = try LocalExperiments(client: client, refreshInterval: 0)
        await local.ready()
        await local.refresh()
        XCTAssertEqual(api.seen.filter { $0.url.hasSuffix("/config") }.count, 2)
        XCTAssertEqual(local.rulesetVersion, "r1")

        XCTAssertTrue(local.bool("new-checkout", default: false, context: ["device_id": "d1", "app_version": "2.1.0"]))
        XCTAssertFalse(local.bool("new-checkout", default: false, context: ["device_id": "d1", "app_version": "1.9"]))
        XCTAssertFalse(local.bool("new-checkout", default: false, context: ["device_id": "d2"]))
        XCTAssertEqual(local.evaluate("missing", ["device_id": "d1"]).reason, "unknown")
        await client.flush()
        XCTAssertEqual(api.events.map { "\($0["type"]!.stringValue!):\($0["device_id"]!.stringValue!)" }, ["identify:d1", "identify:d2"])
        local.close()
    }
}

/// The API for these tests.
final class Fake: @unchecked Sendable {
    struct Seen {
        let url: String
        let headers: [String: String]
        let body: JSONValue?
    }

    private let lock = NSLock()
    private var all: [Seen] = []
    private let handler: (Seen) -> (Int, JSONValue?, [String: String])

    init(_ handler: @escaping (Seen) -> (Int, JSONValue?, [String: String])) { self.handler = handler }

    var seen: [Seen] { lock.lock(); defer { lock.unlock() }; return all }

    private func record(_ seen: Seen) { lock.lock(); all.append(seen); lock.unlock() }
    var events: [[String: JSONValue]] { seen.filter { $0.url.hasSuffix("/events") }.flatMap { ($0.body?["events"]?.arrayValue ?? []).compactMap(\.objectValue) } }

    var transport: Transport {
        { [self] request in
            let seen = Seen(url: request.url!.absoluteString, headers: request.allHTTPHeaderFields ?? [:], body: request.httpBody.flatMap { try? JSONValue.parse($0) })
            record(seen)
            let (status, body, headers) = handler(seen)
            return (try body?.data() ?? Data(), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!)
        }
    }
}

struct Quiet: ViaVeritasLogger {
    func debug(_ message: String) {}
    func warn(_ message: String) {}
    func error(_ message: String) {}
}
