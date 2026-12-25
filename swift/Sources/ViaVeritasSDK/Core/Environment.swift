/// The host each channel's builds talk to unless told otherwise, and this build's channel and version.
public enum ViaVeritasEnvironment {
    /// Each channel's host: `development` for `x.y.z-dev.N` builds, `staging` for `x.y.z-rc.N`, `production` for `x.y.z`.
    public static let baseURLs: [String: String] = [
        "development": "https://edge-dev.viaveritas.app",
        "staging": "https://edge-staging.viaveritas.app",
        "production": "https://edge.viaveritas.app",
    ]

    // Stamped by scripts/release.mjs at release: the branch the build came from, and its version.
    /// The channel this build was released on; `production` in the source tree.
    public static let channel = "development"
    /// This SDK's version, sent with every request as `x-viaveritas-sdk: swift/<version>`; `0.0.0-local` in the source
    /// tree.
    public static let sdkVersion = "0.2.0-dev.16"

    /// The API a client calls unless given ``ViaVeritasOptions/baseURL``: its channel's.
    public static var defaultBaseURL: String { baseURLs[channel]! }
}
