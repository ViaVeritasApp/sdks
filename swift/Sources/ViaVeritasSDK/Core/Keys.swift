import Foundation

/// What an app key says of itself: `vvpk_` a client key (public, ships in an app), `vvsk_` a server key (kept on servers),
/// then the kind of the app's environment it serves (`live` production, `test` development; the key itself names the exact
/// environment to the API).
public struct AppKey: Equatable, Sendable {
    /// What a key is: a `client` key (`vvpk_…`) is public and ships in apps, where the API answers only that device's
    /// values; a `server` key (`vvsk_…`) is secret, stays on servers, and downloads the rules to evaluate locally.
    public enum Kind: String, Sendable {
        /// A client key, `vvpk_…`: for apps and pages.
        case client
        /// A server key, `vvsk_…`: for servers only.
        case server
    }

    /// The kind of the app's environment a key serves: `live` keys a `production` one, `test` keys a `development` one.
    public enum Environment: String, Sendable {
        /// A development environment (staging included): a `test` key.
        case development
        /// A production environment: a `live` key.
        case production
    }

    /// Whether it is a client key or a server key.
    public let kind: Kind
    /// The kind of the app's environment it serves.
    public let environment: Environment

    /// Reads what an app key says of itself.
    ///
    /// ```swift
    /// AppKey.parse("vvpk_live_abc")   // AppKey(kind: .client, environment: .production)
    /// AppKey.parse("nope")            // nil
    /// ```
    ///
    /// - Parameter key: The key, as the portal shows it; spaces around it are ignored.
    /// - Returns: Its kind and environment, or nil when it isn't an app key.
    public static func parse(_ key: String) -> AppKey? {
        let parts = key.trimmingCharacters(in: .whitespaces).split(separator: "_", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[2].isEmpty else { return nil }
        let kind: Kind? = parts[0] == "vvpk" ? .client : parts[0] == "vvsk" ? .server : nil
        let environment: Environment? = ["test": .development, "live": .production][String(parts[1])]
        guard let kind, let environment else { return nil }
        return AppKey(kind: kind, environment: environment)
    }
}
