package app.viaveritas.experiments

import app.viaveritas.core.AppKey
import app.viaveritas.core.ViaVeritas
import app.viaveritas.core.textOrNull
import app.viaveritas.experiments.engine.Evaluation
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.util.Collections

/**
 * Feature values for this device, with a client key: the API evaluates the rules and answers only this device's values
 * (never the rules, nor anyone else's), kept on the device so the next start reads them at once, even offline. Read with
 * a typed getter and a fallback; reading a value an experiment gave reports the exposure, once per variant.
 */
public class Experiments(
    public val client: ViaVeritas,
    /** Values are read again this often while the app is open (ms, 5 minutes); 0 only on `refresh()` and coming back. */
    private val refreshIntervalMs: Long = 300_000,
    /** Coming back to the screen reads them again when they are older than this (ms, a minute). */
    private val foregroundAfterMs: Long = 60_000,
) {
    @Volatile private var features: Map<String, Evaluation> = emptyMap()
    @Volatile private var version: String? = null
    @Volatile private var readAt = 0L
    private val exposed = Collections.synchronizedSet(mutableSetOf<String>())
    private val listeners = Listeners { client.logger.error("a change listener failed: ${it.message}") }
    private val loading = Mutex()
    private val first = CompletableDeferred<Unit>()
    private val cleanup = mutableListOf<() -> Unit>()
    private val timer: Job?

    init {
        require(client.keyKind == AppKey.Kind.CLIENT) { "ViaVeritas: Experiments takes a client key (vvpk_…); a server key evaluates with LocalExperiments" }
        restore()
        cleanup += client.onContextChange { client.scope.launch { refresh() } }
        cleanup += client.onForeground { if (System.currentTimeMillis() - readAt > foregroundAfterMs) client.scope.launch { refresh() } }
        timer = if (refreshIntervalMs > 0) client.scope.launch {
            while (isActive) {
                delay(refreshIntervalMs)
                refresh()
            }
        } else null
        client.scope.launch {
            refresh()
            first.complete(Unit)
        }
    }

    /** Waits for the first read from the API, at most `timeoutMs`; the values kept from last time serve meanwhile. */
    public suspend fun ready(timeoutMs: Long = 3_000) {
        withTimeoutOrNull(timeoutMs) { first.await() }
    }

    /** Reads the values again now; on failure the ones held stay. */
    public suspend fun refresh() {
        if (loading.isLocked) return loading.withLock { }
        loading.withLock { load() }
    }

    private suspend fun load() {
        try {
            val context = client.context()
            val response = client.request("POST", "experiments/v1/evaluate", JsonObject(mapOf("context" to JsonObject(context))))
            val body = response.body as? JsonObject ?: return
            val next = (body["features"] as? JsonObject).orEmpty().mapNotNull { (key, it) -> Evaluation.fromJson(it)?.let { evaluation -> key to evaluation } }.toMap()
            readAt = System.currentTimeMillis()
            apply(next, body["version"].textOrNull)
            val kept = JsonObject(mapOf(
                "device_id" to JsonPrimitive(client.deviceId),
                "version" to (version?.let(::JsonPrimitive) ?: JsonNull),
                "features" to JsonObject(next.mapValues { it.value.toJson() }),
            ))
            runCatching { client.storage.set(client.storageKey("experiments"), kept.toString()) }
        } catch (error: Exception) {
            client.logger.warn("could not read the feature values; keeping those held: ${error.message}")
        }
    }

    private fun restore() {
        val kept = runCatching { client.storage.get(client.storageKey("experiments"))?.let { Json.parseToJsonElement(it) as? JsonObject } }.getOrNull() ?: return
        if (kept["device_id"].textOrNull != client.deviceId) return
        apply((kept["features"] as? JsonObject).orEmpty().mapNotNull { (key, it) -> Evaluation.fromJson(it)?.let { evaluation -> key to evaluation } }.toMap(), kept["version"].textOrNull)
    }

    private fun apply(next: Map<String, Evaluation>, nextVersion: String?) {
        val changed = synchronized(this) {
            val keys = next.keys + features.keys
            val changed = keys.filter { next[it] != features[it] }.sorted()
            features = next
            version = nextVersion
            changed
        }
        listeners.emit(changed)
    }

    /** How a feature was decided for this device, without reporting an exposure; null before its first read. */
    public fun evaluation(key: String): Evaluation? = features[key]

    /** Every value held, without reporting exposures. */
    public fun all(): Map<String, JsonElement> = features.mapValues { it.value.value ?: JsonNull }

    public val rulesetVersion: String? get() = version
    public val revision: Int get() = listeners.revision

    private fun read(key: String): JsonElement? {
        val evaluation = features[key] ?: return null
        val experiment = evaluation.experimentId
        val variant = evaluation.variant
        if (evaluation.reason == "experiment" && experiment != null && variant != null && exposed.add("$key:$experiment:$variant")) {
            client.enqueue(EVENTS_ROUTE, exposureEvent(key, evaluation) + eventDevice(client.attributes))
        }
        return evaluation.value
    }

    public fun getBoolean(key: String, default: Boolean): Boolean = Read.bool(read(key), default)
    public fun getString(key: String, default: String): String = Read.string(read(key), default)
    public fun getDouble(key: String, default: Double): Double = Read.number(read(key), default)
    public fun getInt(key: String, default: Int): Int = Read.number(read(key), default.toDouble()).toInt()
    public fun getJson(key: String, default: JsonElement): JsonElement = Read.json(read(key), default)

    /** Called with the keys whose values changed. */
    public fun onChange(listener: (List<String>) -> Unit): () -> Unit = listeners.add(listener)

    /** An event the app's metrics count (`purchase`, with its amount). */
    public fun track(name: String, amount: Double? = null, properties: Map<String, JsonElement> = emptyMap()) {
        client.enqueue(EVENTS_ROUTE, trackEvent(name, amount, properties) + eventDevice(client.attributes))
    }

    /** Who uses the device from now on: the values are read again for them, and the API is told. */
    public fun identify(userId: String?) {
        client.setUserId(userId)
        if (userId != null) client.enqueue(EVENTS_ROUTE, mapOf("type" to JsonPrimitive("identify"), "user_id" to JsonPrimitive(userId)) + eventDevice(client.attributes))
    }

    /** Stops reading values; the client goes on (`client.shutdown()` sends what waits). */
    public fun close() {
        timer?.cancel()
        cleanup.forEach { it() }
        cleanup.clear()
    }
}
