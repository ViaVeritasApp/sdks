import XCTest
@testable import ViaVeritasSDK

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

    func ruleset(coverage: JSONValue = 10_000) -> JSONValue {
        [
            "format": 2, "app_id": "app", "environment": ["id": "env", "name": "Production", "kind": "production"],
            "attributes": ["plan": "string"],
            "features": [
                "new-checkout": [
                    "type": "boolean", "default": false, "enabled": true, "prerequisites": [],
                    "rules": [["id": .string(rule), "type": "rollout", "conditions": .null, "value": true, "coverage": coverage, "salt": "s"]],
                ],
                "button-label": [
                    "type": "string", "default": "Buy", "enabled": true, "prerequisites": [],
                    "rules": [["id": .string(rule), "type": "experiment", "conditions": .null, "experiment": [
                        "id": .string(experiment), "salt": "e", "traffic": 10_000, "variants": [["key": "treatment", "value": "Buy now", "weight": 10_000]],
                    ]]],
                ],
            ],
            "segments": [:], "overrides": [:], "holdout": .null,
        ]
    }

    /// Answers each `evaluate` with the context's user's plan, after `delay` seconds for `slowUser`.
    func userTransport(_ answered: Box, slowUser: String = "", delay: UInt64 = 0, up: Flag? = nil) -> Transport {
        let rule = rule
        return { request in
            let context = request.httpBody.flatMap { try? JSONValue.parse($0) }?["context"]
            let user = context?["user_id"]?.stringValue ?? "none"
            if user == slowUser { try? await Task.sleep(nanoseconds: delay) }
            let status = up.map { $0.value } ?? true ? 200 : 503
            let body: JSONValue = ["version": "v1", "features": ["plan": ["value": .string("plan-\(user)"), "reason": "force", "rule_id": .string(rule)]]]
            if status == 200 { answered.value = user }
            return (try body.data(), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    func clientFor(_ transport: @escaping Transport, storage: KeyValueStorage = MemoryStorage(), userId: String? = nil) throws -> ViaVeritas {
        try ViaVeritas(key: clientKey, options: ViaVeritasOptions(userId: userId, storage: storage, lifecycle: NoLifecycle(), transport: transport, flushInterval: 0, logger: Quiet()))
    }

    func testAUserChangeDuringAReadReadsAgainForTheNewUser() async throws {
        let answered = Box("")
        let client = try clientFor(userTransport(answered, slowUser: "a", delay: 300_000_000), userId: "a")
        let flags = try Experiments(client: client, options: .init(refreshInterval: 0))
        let seen = Box("")
        flags.onChange { _ in seen.value += "|" + flags.string("plan", default: "-") }
        try await Task.sleep(nanoseconds: 50_000_000)
        flags.identify("b")
        await flags.refresh()
        XCTAssertEqual(flags.string("plan", default: "-"), "plan-b")
        XCTAssertFalse(seen.value.contains("plan-a"))
        let kept = try JSONValue.parse(Data(client.storage.get(client.storageKey("experiments"))!.utf8))
        XCTAssertEqual(kept["user_id"], "b")
        flags.close()
    }

    func testKeptValuesAreServedOnlyToTheSameUser() async throws {
        let storage = MemoryStorage()
        let first = try clientFor(userTransport(Box("")), storage: storage, userId: "a")
        let flags = try Experiments(client: first, options: .init(refreshInterval: 0))
        await flags.ready()
        flags.close()

        let down = Flag()
        let other = try Experiments(client: try clientFor(userTransport(Box(""), up: down), storage: storage, userId: "b"), options: .init(refreshInterval: 0))
        XCTAssertEqual(other.string("plan", default: "-"), "-")
        other.close()
        let signedOut = try Experiments(client: try clientFor(userTransport(Box(""), up: down), storage: storage), options: .init(refreshInterval: 0))
        XCTAssertEqual(signedOut.string("plan", default: "-"), "-")
        signedOut.close()
        let same = try Experiments(client: try clientFor(userTransport(Box(""), up: down), storage: storage, userId: "a"), options: .init(refreshInterval: 0))
        XCTAssertEqual(same.string("plan", default: "-"), "plan-a")
        same.close()
    }

    func testAChangeOfUserDropsTheValuesHeldUntilTheNewUsersAreRead() async throws {
        let up = Flag()
        up.value = true
        let client = try clientFor(userTransport(Box(""), up: up), userId: "a")
        let flags = try Experiments(client: client, options: .init(refreshInterval: 0))
        await flags.ready()
        XCTAssertEqual(flags.string("plan", default: "-"), "plan-a")

        up.value = false
        client.setAttributes(["plan": "pro"])
        await flags.refresh()
        XCTAssertEqual(flags.string("plan", default: "-"), "plan-a")

        let gone = Box("")
        flags.onChange { keys in gone.value = keys.joined(separator: ",") }
        flags.identify("b")
        XCTAssertEqual(flags.string("plan", default: "-"), "-")
        XCTAssertNil(flags.rulesetVersion)
        XCTAssertEqual(gone.value, "plan")
        await flags.refresh()
        XCTAssertEqual(flags.string("plan", default: "-"), "-")

        up.value = true
        for _ in 0..<3 where flags.string("plan", default: "-") == "-" { await flags.refresh() }
        XCTAssertEqual(flags.string("plan", default: "-"), "plan-b")
        flags.close()
    }

    func testReadyGivesUpAtItsTimeoutWhileTheFirstReadIsPending() async throws {
        let stalled: Transport = { request in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!)
        }
        let options = { (key: String) in ViaVeritasOptions(storage: MemoryStorage(), lifecycle: NoLifecycle(), transport: stalled, flushInterval: 0, timeout: 60, logger: Quiet()) }
        let flags = try Experiments(client: try ViaVeritas(key: clientKey, options: options(clientKey)), options: .init(refreshInterval: 0))
        var started = Date()
        await flags.ready(timeout: 0.2)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5)
        flags.close()

        let local = try LocalExperiments(client: try ViaVeritas(key: serverKey, options: options(serverKey)), refreshInterval: 0)
        started = Date()
        await local.ready(timeout: 0.2)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5)
        local.close()
    }

    func testAMalformedRulesetIsRefusedAndTheOneHeldKept() async throws {
        XCTAssertNotNil(Ruleset(json: ruleset()))
        for bad: JSONValue in [1e300, -1, 10_001, 50.5, "50", [50]] {
            XCTAssertNil(Ruleset(json: ruleset(coverage: bad)), "\(bad)")
        }
        var weight = ruleset()
        if case var .object(root) = weight, case var .object(features) = root["features"], case var .object(label) = features["button-label"],
           case var .array(rules) = label["rules"], case var .object(first) = rules[0], case var .object(experiment) = first["experiment"] {
            experiment["variants"] = [["key": "treatment", "value": "Buy now", "weight": .number(9e18)]]
            first["experiment"] = .object(experiment); rules[0] = .object(first); label["rules"] = .array(rules)
            features["button-label"] = .object(label); root["features"] = .object(features); weight = .object(root)
        }
        XCTAssertNil(Ruleset(json: weight))

        let good = ruleset(), bad = ruleset(coverage: 1e300)
        let next = Flag()
        let api = Fake { seen in
            if seen.url.hasSuffix("/config") { return (200, ["version": next.value ? "r2" : "r1", "ruleset": next.value ? bad : good], [:]) }
            return (202, [:], [:])
        }
        let local = try LocalExperiments(client: try client(api, key: serverKey), refreshInterval: 0)
        await local.ready()
        next.value = true
        await local.refresh()
        XCTAssertEqual(local.rulesetVersion, "r1")
        XCTAssertTrue(local.bool("new-checkout", default: false, context: ["device_id": "d1"]))
        local.close()
    }

    func testLocalExperimentsCountsAndSendsOnlyForADeviceIdTheAPITakes() async throws {
        let body = ruleset()
        let api = Fake { $0.url.hasSuffix("/config") ? (200, ["version": "r1", "ruleset": body], [:]) : (202, [:], [:]) }
        let client = try client(api, key: serverKey)
        let local = try LocalExperiments(client: client, refreshInterval: 0)
        await local.ready()
        let long = String(repeating: "d", count: 256)
        for (context, value) in [(["device_id": .string(long)], "Buy now"), (["device_id": 5], "Buy now"), (["device_id": "  "], "Buy now"), ([:], "Buy")] as [([String: JSONValue], String)] {
            XCTAssertEqual(local.string("button-label", default: "Buy", context: context), value)
            local.track(context, "purchase")
        }
        await client.flush()
        XCTAssertTrue(api.events.isEmpty)

        XCTAssertEqual(local.string("button-label", default: "Buy", context: ["device_id": "d1", "user_id": .string(long)]), "Buy now")
        local.track(["device_id": "d1", "user_id": "u1"], "purchase")
        await client.flush()
        XCTAssertEqual(api.events.map { $0["type"]?.stringValue }, ["identify", "exposure", "track"])
        XCTAssertNil(api.events[0]["user_id"])
        XCTAssertEqual(api.events[2]["user_id"], "u1")
        local.close()
    }

    func testTheDeviceDescriptionIsMeasuredAsTheAPIMeasuresIt() {
        let marks = "e" + String(repeating: "\u{0301}", count: 40)
        XCTAssertEqual(eventDevice(["language": .string(marks), "platform": "ios", "app_version": .string(String(repeating: "1", count: 65))]), ["platform": "ios"])
        XCTAssertEqual(eventDevice(["country": "gr"]), ["country": "GR"])
        for country: JSONValue in ["12", "g1", "\u{00E9}x", "e\u{0301}", "GRC", 30] { XCTAssertEqual(eventDevice(["country": country]), [:], "\(country)") }
    }

    func testATrackedEventCarriesOnlyWhatTheAPITakes() {
        var properties: [String: JSONValue] = [
            "nan": .number(.nan), "inf": .number(.infinity), "list": [1], "object": ["a": 1], "long": .string(String(repeating: "x", count: 1025)),
            "": "empty name", .init(repeating: "n", count: 65): "long name", "ok": "yes", "null": .null, "flag": true,
        ]
        for index in 0..<60 { properties["p\(String(format: "%02d", index))"] = .number(Double(index)) }
        let event = trackEvent(String(repeating: "a", count: 127) + "\u{1F44D}", amount: .infinity, properties: properties)
        XCTAssertEqual(event["name"], .string(String(repeating: "a", count: 127)))
        XCTAssertNil(event["amount"])
        let kept = event["properties"]?.objectValue ?? [:]
        XCTAssertEqual(kept.count, 50)
        XCTAssertEqual(kept["flag"], true)
        XCTAssertEqual(kept["null"], .null)
        for gone in ["nan", "inf", "list", "object", "long", "", String(repeating: "n", count: 65)] { XCTAssertNil(kept[gone], gone) }
        XCTAssertEqual(trackEvent("short", amount: 2, properties: [:])["name"], "short")
    }

    func testATextThatIsNotAVersionNeverCrashesTheComparison() {
        for text in ["1\u{0301}.0", "1\u{FE0F}\u{20E3}", "\u{0661}.0", "1.0.0-\u{0661}", "1.0.0-r\u{0301}c", "1." + String(repeating: "0", count: 300)] {
            XCTAssertNil(compareVersions(text, "1.0.0"), text)
        }
        XCTAssertEqual(compareVersions("1.0.0-rc.0010", "1.0.0-rc.9"), 1)
        XCTAssertEqual(compareVersions("1.0.0-rc.007", "1.0.0-rc.7"), 0)
    }

    func testPrerequisitesAreWorkedOutOncePerEvaluation() throws {
        var features: [String: JSONValue] = [:]
        for layer in 0..<40 {
            let needs: [JSONValue] = layer == 39 ? [] : [["key": .string("f\(layer + 1)"), "value": true], ["key": .string("f\(layer + 1)"), "value": true]]
            features["f\(layer)"] = ["type": "boolean", "default": false, "enabled": true, "prerequisites": .array(needs),
                                      "rules": [["id": .string(rule), "type": "force", "conditions": .null, "value": true]]]
        }
        features["loop"] = ["type": "boolean", "default": false, "enabled": true, "prerequisites": [["key": "loop", "value": true]], "rules": []]
        let ruleset = try XCTUnwrap(Ruleset(json: ["format": 2, "features": .object(features)]))
        XCTAssertEqual(evaluateFeature(ruleset, "f0", ["device_id": "d1"]).reason, "force")
        XCTAssertEqual(evaluateFeature(ruleset, "loop", ["device_id": "d1"]).reason, "prerequisite")
        XCTAssertEqual(evaluateAll(ruleset, ["device_id": "d1"]).count, 41)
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
