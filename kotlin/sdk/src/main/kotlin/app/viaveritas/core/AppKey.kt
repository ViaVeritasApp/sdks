package app.viaveritas.core

/**
 * What an app key says of itself: `vvpk_` a client key (public, ships in an app), `vvsk_` a server key (kept on
 * servers), then the kind of the app's environment it serves (`live` production, `test` development; the key itself
 * names the exact environment to the API).
 */
public data class AppKey(val kind: Kind, val environment: Environment) {
    public enum class Kind { CLIENT, SERVER }
    public enum class Environment { DEVELOPMENT, PRODUCTION }

    public companion object {
        public fun parse(key: String): AppKey? {
            val parts = key.trim().split("_", limit = 3)
            if (parts.size != 3 || parts[2].isEmpty()) return null
            val kind = when (parts[0]) { "vvpk" -> Kind.CLIENT; "vvsk" -> Kind.SERVER; else -> return null }
            val environment = when (parts[1]) { "test" -> Environment.DEVELOPMENT; "live" -> Environment.PRODUCTION; else -> return null }
            return AppKey(kind, environment)
        }
    }
}

/** The API each channel's builds talk to unless told otherwise. */
public object ViaVeritasEnvironment {
    public val BASE_URLS: Map<String, String> = mapOf(
        "development" to "https://api-dev.viaveritas.app",
        "staging" to "https://api-staging.viaveritas.app",
        "production" to "https://api.viaveritas.app",
    )
    public val CHANNEL: String = BuildInfo.CHANNEL
    public val SDK_VERSION: String = BuildInfo.VERSION
    public val DEFAULT_BASE_URL: String get() = BASE_URLS.getValue(CHANNEL)
}
