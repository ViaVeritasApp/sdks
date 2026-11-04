package app.viaveritas.core

import java.util.concurrent.ConcurrentHashMap

/**
 * Where the SDK keeps what outlives the process: the device id, the last values, events not sent yet. On Android, wrap
 * `SharedPreferences` (see the README).
 *
 * Passed in through [ViaVeritasOptions.storage]. Its keys are the SDK's own (`vv:device_id`, and
 * `vv:<the key's first 14 characters>:<name>` for the rest), so it can share a store with the app. It is called from
 * any thread, the constructor's included, so keep each call quick and thread-safe. A storage that throws never fails the
 * SDK: what it couldn't keep is lost at the end of the process.
 */
public interface KeyValueStorage {
    /** The value kept under [key], or null when there is none. */
    public fun get(key: String): String?

    /** Keeps [value] under [key], replacing what was there. */
    public fun set(key: String, value: String)

    /** Forgets what is kept under [key]. */
    public fun remove(key: String)
}

/**
 * Kept in memory only: a server, or a test. Nothing outlives the process, so a new device id is made on each start
 * unless the app gives its own. The client's default.
 */
public class MemoryStorage : KeyValueStorage {
    private val values = ConcurrentHashMap<String, String>()
    override fun get(key: String): String? = values[key]
    override fun set(key: String, value: String) { values[key] = value }
    override fun remove(key: String) { values.remove(key) }
}

/**
 * When the app comes back to the screen (values are read again) and leaves it (events are sent first). On Android,
 * `ProcessLifecycleOwner`'s start and stop (see the README).
 *
 * Passed in through [ViaVeritasOptions.lifecycle], so the SDK depends on no platform.
 */
public interface Lifecycle {
    /**
     * Listens for the app coming back to the screen.
     *
     * @param listener Called each time it comes back.
     * @return A function that stops listening.
     */
    public fun onForeground(listener: () -> Unit): () -> Unit

    /**
     * Listens for the app leaving the screen, when it may be stopped.
     *
     * @param listener Called each time it leaves.
     * @return A function that stops listening.
     */
    public fun onBackground(listener: () -> Unit): () -> Unit
}

/** Nothing comes or goes: a server, a test. The client's default. */
public object NoLifecycle : Lifecycle {
    override fun onForeground(listener: () -> Unit): () -> Unit = {}
    override fun onBackground(listener: () -> Unit): () -> Unit = {}
}

/**
 * Where the SDK says what went wrong; errors only, unless the app passes its own. Implement only what you want to see:
 * [debug] and [warn] do nothing by default, [error] prints to standard error.
 *
 * Nothing the SDK does after it is made throws into the app: failures land here instead.
 */
public interface ViaVeritasLogger {
    /** What the SDK is doing, for following it closely. */
    public fun debug(message: String) {}

    /** What failed and will be tried again, or was worked around: values not read, events not sent yet. */
    public fun warn(message: String) {}

    /** What failed for good: events the API refused and dropped, a listener that threw. */
    public fun error(message: String) { System.err.println("[viaveritas] $message") }
}

/** The logger a client uses unless given one: errors to standard error, prefixed `[viaveritas]`, and nothing else. */
public object QuietLogger : ViaVeritasLogger
