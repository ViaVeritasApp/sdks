/// An attribute as its type reads it; nil when missing, empty, or not of that type.
func attributeValue(_ type: String?, _ raw: JSONValue?) -> JSONValue? {
    guard let raw, raw != .null, raw != .string("") else { return nil }
    switch type {
    case "number":
        let value: Double
        switch raw {
        case let .number(it): value = it
        case let .string(it): value = jsNumber(it)
        default: return nil
        }
        return value.isFinite ? .number(value) : nil
    case "boolean":
        if case .bool = raw { return raw }
        return raw == .string("true") ? .bool(true) : raw == .string("false") ? .bool(false) : nil
    case "string", "version":
        switch raw {
        case let .string(it): return .string(it)
        case let .number(it): return .string(jsString(it))
        case let .bool(it): return .string(it ? "true" : "false")
        default: return nil
        }
    default:
        return nil
    }
}

private func compare(_ type: String, _ actual: JSONValue, _ expected: JSONValue?) -> Int? {
    if type == "version" {
        guard case let .string(other) = expected, case let .string(mine) = actual else { return nil }
        return compareVersions(mine, other)
    }
    if type == "number" {
        guard case let .number(other) = attributeValue("number", expected), case let .number(mine) = actual else { return nil }
        return mine == other ? 0 : (mine > other ? 1 : -1)
    }
    guard let other = attributeValue(type, expected) else { return nil }
    return actual == other ? 0 : nil
}

private func equals(_ type: String, _ actual: JSONValue, _ expected: JSONValue?) -> Bool { compare(type, actual, expected) == 0 }

/// Whether the context is in the node's audience. A comparison with an attribute the device didn't send never holds
/// (`neq` included); `exists` is how to ask for one, and `not` for its absence.
///
/// - Parameters:
///   - node: A condition, a segment test, or a group (`all`, `any`, `not`), as JSON; nil or `.null` matches everyone.
///   - context: The device's attributes.
///   - ruleset: The app's rules, for the attributes' types and the segments.
///   - depth: How deep `node` sits; leave it out. Deeper than 8 levels matches no one.
/// - Returns: Whether the device is in the audience.
public func matches(_ node: JSONValue?, _ context: [String: JSONValue], _ ruleset: Ruleset, depth: Int = 0) -> Bool {
    guard let node, node != .null else { return true }
    if depth > 8 { return false }
    guard let object = node.objectValue else { return false }

    if let all = object["all"] { return (all.arrayValue ?? []).allSatisfy { matches($0, context, ruleset, depth: depth + 1) } }
    if let any = object["any"] { return (any.arrayValue ?? []).contains { matches($0, context, ruleset, depth: depth + 1) } }
    if let not = object["not"] { return !matches(not, context, ruleset, depth: depth + 1) }

    let op = object["operator"]?.stringValue
    if let segmentId = object["segment_id"]?.stringValue {
        guard let segment = ruleset.segments[segmentId] else { return false }
        let inside = matches(segment, context, ruleset, depth: depth + 1)
        return op == "in_segment" ? inside : !inside
    }

    guard let attribute = object["attribute"]?.stringValue else { return false }
    let type = ruleset.attributes[attribute]
    let actual = attributeValue(type, context[attribute])
    if op == "exists" { return actual != nil }
    guard let actual, let type else { return false }

    let expected = object["value"]
    switch op {
    case "eq": return equals(type, actual, expected)
    case "neq": return !equals(type, actual, expected)
    case "in": return expected?.arrayValue?.contains { equals(type, actual, $0) } ?? false
    case "nin": return expected?.arrayValue.map { !$0.contains { equals(type, actual, $0) } } ?? false
    case "contains", "starts_with", "ends_with":
        guard type == "string", case let .string(text) = actual, case let .string(part) = expected else { return false }
        return op == "contains" ? text.contains(part) || part.isEmpty : op == "starts_with" ? text.hasPrefix(part) : text.hasSuffix(part)
    case "gt", "gte", "lt", "lte":
        guard type == "number" || type == "version", let order = compare(type, actual, expected) else { return false }
        return op == "gt" ? order > 0 : op == "gte" ? order >= 0 : op == "lt" ? order < 0 : order <= 0
    default:
        return false
    }
}
