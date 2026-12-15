import Foundation

/// Where every experiments event goes.
let eventsRoute = "experiments/v1/events"

/// The device's description an event carries, only as the API's event takes it (lengths in UTF-16 code units, as the
/// API counts them): any other field refuses the batch.
func eventDevice(_ attributes: [String: JSONValue]) -> QueuedEvent {
    var out: QueuedEvent = [:]
    for (key, max) in [("platform", 32), ("app_version", 64), ("os_version", 64), ("language", 16)] {
        if case let .string(value) = attributes[key], !value.isEmpty, value.utf16.count <= max { out[key] = .string(value) }
    }
    if case let .string(country) = attributes["country"], country.unicodeScalars.count == 2, country.unicodeScalars.allSatisfy(isASCIILetter) {
        out["country"] = .string(country.uppercased())
    }
    return out
}

private func isASCIILetter(_ scalar: Unicode.Scalar) -> Bool { (scalar >= "a" && scalar <= "z") || (scalar >= "A" && scalar <= "Z") }

func exposureEvent(_ feature: String, _ evaluation: Evaluation) -> QueuedEvent {
    var event: QueuedEvent = ["type": "exposure", "feature": .string(feature), "value": evaluation.value ?? .null]
    if let it = evaluation.ruleId { event["rule_id"] = .string(it) }
    if let it = evaluation.experimentId { event["experiment_id"] = .string(it) }
    if let it = evaluation.variant { event["variant"] = .string(it) }
    return event
}

func trackEvent(_ name: String, amount: Double?, properties: [String: JSONValue]) -> QueuedEvent {
    var event: QueuedEvent = ["type": "track", "name": .string(cut(name, to: 128))]
    if let amount, amount.isFinite { event["amount"] = .number(amount) }
    let kept = properties.sorted { $0.key < $1.key }.filter { isProperty($0.key, $0.value) }.prefix(50)
    if !kept.isEmpty { event["properties"] = .object(Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })) }
    return event
}

/// A property the API takes: a name of 1 to 64 characters, and text (up to 1024), a finite number, yes or no, or null.
private func isProperty(_ name: String, _ value: JSONValue) -> Bool {
    guard (1...64).contains(name.utf16.count) else { return false }
    switch value {
    case .null, .bool: return true
    case let .number(it): return it.isFinite
    case let .string(it): return it.utf16.count <= 1024
    case .array, .object: return false
    }
}

/// `text` cut on a character boundary to at most `max` UTF-16 code units.
func cut(_ text: String, to max: Int) -> String {
    if text.utf16.count <= max { return text }
    var length = 0
    var end = text.startIndex
    for character in text {
        length += character.utf16.count
        if length > max { break }
        end = text.index(after: end)
    }
    return String(text[..<end])
}

/// A value read as a type: the fallback when it is missing or of another type.
enum Read {
    static func bool(_ value: JSONValue?, _ fallback: Bool) -> Bool { value?.boolValue ?? fallback }
    static func string(_ value: JSONValue?, _ fallback: String) -> String { value?.stringValue ?? fallback }
    static func number(_ value: JSONValue?, _ fallback: Double) -> Double { value?.numberValue.flatMap { $0.isFinite ? $0 : nil } ?? fallback }
    static func json(_ value: JSONValue?, _ fallback: JSONValue) -> JSONValue {
        guard let value, value != .null else { return fallback }
        return value
    }
}

/// Listeners of the features whose values changed.
final class Listeners: @unchecked Sendable {
    private var listeners: [UUID: ([String]) -> Void] = [:]
    private let lock = NSLock()
    private(set) var revision = 0

    func add(_ listener: @escaping ([String]) -> Void) -> () -> Void {
        let id = UUID()
        lock.lock(); listeners[id] = listener; lock.unlock()
        return { [weak self] in self?.lock.lock(); self?.listeners[id] = nil; self?.lock.unlock() }
    }

    func emit(_ changed: [String]) {
        guard !changed.isEmpty else { return }
        lock.lock(); revision += 1; let all = Array(listeners.values); lock.unlock()
        all.forEach { $0(changed) }
    }
}
