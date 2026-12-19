package app.viaveritas.core

/**
 * What an app key says of itself: `vvpk_` a client key (public, ships in an app), `vvsk_` a server key (kept on
 * servers), then the kind of the app's environment it serves (`live` production, `test` development; the key itself
 * names the exact environment to the API).
 *
 * @property kind Whether it is a client key or a server key.
 * @property environment The kind of the app's environment it serves.
 */
public data class AppKey(val kind: Kind, val environment: Environment) {
    /**
     * What a key is: a [CLIENT] key (`vvpk_…`) is public and ships in apps, where the API answers only that device's
     * values; a [SERVER] key (`vvsk_…`) is secret, stays on servers, and downloads the rules to evaluate locally.
     */
    public enum class Kind {
        /** A client key, `vvpk_…`: for apps and pages. */
        CLIENT,

        /** A server key, `vvsk_…`: for servers only. */
        SERVER,
    }

    /** The kind of the app's environment a key serves: `live` keys a [PRODUCTION] one, `test` keys a [DEVELOPMENT] one. */
    public enum class Environment {
        /** A development environment (staging included): a `test` key. */
        DEVELOPMENT,

        /** A production environment: a `live` key. */
        PRODUCTION,
    }

    public companion object {
        /**
         * Reads what an app key says of itself.
         *
         * ```kotlin
         * AppKey.parse("vvpk_live_abc") // AppKey(kind=CLIENT, environment=PRODUCTION)
         * AppKey.parse("nope")          // null
         * ```
         *
         * @param key The key, as the portal shows it; spaces around it are ignored.
         * @return Its kind and environment, or null when it isn't an app key.
         */
        public fun parse(key: String): AppKey? {
            val parts = key.trim().split("_", limit = 3)
            if (parts.size != 3 || parts[2].isEmpty()) return null
            val kind = when (parts[0]) { "vvpk" -> Kind.CLIENT; "vvsk" -> Kind.SERVER; else -> return null }
            val environment = when (parts[1]) { "test" -> Environment.DEVELOPMENT; "live" -> Environment.PRODUCTION; else -> return null }
            return AppKey(kind, environment)
        }
    }
}

/** The host each channel's builds talk to unless told otherwise, and this build's channel and version. */
public object ViaVeritasEnvironment {
    /** Each channel's host: `development` for `x.y.z-dev.N` builds, `staging` for `x.y.z-rc.N`, `production` for `x.y.z`. */
    public val BASE_URLS: Map<String, String> = mapOf(
        "development" to "https://edge-dev.viaveritas.app",
        "staging" to "https://edge-staging.viaveritas.app",
        "production" to "https://edge.viaveritas.app",
    )

    /** The channel this build was released on; `production` in the source tree. */
    public val CHANNEL: String = BuildInfo.CHANNEL

    /** This SDK's version, sent with every request as `x-viaveritas-sdk: kotlin/<version>`; `0.0.0-local` in the source tree. */
    public val SDK_VERSION: String = BuildInfo.VERSION

    /** The API a client calls unless given [ViaVeritasOptions.baseUrl]: its channel's. */
    public val DEFAULT_BASE_URL: String get() = BASE_URLS.getValue(CHANNEL)
}
