package app.viaveritas.core

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.time.Instant
import java.util.UUID
import java.util.concurrent.CopyOnWriteArrayList

/**
 * How a [ViaVeritas] client is made, beside its key. Every option has a default.
 *
 * Attributes describe the device to the rules. The built-in ones are `device_id`, `user_id`, `platform`, `country`,
 * `language`, `app_version` and `os_version`: the SDK sets `device_id` and `user_id` itself, and for a client key the API
 * fills `platform` and `country` when they are left out. On Android and the JVM the SDK finds nothing else by itself, so
 * pass `platform`, `os_version` and `app_version` here, with the app's own attributes (`plan`, `beta_tester`…). Every
 * attribute goes to the API with each evaluation; events carry only `platform`, `app_version`, `os_version`, `language`
 * and `country`, never the app's own.
 *
 * @property baseUrl The host to call; null for the channel this build was released on
 * ([ViaVeritasEnvironment.DEFAULT_BASE_URL], `https://edge.viaveritas.app` for a release).
 * @property deviceId The device's id, when the app has its own; null for a random UUID made on the first start and kept
 * in [storage], the same for every key on the device.
 * @property userId Who uses the device, once known: what a rollout or an experiment by user counts. Change it later with
 * [ViaVeritas.setUserId].
 * @property attributes What describes this device to the rules (see above); a value is a [JsonPrimitive] (text, a
 * number, yes or no).
 * @property storage Where the device id, the last values and the events not sent yet are kept. Memory by default, so
 * nothing outlives the process: on Android, wrap `SharedPreferences` (see the README).
 * @property lifecycle When the app comes back to the screen and leaves it. [NoLifecycle] by default: on Android, give
 * `ProcessLifecycleOwner`'s start and stop (see the README), so events go out when the app is put away.
 * @property transport What requests are sent with; [UrlConnectionTransport] by default.
 * @property headers Sent with every request: an Android app's `x-app-package`, which its key may be restricted to.
 * @property flushIntervalMs Events wait at most this long before they are sent (ms, 10 s); 0 sends them only when
 * [flushAt] wait, when the app leaves the screen, or on [ViaVeritas.flush].
 * @property flushAt Events are sent at once when this many wait (50).
 * @property timeoutMs A request gives up after this long (ms, 10 s), its response's body included.
 * @property logger Where the SDK says what went wrong; [QuietLogger] (errors only, to standard error) by default.
 */
public class ViaVeritasOptions(
    public val baseUrl: String? = null,
    public val deviceId: String? = null,
    public val userId: String? = null,
    public val attributes: Map<String, JsonElement> = emptyMap(),
    public val storage: KeyValueStorage = MemoryStorage(),
    public val lifecycle: Lifecycle = NoLifecycle,
    public val transport: Transport = UrlConnectionTransport,
    public val headers: Map<String, String> = emptyMap(),
    public val flushIntervalMs: Long = 10_000,
    public val flushAt: Int = 50,
    public val timeoutMs: Int = 10_000,
    public val logger: ViaVeritasLogger = QuietLogger,
)

/**
 * One app's connection to ViaVeritas, shared by every feature it uses ([app.viaveritas.experiments.Experiments], and
 * those to come): its key, the device's id kept on the device, what describes the device, and one queue of events sent
 * in batches.
 *
 * Make one per app and key, and hand it to each feature. Events are queued per route and sent in batches of at most 500:
 * every [ViaVeritasOptions.flushIntervalMs] (10 s), at once when [ViaVeritasOptions.flushAt] (50) wait, and when the app
 * leaves the screen. They are kept in storage (at most 1000 events and 1 MB per route, none older than 7 days), so a
 * closed app sends them on its next start; a full route drops the new event. A batch the network or the server failed is
 * tried again later (1 s doubling to a minute, or as the API's `Retry-After` says); one the API refuses as malformed is
 * split until the one event refused is dropped alone; one refused otherwise is dropped.
 *
 * It is safe to use from any thread. Only the constructor throws: after it, failures are logged and the SDK goes on with
 * what it holds.
 *
 * ```kotlin
 * val client = ViaVeritas(
 *     "vvpk_live_…",
 *     ViaVeritasOptions(attributes = mapOf("app_version" to JsonPrimitive(BuildConfig.VERSION_NAME))),
 * )
 * val flags = Experiments(client)
 *
 * client.setUserId("u-42")                                  // a signed-in user; null on sign-out
 * client.setAttributes(mapOf("plan" to JsonPrimitive("pro"))) // the app's own attribute; JsonNull removes one
 * client.shutdown()                                         // sends what waits
 * ```
 *
 * @constructor Makes the app's connection and starts it: the device id is read from storage (or made and kept), the
 * events the last run left unsent are taken back, and the timer that sends events starts.
 * @param key The app's key, from the app's Keys tab in the ViaVeritas portal: a client key (`vvpk_live_…`,
 * `vvpk_test_…`) in an app, public; a server key (`vvsk_live_…`, `vvsk_test_…`) on a server, secret. A `live` key serves
 * one of the app's production environments, a `test` key a development one.
 * @param options Whatever differs from the defaults.
 * @throws IllegalArgumentException when [key] isn't an app key (`vvpk_` or `vvsk_`, then `live` or `test`, then the
 * secret).
 */
