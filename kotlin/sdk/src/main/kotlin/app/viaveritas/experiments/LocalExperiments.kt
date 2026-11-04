package app.viaveritas.experiments

import app.viaveritas.core.AppKey
import app.viaveritas.core.Scalar
import app.viaveritas.core.ViaVeritas
import app.viaveritas.core.scalar
import app.viaveritas.core.textOrNull
import app.viaveritas.experiments.engine.Evaluation
import app.viaveritas.experiments.engine.Ruleset
import app.viaveritas.experiments.engine.evaluateFeature
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.time.LocalDate
import java.time.ZoneOffset

/**
 * Feature values evaluated on a server, with a server key: the app's whole ruleset is downloaded (`ETag`, 304 while
 * unchanged) and every device evaluated here, with the same engine and test vectors as the API. Each device evaluated is
 * told to the API once a day (an `identify` event), which is how a server's devices count toward the month's.
 */
public class LocalExperiments(
    public val client: ViaVeritas,
    /** The ruleset is asked for again this often (ms, 30 s); answered 304 while it hasn't changed. */
    refreshIntervalMs: Long = 30_000,
) {
    @Volatile private var ruleset: Ruleset? = null
    @Volatile private var version: String? = null
    private val exposed = mutableSetOf<String>()
    private var seen = mutableSetOf<String>()
    private var seenDay: LocalDate? = null
    private val listeners = Listeners { client.logger.error("a change listener failed: ${it.message}") }
    private val first = CompletableDeferred<Unit>()
    private val timer: Job?

    init {
        require(client.keyKind == AppKey.Kind.SERVER) { "ViaVeritas: LocalExperiments takes a server key (vvsk_…); never ship one in an app" }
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

    public suspend fun ready(timeoutMs: Long = 5_000) {
        withTimeoutOrNull(timeoutMs) { first.await() }
    }

    /** Asks for the ruleset again now; on failure, or a format this SDK doesn't know, the one held stays. */
    public suspend fun refresh() {
        try {
            val response = client.request("GET", "experiments/v1/config", etag = version)
            if (response.status == 304) return
            val body = response.body as? JsonObject ?: return
            val next = body["ruleset"]?.let(Ruleset::parse) ?: return
            val keys = (next.features.keys + ruleset?.features?.keys.orEmpty()).sorted()
            ruleset = next
            version = body["version"].textOrNull
            listeners.emit(keys)
        } catch (error: Exception) {
            client.logger.warn("could not download the ruleset; keeping the one held: ${error.message}")
        }
    }

    public val rulesetVersion: String? get() = version
    public val revision: Int get() = listeners.revision

    /** How a feature is decided for a device, without reporting anything; `unknown` before the ruleset is held. */
    public fun evaluate(key: String, context: Map<String, JsonElement>): Evaluation =
        ruleset?.let { evaluateFeature(it, key, context) } ?: Evaluation(null, "unknown")

    private fun read(key: String, context: Map<String, JsonElement>): JsonElement? {
        val evaluation = evaluate(key, context)
        val deviceId = (context["device_id"].scalar() as? Scalar.Text)?.value ?: return evaluation.value
        val (first, report) = synchronized(this) {
            val today = LocalDate.now(ZoneOffset.UTC)
            if (today != seenDay || seen.size >= SEEN_MAX) {
                seen = mutableSetOf()
                seenDay = today
            }
            val experiment = evaluation.experimentId
            val variant = evaluation.variant
            if (exposed.size >= SEEN_MAX) exposed.clear()
            seen.add(deviceId) to (evaluation.reason == "experiment" && experiment != null && variant != null && exposed.add("$deviceId:$key:$experiment:$variant"))
        }
        if (first) client.enqueue(EVENTS_ROUTE, mapOf("type" to JsonPrimitive("identify")) + device(context))
        if (report) client.enqueue(EVENTS_ROUTE, exposureEvent(key, evaluation) + device(context))
        return evaluation.value
    }

    private fun device(context: Map<String, JsonElement>): Map<String, JsonElement> = buildMap {
        putAll(eventDevice(context))
        context["device_id"]?.let { put("device_id", it) }
        context["user_id"].textOrNull?.takeIf { it.isNotEmpty() }?.let { put("user_id", JsonPrimitive(it)) }
    }

    public fun getBoolean(key: String, default: Boolean, context: Map<String, JsonElement>): Boolean = Read.bool(read(key, context), default)
    public fun getString(key: String, default: String, context: Map<String, JsonElement>): String = Read.string(read(key, context), default)
    public fun getDouble(key: String, default: Double, context: Map<String, JsonElement>): Double = Read.number(read(key, context), default)
    public fun getJson(key: String, default: JsonElement, context: Map<String, JsonElement>): JsonElement = Read.json(read(key, context), default)

    /** Called with every feature's key when a new ruleset arrives. */
    public fun onChange(listener: (List<String>) -> Unit): () -> Unit = listeners.add(listener)

    /** An event of a device that the app's metrics count. */
    public fun track(context: Map<String, JsonElement>, name: String, amount: Double? = null, properties: Map<String, JsonElement> = emptyMap()) {
        client.enqueue(EVENTS_ROUTE, trackEvent(name, amount, properties) + device(context))
    }

    public fun close() {
        timer?.cancel()
    }

    private companion object {
        const val SEEN_MAX = 50_000
    }
}
