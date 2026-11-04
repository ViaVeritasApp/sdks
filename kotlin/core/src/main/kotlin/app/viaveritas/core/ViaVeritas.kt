package app.viaveritas.core

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.time.Instant
import java.util.UUID
import java.util.concurrent.CopyOnWriteArrayList

public class ViaVeritasOptions(
    /** The API to call; each channel's build has its own (`https://api.viaveritas.app` for a release). */
    public val baseUrl: String? = null,
    /** The device's id, when the app has its own; else a random one, kept in `storage`. */
    public val deviceId: String? = null,
    /** Who uses the device, once known: what a rollout by user counts. */
    public val userId: String? = null,
    /** What describes this device: `platform`, `app_version`, `os_version`, `language`, `country`, and the app's own. */
    public val attributes: Map<String, JsonElement> = emptyMap(),
    public val storage: KeyValueStorage = MemoryStorage(),
    public val lifecycle: Lifecycle = NoLifecycle,
    public val transport: Transport = UrlConnectionTransport,
    /** Sent with every request: an Android app's `x-app-package`, which its key may be restricted to. */
    public val headers: Map<String, String> = emptyMap(),
    /** Events wait at most this long (ms); 0 sends them only when `flushAt` wait or on `flush()`. */
    public val flushIntervalMs: Long = 10_000,
    public val flushAt: Int = 50,
    public val timeoutMs: Int = 10_000,
    public val logger: ViaVeritasLogger = QuietLogger,
)

/**
 * One app's connection to ViaVeritas, shared by every feature module (`app.viaveritas:experiments`, and those to come):
 * its key, the device's id kept on the device, what describes the device, and one queue of events sent in batches.
 */
public class ViaVeritas(key: String, options: ViaVeritasOptions = ViaVeritasOptions()) : AutoCloseable {
    public val key: String = key.trim()
    public val keyKind: AppKey.Kind
    public val environment: AppKey.Environment
    public val baseUrl: String = (options.baseUrl ?: ViaVeritasEnvironment.DEFAULT_BASE_URL).trimEnd('/')
    public val storage: KeyValueStorage = options.storage
    public val logger: ViaVeritasLogger = options.logger
    public val deviceId: String

    /** Where the SDK's own work runs; cancelled by `close()`. */
    public val scope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    private val transport = options.transport
    private val timeoutMs = options.timeoutMs
    private val lifecycle = options.lifecycle
    private val headers: Map<String, String>
    private val queue: EventQueue
    private val listeners = CopyOnWriteArrayList<() -> Unit>()
    private val unsubscribe = CopyOnWriteArrayList<() -> Unit>()
    private val timer: Job?

    @Volatile private var user: String? = options.userId
    @Volatile private var attrs: Map<String, JsonElement> = options.attributes
    @Volatile private var closed = false

    init {
        val parsed = AppKey.parse(key) ?: throw IllegalArgumentException("ViaVeritas: the key should be an app key, vvpk_… or vvsk_…")
        keyKind = parsed.kind
        environment = parsed.environment
        headers = options.headers + mapOf("Authorization" to "Bearer ${this.key}", "x-viaveritas-sdk" to "kotlin/${ViaVeritasEnvironment.SDK_VERSION}")
        deviceId = options.deviceId
            ?: runCatching { storage.get(DEVICE_KEY) }.getOrNull()?.takeIf { it.isNotEmpty() }
            ?: UUID.randomUUID().toString().also { runCatching { storage.set(DEVICE_KEY, it) } }
        queue = EventQueue(
            send = { route, events -> request("POST", route, JsonObject(mapOf("events" to JsonArray(events)))) },
            storage = storage,
            storageKey = storageKey("events"),
            flushAt = options.flushAt,
            maxQueued = 1_000,
            logger = logger,
            onFull = { scope.launch { queue.flush() } },
        )
        unsubscribe.add(lifecycle.onBackground { scope.launch { queue.flush(force = true) } })
        timer = if (options.flushIntervalMs > 0) scope.launch {
            while (isActive) {
                delay(options.flushIntervalMs)
                queue.flush()
            }
        } else null
    }

    public val userId: String? get() = user
    public val attributes: Map<String, JsonElement> get() = attrs

    /** Who uses the device from now on (null when they sign out). Feature modules read their values again. */
    public fun setUserId(userId: String?) {
        user = userId
        emit()
    }

    /** Changes what describes the device: a key given `JsonNull` is left out. Feature modules read their values again. */
    public fun setAttributes(patch: Map<String, JsonElement>) {
        synchronized(this) {
            val next = attrs.toMutableMap()
            for ((key, value) in patch) if (value is JsonNull) next.remove(key) else next[key] = value
            attrs = next
        }
        emit()
    }

    /** The device as the rules see it: its attributes, its user and its id. */
    public fun context(): Map<String, JsonElement> = buildMap {
        putAll(attrs)
        user?.let { put("user_id", JsonPrimitive(it)) }
        put("device_id", JsonPrimitive(deviceId))
    }

    /** Called when the user or the attributes change. */
    public fun onContextChange(listener: () -> Unit): () -> Unit {
        listeners.add(listener)
        return { listeners.remove(listener) }
    }

    private fun emit() = listeners.forEach { runCatching(it).onFailure { error -> logger.error("a context listener failed: ${error.message}") } }

    public fun onForeground(listener: () -> Unit): () -> Unit = lifecycle.onForeground(listener).also { unsubscribe.add(it) }

    /** A request to the API with the key; a feature module's own route (`experiments/v1/evaluate`). */
    public suspend fun request(method: String, path: String, body: JsonElement? = null, etag: String? = null): HttpResult {
        val all = buildMap {
            putAll(headers)
            if (etag != null) put("If-None-Match", "\"$etag\"")
            if (body != null) put("Content-Type", "application/json")
        }
        return send(transport, HttpRequest(method, "$baseUrl/${path.trimStart('/')}", all, body?.toString(), timeoutMs))
    }

    /** An event for a route, sent with the next batch; it takes the device's id, user and when it happened unless given. */
    public fun enqueue(route: String, event: Map<String, JsonElement>) {
        if (closed) return
        val stamped = buildMap {
            put("device_id", JsonPrimitive(deviceId))
            user?.let { put("user_id", JsonPrimitive(it)) }
            put("timestamp", JsonPrimitive(Instant.now().toString()))
            putAll(event)
        }
        queue.push(route, JsonObject(stamped))
    }

    /** Sends every event waiting now. */
    public suspend fun flush() {
        queue.flush()
    }

    /** Sends what waits and stops. */
    public suspend fun shutdown() {
        if (closed) return
        closed = true
        unsubscribe.forEach { it() }
        unsubscribe.clear()
        timer?.cancel()
        queue.flush()
        queue.persist()
        scope.cancel()
    }

    /** Stops at once, keeping what waits for the next start; `shutdown()` sends it first. */
    override fun close() {
        closed = true
        timer?.cancel()
        queue.persist()
        scope.cancel()
    }

    /** A storage key of this app's key, so two apps (or environments) on one device never share their state. */
    public fun storageKey(name: String): String = "vv:${key.take(14)}:$name"

    private companion object {
        const val DEVICE_KEY = "vv:device_id"
    }
}
