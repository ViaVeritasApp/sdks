package app.viaveritas.core

import java.util.concurrent.ConcurrentHashMap

/**
 * Where the SDK keeps what outlives the process: the device id, the last values, events not sent yet. On Android, wrap
 * `SharedPreferences` (see the README).
 */
public interface KeyValueStorage {
    public fun get(key: String): String?
    public fun set(key: String, value: String)
    public fun remove(key: String)
}

/** Kept in memory only: a server, or a test. */
public class MemoryStorage : KeyValueStorage {
    private val values = ConcurrentHashMap<String, String>()
    override fun get(key: String): String? = values[key]
    override fun set(key: String, value: String) { values[key] = value }
    override fun remove(key: String) { values.remove(key) }
}

/**
 * When the app comes back to the screen (values are read again) and leaves it (events are sent first). On Android,
 * `ProcessLifecycleOwner`'s start and stop (see the README).
 */
public interface Lifecycle {
    public fun onForeground(listener: () -> Unit): () -> Unit
    public fun onBackground(listener: () -> Unit): () -> Unit
}

/** Nothing comes or goes: a server, a test. */
public object NoLifecycle : Lifecycle {
    override fun onForeground(listener: () -> Unit): () -> Unit = {}
    override fun onBackground(listener: () -> Unit): () -> Unit = {}
}

/** Where the SDK says what went wrong; errors only, unless the app passes its own. */
public interface ViaVeritasLogger {
    public fun debug(message: String) {}
    public fun warn(message: String) {}
    public fun error(message: String) { System.err.println("[viaveritas] $message") }
}

public object QuietLogger : ViaVeritasLogger
