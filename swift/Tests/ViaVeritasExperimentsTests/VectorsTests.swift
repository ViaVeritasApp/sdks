import XCTest
import ViaVeritasCore
@testable import ViaVeritasExperiments

/// The vectors every SDK and the API run (`spec/test-vectors/experiments.json`): any difference fails.
final class VectorsTests: XCTestCase {
    static let vectors: JSONValue = {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try! JSONValue.parse(Data(contentsOf: root.appendingPathComponent("spec/test-vectors/experiments.json")))
    }()

    func testTheFormat() { XCTAssertEqual(Self.vectors["format"], 1) }

    func testMurmur3() {
        for it in Self.vectors["murmur3"]!.arrayValue! {
            XCTAssertEqual(Double(murmur3(it["input"]!.stringValue!, seed: UInt32(it["seed"]!.numberValue!))), it["hash"]!.numberValue!, it["input"]!.stringValue!)
        }
    }

    func testBucket() {
        for it in Self.vectors["bucket"]!.arrayValue! {
            XCTAssertEqual(Double(bucket(it["salt"]!.stringValue!, it["id"]!.stringValue!)), it["bucket"]!.numberValue!)
        }
    }

    func testVersions() {
        for it in Self.vectors["versions"]!.arrayValue! {
            XCTAssertEqual(compareVersions(it["a"]!.stringValue!, it["b"]!.stringValue!).map(Double.init), it["compare"]!.numberValue, "\(it["a"]!) vs \(it["b"]!)")
        }
    }

    func testEvaluate() throws {
        let evaluate = Self.vectors["evaluate"]!
        let ruleset = try XCTUnwrap(Ruleset(json: evaluate["ruleset"]!))
        for it in evaluate["cases"]!.arrayValue! {
            let result = evaluateFeature(ruleset, it["feature"]!.stringValue!, it["context"]!.objectValue!)
            var expected: [String: JSONValue] = ["value": it["value"] ?? .null, "reason": it["reason"]!]
            if let rule = it["rule_id"] { expected["rule_id"] = rule }
            var actual: [String: JSONValue] = ["value": result.value ?? .null, "reason": .string(result.reason)]
            if let rule = result.ruleId { actual["rule_id"] = .string(rule) }
            XCTAssertEqual(canonicalJSON(.object(actual)), canonicalJSON(.object(expected)), it["name"]!.stringValue!)
        }
    }
}
