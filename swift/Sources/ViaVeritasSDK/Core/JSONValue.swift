import Foundation

/// A JSON value: what a feature's value, an attribute or an event field is.
///
/// Write one with a literal: `true`, `5`, `2.5`, `"pro"`, `["a", "b"]`, `["steps": 3]`. JSON null is `.null`; there is no
/// `nil` literal, so a Swift optional never turns into JSON null by accident.
///
/// ```swift
/// let onboarding = flags.json("onboarding", default: ["steps": 3])
/// let steps = onboarding["steps"]?.numberValue ?? 3
/// ```
public enum JSONValue: Hashable, Sendable {
    /// JSON `null`.
    case null
    /// `true` or `false`.
    case bool(Bool)
    /// A number, as JavaScript holds it (a double).
    case number(Double)
    /// Text.
    case string(String)
    /// A list.
    case array([JSONValue])
    /// An object, by key.
    case object([String: JSONValue])

    /// The value when it is a `.bool`; nil otherwise.
    public var boolValue: Bool? { if case let .bool(it) = self { return it }; return nil }
    /// The value when it is a `.number`; nil otherwise (text isn't read as a number).
    public var numberValue: Double? { if case let .number(it) = self { return it }; return nil }
    /// The value when it is a `.string`; nil otherwise (a number isn't turned into text).
    public var stringValue: String? { if case let .string(it) = self { return it }; return nil }
    /// The value when it is an `.array`; nil otherwise.
    public var arrayValue: [JSONValue]? { if case let .array(it) = self { return it }; return nil }
    /// The value when it is an `.object`; nil otherwise.
    public var objectValue: [String: JSONValue]? { if case let .object(it) = self { return it }; return nil }
    /// Whether it is `.null`.
    public var isNull: Bool { self == .null }

    /// An object's value under `key`; nil when it isn't an object or has no such key.
    public subscript(key: String) -> JSONValue? { objectValue?[key] }

    /// Reads `JSONSerialization`'s objects (`NSNumber`, `NSString`, `NSArray`, `NSDictionary`, `NSNull`); anything else
    /// is `.null`.
    ///
    /// - Parameter value: What `JSONSerialization` parsed, or a Swift `Bool`, `Int`, `Double`, `String`, array or
    ///   dictionary of them.
    public init(any value: Any?) {
        switch value {
        case nil, is NSNull: self = .null
        case let it as NSNumber where CFGetTypeID(it) == CFBooleanGetTypeID(): self = .bool(it.boolValue)
        case let it as NSNumber: self = .number(it.doubleValue)
        case let it as String: self = .string(it)
        case let it as [Any]: self = .array(it.map { JSONValue(any: $0) })
        case let it as [String: Any]: self = .object(it.mapValues { JSONValue(any: $0) })
        case let it as Bool: self = .bool(it)
        case let it as Int: self = .number(Double(it))
        case let it as Double: self = .number(it)
        default: self = .null
        }
    }

    /// The value as `JSONSerialization` writes it; a whole number is written without a fraction (`5`, not `5.0`), and NaN
    /// or an infinity as null, as JavaScript writes them.
    public var any: Any {
        switch self {
        case .null: return NSNull()
        case let .bool(it): return it
        case let .number(it):
            guard it.isFinite else { return NSNull() }
            return it.rounded() == it && abs(it) < 9e15 ? NSNumber(value: Int64(it)) : NSNumber(value: it)
        case let .string(it): return it
        case let .array(it): return it.map(\.any)
        case let .object(it): return it.mapValues(\.any)
        }
    }

    /// Parses JSON text.
    ///
    /// - Parameter data: UTF-8 JSON; a bare scalar (`5`, `"a"`) is allowed.
    /// - Returns: The value.
    /// - Throws: `JSONSerialization`'s error when `data` isn't JSON.
    public static func parse(_ data: Data) throws -> JSONValue {
        JSONValue(any: try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]))
    }

    /// Writes the value as JSON text.
    ///
    /// - Returns: UTF-8 JSON.
    /// - Throws: `JSONSerialization`'s error when it can't write the value.
    public func data() throws -> Data {
        try JSONSerialization.data(withJSONObject: any, options: [.fragmentsAllowed, .withoutEscapingSlashes])
    }
}

