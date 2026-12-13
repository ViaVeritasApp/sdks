private struct Version {
    let main: [Int]
    let pre: [String]
}

private let maxLength = 256

private func isDigit(_ scalar: Unicode.Scalar) -> Bool { scalar >= "0" && scalar <= "9" }

private func isDigits(_ text: Substring.UnicodeScalarView) -> Bool { !text.isEmpty && text.allSatisfy(isDigit) }

private func isIdentifier(_ scalar: Unicode.Scalar) -> Bool {
    isDigit(scalar) || (scalar >= "a" && scalar <= "z") || (scalar >= "A" && scalar <= "Z") || scalar == "-"
}

private func parse(_ input: String) -> Version? {
    if input.utf16.count > maxLength { return nil }
    var text = Substring(input.trimmingCharacters(in: .whitespacesAndNewlines)).unicodeScalars
    if text.first == "v" || text.first == "V" { text = text.dropFirst() }
    text = text.prefix { $0 != "+" }
    let dash = text.firstIndex(of: "-")
    let mainText = dash.map { text[..<$0] } ?? text
    let preText = dash.map { text[text.index(after: $0)...] } ?? text[text.endIndex...]

    let parts = mainText.split(separator: ".", omittingEmptySubsequences: false)
    if parts.isEmpty || parts.contains(where: { !isDigits($0) || $0.count > 9 }) { return nil }
    let pre = preText.isEmpty ? [] : preText.split(separator: ".", omittingEmptySubsequences: false)
    if pre.contains(where: { $0.isEmpty || !$0.allSatisfy(isIdentifier) }) { return nil }
    return Version(main: parts.map { $0.reduce(0) { $0 * 10 + Int($1.value - 48) } }, pre: pre.map { String(Substring($0)) })
}

/// How two versions compare (-1, 0, 1), semver's way with any number of parts (`2.1` is `2.1.0`) and a leading `v`
/// allowed; nil when either isn't a version (or is longer than 256 characters). Build metadata (`+…`) is ignored, and
/// pre-releases come before their release (`2.0.0-rc.1` < `2.0.0`).
///
/// - Parameters:
///   - a: A version.
///   - b: Another version.
/// - Returns: -1 when `a` comes first, 0 when they are equal, 1 when `b` comes first; nil when either isn't a version.
public func compareVersions(_ a: String, _ b: String) -> Int? {
    guard let x = parse(a), let y = parse(b) else { return nil }
    for i in 0..<max(x.main.count, y.main.count) {
        let diff = (i < x.main.count ? x.main[i] : 0) - (i < y.main.count ? y.main[i] : 0)
        if diff != 0 { return diff > 0 ? 1 : -1 }
    }
    if x.pre.isEmpty || y.pre.isEmpty { return x.pre.count == y.pre.count ? 0 : (x.pre.isEmpty ? 1 : -1) }
    for i in 0..<max(x.pre.count, y.pre.count) {
        guard i < x.pre.count else { return -1 }
        guard i < y.pre.count else { return 1 }
        let p = x.pre[i], q = y.pre[i]
        let pn = isDigits(Substring(p).unicodeScalars), qn = isDigits(Substring(q).unicodeScalars)
        if pn && qn {
            let diff = compareDigits(p, q)
            if diff != 0 { return diff }
        } else if pn != qn {
            return pn ? -1 : 1
        } else if p != q {
            return p.utf16.lexicographicallyPrecedes(q.utf16) ? -1 : 1
        }
    }
    return 0
}

// Exactly, however many digits: a number's parse would round long ones together.
private func compareDigits(_ a: String, _ b: String) -> Int {
    let x = a.utf8.drop { $0 == UInt8(ascii: "0") }, y = b.utf8.drop { $0 == UInt8(ascii: "0") }
    if x.count != y.count { return x.count < y.count ? -1 : 1 }
    return x.elementsEqual(y) ? 0 : x.lexicographicallyPrecedes(y) ? -1 : 1
}

/// Whether `value` reads as a version, as ``compareVersions(_:_:)`` reads it.
///
/// - Parameter value: Any text.
/// - Returns: True for `2`, `2.1.0`, `v2.1.0-beta.3+build.7`; false for `2.x` or `latest`.
public func isVersion(_ value: String) -> Bool { parse(value) != nil }
