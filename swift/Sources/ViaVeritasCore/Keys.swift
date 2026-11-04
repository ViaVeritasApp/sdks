import Foundation

/// What an app key says of itself: `vvpk_` a client key (public, ships in an app), `vvsk_` a server key (kept on servers),
/// then the kind of the app's environment it serves (`live` production, `test` development; the key itself names the exact
/// environment to the API).
public struct AppKey: Equatable, Sendable {
    public enum Kind: String, Sendable { case client, server }
    public enum Environment: String, Sendable { case development, production }

    public let kind: Kind
    public let environment: Environment

    public static func parse(_ key: String) -> AppKey? {
        let parts = key.trimmingCharacters(in: .whitespaces).split(separator: "_", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[2].isEmpty else { return nil }
        let kind: Kind? = parts[0] == "vvpk" ? .client : parts[0] == "vvsk" ? .server : nil
        let environment: Environment? = ["test": .development, "live": .production][String(parts[1])]
        guard let kind, let environment else { return nil }
        return AppKey(kind: kind, environment: environment)
    }
}