public class ViaVeritas(key: String, options: ViaVeritasOptions = ViaVeritasOptions()) : AutoCloseable {
    /** The app's key, trimmed. */
    public val key: String = key.trim()

    /** Whether [key] is a client key (`vvpk_`) or a server key (`vvsk_`). */
    public val keyKind: AppKey.Kind

    /** The kind of the app's environment the key serves: production for a `live` key, development for a `test` key. */
    public val environment: AppKey.Environment

    /** The API every request goes to, without a trailing slash. */
    public val baseUrl: String = (options.baseUrl ?: ViaVeritasEnvironment.DEFAULT_BASE_URL).trimEnd('/')

    /** Where the SDK keeps what outlives the process. */
    public val storage: KeyValueStorage = options.storage

    /** Where the SDK says what went wrong. */
    public val logger: ViaVeritasLogger = options.logger

    /** The device's id: the app's own ([ViaVeritasOptions.deviceId]), or the random one kept on the device. */
    public val deviceId: String

    /** Where the SDK's own work runs (on [Dispatchers.IO]); cancelled by [shutdown] and [close]. */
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
            send = { route, body -> call("POST", route, body, null) },
            storage = storage,
            storageKey = storageKey("events"),
            flushAt = options.flushAt,
            maxQueued = 1_000,
            logger = logger,
            scope = scope,
            onFull = { scope.launch { queue.flush() } },
        )
        unsubscribe.add(lifecycle.onBackground { scope.launch { queue.flush(force = true) } })
        timer = if (options.flushIntervalMs > 0) scope.launch {
            while (isActive) {
                delay(options.flushIntervalMs)
                try {
                    queue.flush()
                } catch (error: CancellationException) {
                    throw error
                } catch (error: Throwable) {
                    logger.error("sending the events failed: ${error.message}")
                }
            }
        } else null
    }

    /** Who uses the device, as last set; null when no one is signed in. */
    public val userId: String? get() = user

    /** What describes this device now, as the app gave it. */
    public val attributes: Map<String, JsonElement> get() = attrs

    /**
     * Sets who uses the device from now on. Every feature reads its values again for them.
     *
     * This sends nothing by itself; [app.viaveritas.experiments.Experiments.identify] also tells the API who the user is.
     *
     * @param userId The signed-in user's id, or null when they sign out.
     * @see app.viaveritas.experiments.Experiments.identify
     */
    public fun setUserId(userId: String?) {
        user = userId
        emit()
    }

    /**
     * Changes what describes the device: the keys given are set, the others kept. Every feature reads its values again.
     *
     * This is how the app's own attributes (`plan`, `beta_tester`…) reach the rules: the SDK can't know them.
     *
     * ```kotlin
     * client.setAttributes(mapOf("plan" to JsonPrimitive("pro"), "beta_tester" to JsonPrimitive(true)))
     * client.setAttributes(mapOf("beta_tester" to JsonNull)) // removes it
     * ```
     *
     * @param patch The attributes to set; a key given [JsonNull] is removed.
     */
    public fun setAttributes(patch: Map<String, JsonElement>) {
        synchronized(this) {
            val next = attrs.toMutableMap()
            for ((key, value) in patch) if (value is JsonNull) next.remove(key) else next[key] = value
            attrs = next
        }
        emit()
    }

    /**
     * The device as the rules see it: what an evaluation sends.
     *
     * @return The attributes, with `user_id` when a user is set, and `device_id`.
     */
    public fun context(): Map<String, JsonElement> = buildMap {
        putAll(attrs)
        user?.let { put("user_id", JsonPrimitive(it)) }
        put("device_id", JsonPrimitive(deviceId))
    }

    /**
     * Listens for the user or the attributes changing: how a feature knows to read its values again.
     *
     * @param listener Called after each [setUserId] and [setAttributes], on the thread that called it; what it throws is
     * logged.
     * @return A function that stops listening.
     */
    public fun onContextChange(listener: () -> Unit): () -> Unit {
        listeners.add(listener)
        return { listeners.remove(listener) }
    }

    private fun emit() = listeners.forEach { runCatching(it).onFailure { error -> logger.error("a context listener failed: ${error.message}") } }

    /**
     * Listens for the app coming back to the screen, as the client's [Lifecycle] tells it.
     *
     * @param listener Called each time the app comes back.
     * @return A function that stops listening; [shutdown] stops it too.
     */
    public fun onForeground(listener: () -> Unit): () -> Unit = lifecycle.onForeground(listener).also { unsubscribe.add(it) }

    /**
     * Sends one request to the API with the app's key: how a feature calls its own routes. Apps don't need it.
     *
     * @param method `GET` or `POST`.
     * @param path The route under the base URL (`experiments/v1/evaluate`).
     * @param body Sent as JSON, when given.
     * @param etag Sent as `If-None-Match`, when given.
     * @return The status, the parsed body (null for a `304` or an empty body) and the `ETag`.
     * @throws ViaVeritasException for any answer but a 2xx or a `304`, and for the network (status 0).
     */
    public suspend fun request(method: String, path: String, body: JsonElement? = null, etag: String? = null): HttpResult =
        call(method, path, body?.toString(), etag)

    private suspend fun call(method: String, path: String, body: String?, etag: String?): HttpResult {
        val all = buildMap {
            putAll(headers)
            if (etag != null) put("If-None-Match", "\"$etag\"")
            if (body != null) put("Content-Type", "application/json")
        }
        return send(transport, HttpRequest(method, "$baseUrl/${path.trimStart('/')}", all, body, timeoutMs))
    }

    /**
     * Queues an event for a route, sent with the next batch: how a feature records its events. Apps use the feature's own
     * calls instead ([app.viaveritas.experiments.Experiments.track]).
     *
     * The event is stamped with the device's id, the user's id and the time, unless it carries its own. Nothing is queued
     * after [shutdown] or [close]. An event the API wouldn't take is dropped and logged: without a `device_id` of 1 to 255
     * characters, that can't be written as JSON, or over 32 KB; a `user_id` that isn't 1 to 255 characters is left out.
     *
     * @param route Where the batch goes (`experiments/v1/events`).
     * @param event The event's fields, only those the route takes: the API refuses a batch with any other.
     */
    public fun enqueue(route: String, event: Map<String, JsonElement>) {
        if (closed) return
        val stamped = buildMap {
            put("device_id", JsonPrimitive(deviceId))
            user?.let { put("user_id", JsonPrimitive(it)) }
            put("timestamp", JsonPrimitive(Instant.now().toString()))
            putAll(event)
        }
        val (checked, problem) = checkEvent(JsonObject(stamped))
        if (checked == null) {
            logger.warn("event dropped: $problem")
            return
        }
        queue.push(route, checked)
    }

    /**
     * Sends every event waiting now, without waiting for the interval. Returns once they are sent, or once a failure stops
     * it (they stay queued for later); it never throws. A flush already under way isn't waited for, and nothing is sent
     * while a failed batch waits to be tried again.
     */
    public suspend fun flush() {
        queue.flush()
    }

    /**
     * Sends what waits and stops: an app closing, a server shutting down. Events that can't be sent are kept for the next
     * start, and [scope] is cancelled. Calling it again does nothing.
     *
     * Close each feature too ([app.viaveritas.experiments.Experiments.close]) to stop its own timers.
     *
     * @see close to stop at once without sending.
     */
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

    /**
     * Stops at once, without suspending: what waits is kept in storage for the next start, and [scope] is cancelled.
     * For `use { }` and other blocking code; [shutdown] sends what waits first.
     */
    override fun close() {
        closed = true
        timer?.cancel()
        queue.persist()
        scope.cancel()
    }

    /**
     * A storage key of this app's key, so two apps (or environments) on one device never share their state.
     *
     * @param name What is kept (`events`, `experiments`).
     * @return `vv:<the key's first 14 characters>:<name>`.
     */
    public fun storageKey(name: String): String = "vv:${key.take(14)}:$name"

    private companion object {
        const val DEVICE_KEY = "vv:device_id"
    }
}
