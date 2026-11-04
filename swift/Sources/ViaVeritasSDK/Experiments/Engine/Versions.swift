private struct Version {
    let main: [Int]
    let pre: [String]
}

private func isDigits(_ text: Substring, max: Int = .max) -> Bool {
    !text.isEmpty && text.count <= max && text.allSatisfy { $0 >= "0" && $0 <= "9" }
}

private func parse(_ input: String) -> Version? {
    var text = Substring(input.trimmingCharacters(in: .whitespacesAndNewlines))
    if text.hasPrefix("v") || text.hasPrefix("V") { text = text.dropFirst() }
    text = text.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
    let dash = text.firstIndex(of: "-")
    let mainText = dash.map { text[..<$0] } ?? text
    let preText = dash.map { text[text.index(after: $0)...] } ?? ""

    let parts = mainText.split(separator: ".", omittingEmptySubsequences: false)
    if parts.isEmpty || parts.contains(where: { !isDigits($0, max: 9) }) { return nil }
    let pre = preText.isEmpty ? [] : preText.split(separator: ".", omittingEmptySubsequences: false)
    if pre.contains(where: { $0.isEmpty || !$0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") } }) { return nil }
    return Version(main: parts.map { Int($0)! }, pre: pre.map(String.init))
}

/// How two versions compare (-1, 0, 1), semver's way with any number of parts (`2.1` is `2.1.0`) and a leading `v`
/// allowed; nil when either isn't a version. Build metadata (`+…`) is ignored, and pre-releases come before their
/// release (`2.0.0-rc.1` < `2.0.0`).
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
        let pn = isDigits(Substring(p)), qn = isDigits(Substring(q))
        if pn && qn {
            let diff = (Double(p) ?? 0) - (Double(q) ?? 0)
            if diff != 0 { return diff > 0 ? 1 : -1 }
        } else if pn != qn {
            return pn ? -1 : 1
        } else if p != q {
            return p.utf16.lexicographicallyPrecedes(q.utf16) ? -1 : 1
        }
    }
    return 0
}

/// Whether `value` reads as a version, as ``compareVersions(_:_:)`` reads it.
///
/// - Parameter value: Any text.
/// - Returns: True for `2`, `2.1.0`, `v2.1.0-beta.3+build.7`; false for `2.x` or `latest`.
public func isVersion(_ value: String) -> Bool { parse(value) != nil }