// No `nil` literal: it would turn a Swift nil into JSON null wherever an optional is meant.
extension JSONValue: ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral, ExpressibleByStringLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral {
    /// `true` or `false` as `.bool`.
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    /// A whole number as `.number`.
    public init(integerLiteral value: Int) { self = .number(Double(value)) }
    /// A number as `.number`.
    public init(floatLiteral value: Double) { self = .number(value) }
    /// Text as `.string`.
    public init(stringLiteral value: String) { self = .string(value) }
    /// A list as `.array`.
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
    /// An object as `.object`; a key written twice keeps its last value.
    public init(dictionaryLiteral elements: (String, JSONValue)...) { self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last })) }
}

/// JavaScript's `String(number)`, so an id or a value reads the same as on the API: `5`, not `5.0`. Every number the
/// engine turns into text goes through it.
///
/// - Parameter number: Any double, NaN and the infinities included.
/// - Returns: The text JavaScript would give: `5`, `0.1`, `1e+21`, `NaN`, `-Infinity`.
public func jsString(_ number: Double) -> String {
    if number.isNaN { return "NaN" }
    if number.isInfinite { return number < 0 ? "-Infinity" : "Infinity" }
    if number == 0 { return "0" }
    if number.rounded() == number && abs(number) < 1e21 {
        return abs(number) < 9e18 ? String(Int64(number)) : String(format: "%.0f", number)
    }
    var text = "\(number)"
    if let range = text.range(of: "e-0") { text.replaceSubrange(range, with: "e-") }
    if let at = text.firstIndex(of: "e"), !"+-".contains(text[text.index(after: at)]) { text.insert("+", at: text.index(after: at)) }
    return text
}

/// JavaScript's `Number(text)` for what rules compare: trimmed, hex, binary and octal prefixes read, an empty text 0, anything else NaN.
/// Every text the engine reads as a number goes through it.
///
/// - Parameter text: Any text.
/// - Returns: The number JavaScript would read: `" 17 "` is 17, `"0x10"` 16, `""` 0, `"abc"` NaN; NaN for text longer
///   than 1024 characters, which no attribute holds.
public func jsNumber(_ text: String) -> Double {
    if text.utf16.count > maxNumberText { return .nan }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return 0 }
    if trimmed == "Infinity" || trimmed == "+Infinity" { return .infinity }
    if trimmed == "-Infinity" { return -.infinity }
    let lower = trimmed.lowercased()
    for (prefix, radix) in [("0x", 16), ("0b", 2), ("0o", 8)] where lower.hasPrefix(prefix) {
        return UInt64(lower.dropFirst(2), radix: radix).map { Double($0) } ?? .nan
    }
    // What Swift reads and JavaScript doesn't: "nan", "inf", "infinity", hex floats.
    if lower.contains("n") || lower.contains("x") || lower.contains("p") { return .nan }
    return Double(trimmed) ?? .nan
}

private let maxNumberText = 1024

/// JSON with object keys sorted: how two values are compared (a prerequisite's, a vector's).
///
/// - Parameter value: Any JSON value; nil reads as JSON null.
/// - Returns: Its JSON text, the same for two values that are equal whatever their keys' order, numbers written as
///   JavaScript writes them.
public func canonicalJSON(_ value: JSONValue?) -> String {
    guard let value else { return "null" }
    switch value {
    case .null: return "null"
    case let .bool(it): return it ? "true" : "false"
    case let .number(it): return it.isFinite ? jsString(it) : "null"
    case let .string(it): return quote(it)
    case let .array(it): return "[" + it.map { canonicalJSON($0) }.joined(separator: ",") + "]"
    case let .object(it): return "{" + it.keys.sorted { $0.utf16.lexicographicallyPrecedes($1.utf16) }.map { quote($0) + ":" + canonicalJSON(it[$0]) }.joined(separator: ",") + "}"
    }
}

private func quote(_ text: String) -> String {
    var out = "\""
    for scalar in text.unicodeScalars {
        switch scalar {
        case "\"": out += "\\\""
        case "\\": out += "\\\\"
        case "\n": out += "\\n"
        case "\r": out += "\\r"
        case "\t": out += "\\t"
        case "\u{08}": out += "\\b"
        case "\u{0C}": out += "\\f"
        default:
            if scalar.value < 0x20 { out += String(format: "\\u%04x", scalar.value) } else { out.unicodeScalars.append(scalar) }
        }
    }
    return out + "\""
}
