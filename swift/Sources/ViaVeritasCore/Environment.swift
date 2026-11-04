/// The API each channel's builds talk to unless told otherwise.
public enum ViaVeritasEnvironment {
    public static let baseURLs: [String: String] = [
        "development": "https://api-dev.viaveritas.app",
        "staging": "https://api-staging.viaveritas.app",
        "production": "https://api.viaveritas.app",
    ]

    // Stamped by scripts/release.mjs at release: the branch the build came from, and its version.
    public static let channel = "production"
    public static let sdkVersion = "0.0.0-local"

    public static var defaultBaseURL: String { baseURLs[channel]! }
}
