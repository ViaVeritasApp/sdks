package app.viaveritas.experiments

import app.viaveritas.core.AppKey
import app.viaveritas.core.Scalar
import app.viaveritas.core.ViaVeritas
import app.viaveritas.core.isDeviceId
import app.viaveritas.core.isJsSpace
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
 *
 * Every call takes the device it is for, so one instance serves every device, from any thread. Reading a value counts
 * the device (one `identify` event per device a UTC day) and reports an experiment's exposure once per device, feature,
 * experiment and variant. Before the first download every getter answers its default. Never ship a server key in an app.
 *
 * A device's context is a map of its attributes. Nothing is filled in for it: not the client's own attributes, not the
 * API's `platform` or `country`. Give each device what its rules target: `device_id` (required: what buckets it and
 * counts it), `user_id`, `platform`, `country`, `language`, `app_version`, `os_version` and the app's own.
 *
 * The `device_id` must be an id your server issued or authenticated, never one a request makes up: every new one counts
 * toward the organization's monthly devices. Without one of 1 to 255 characters the value is still answered, but nothing
 * is counted, reported or tracked for it.
 *
 * ```kotlin
 * val flags = LocalExperiments(ViaVeritas(System.getenv("VIAVERITAS_SERVER_KEY")))
 * flags.ready()
 *
 * val device = mapOf("device_id" to JsonPrimitive(deviceId), "user_id" to JsonPrimitive(user.id), "country" to JsonPrimitive("GR"))
 * if (flags.getBoolean("new-checkout", false, device)) renderNewCheckout()
 * flags.track(device, "purchase", amount = 24.9)
 * ```
 *
 * @constructor Starts downloading the app's rules. Nothing waits for it; [ready] does.
 * @property client The app's connection, made with a server key (`vvsk_…`): what this downloads through, and whose
 * events it queues.
 * @param refreshIntervalMs The rules are asked for again this often (ms, 30 s), answered `304` while they haven't
 * changed; 0 asks only on start and on [refresh].
 * @throws IllegalArgumentException when the client's key is a client key: an app reads its values with [Experiments].
 */
public class LocalExperiments(
    public val client: ViaVeritas,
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

    /**
     * Waits for the first download of the rules, at most [timeoutMs]. Until it lands every getter answers its default, so
     * wait for it before serving. It never throws, even when the download fails.
     *
     * @param timeoutMs How long to wait at most (ms, 5 s).
     */
    public suspend fun ready(timeoutMs: Long = 5_000) {
        withTimeoutOrNull(timeoutMs) { first.await() }
    }

    /**
     * Asks for the rules again now, without waiting for the interval. It never throws: on failure, or a ruleset format
     * this SDK doesn't know, the rules held stay, and the failure is logged.
     */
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

    /** The version of the rules held; null before the first download. */
    public val rulesetVersion: String? get() = version

    /** A number that goes up each time new rules arrive. */
    public val revision: Int get() = listeners.revision

    /**
     * How a feature is decided for a device, without counting the device or reporting an exposure: for debugging, or to
     * show which variant a device is in. See [Experiments.evaluation] for what each reason means.
     *
     * @param key The feature's key.
     * @param context The device.
     * @return The evaluation; `unknown` with a null value before the rules are held or for an unknown key.
     */
    public fun evaluate(key: String, context: Map<String, JsonElement>): Evaluation =
        ruleset?.let { evaluateFeature(it, key, context) } ?: Evaluation(null, "unknown")

    private fun read(key: String, context: Map<String, JsonElement>): JsonElement? {
        val evaluation = evaluate(key, context)
        val deviceId = deviceIdOf(context) ?: return evaluation.value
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
        if (first) client.enqueue(EVENTS_ROUTE, mapOf("type" to JsonPrimitive("identify")) + device(deviceId, context))
        if (report) client.enqueue(EVENTS_ROUTE, exposureEvent(key, evaluation) + device(deviceId, context))
        return evaluation.value
    }

    private fun deviceIdOf(context: Map<String, JsonElement>): String? =
        (context["device_id"].scalar() as? Scalar.Text)?.value?.takeIf(::isDeviceId)?.trim(::isJsSpace)

    private fun device(deviceId: String, context: Map<String, JsonElement>): Map<String, JsonElement> = buildMap {
        putAll(eventDevice(context))
        put("device_id", JsonPrimitive(deviceId))
        context["user_id"].textOrNull?.takeIf { it.length in 1..255 }?.let { put("user_id", JsonPrimitive(it)) }
    }

    /**
     * A feature's value for a device as yes or no: a feature flag, evaluated here with the rules held.
     *
     * Reading counts the device (an `identify` event the first time it is seen each UTC day) and, when the value came
     * from an experiment, reports the exposure once per device, feature, experiment and variant.
     *
     * ```kotlin
     * val device = mapOf("device_id" to JsonPrimitive(deviceId), "country" to JsonPrimitive("GR"))
     * if (flags.getBoolean("new-checkout", false, device)) renderNewCheckout()
     * ```
     *
     * @param key The feature's key, as the portal shows it.
     * @param default What to answer when the value is missing (before the first download, an unknown key, null) or
     * isn't a boolean.
     * @param context The device it is for.
     * @return The feature's value, or [default].
     * @see evaluate to read how it was decided without counting anything.
     */
    public fun getBoolean(key: String, default: Boolean, context: Map<String, JsonElement>): Boolean = Read.bool(read(key, context), default)

    /**
     * A feature's value for a device as text. Counts the device and reports an experiment's exposure as [getBoolean]
     * does.
     *
     * @param key The feature's key.
     * @param default What to answer when the value is missing, null, or isn't text.
     * @param context The device it is for.
     * @return The feature's value, or [default].
     */
    public fun getString(key: String, default: String, context: Map<String, JsonElement>): String = Read.string(read(key, context), default)

    /**
     * A feature's value for a device as a number. Counts the device and reports an experiment's exposure as [getBoolean]
     * does.
     *
     * @param key The feature's key.
     * @param default What to answer when the value is missing, null, or isn't a finite number.
     * @param context The device it is for.
     * @return The feature's value, or [default].
     */
    public fun getDouble(key: String, default: Double, context: Map<String, JsonElement>): Double = Read.number(read(key, context), default)

    /**
     * A feature's value for a device as any JSON value, as it is. Counts the device and reports an experiment's exposure
     * as [getBoolean] does.
     *
     * @param key The feature's key.
     * @param default What to answer when the value is missing or JSON null.
     * @param context The device it is for.
     * @return The feature's value, or [default].
     */
    public fun getJson(key: String, default: JsonElement, context: Map<String, JsonElement>): JsonElement = Read.json(read(key, context), default)

    /**
     * Listens for new rules arriving.
     *
     * @param listener Called with every feature's key, those before and after, sorted, since any device's value may have
     * changed. It is called where the download ran (the client's [ViaVeritas.scope], or the caller of [refresh]); what
     * it throws is logged.
     * @return A function that stops listening.
     */
    public fun onChange(listener: (List<String>) -> Unit): () -> Unit = listeners.add(listener)

    /**
     * Records an event of a device that the app's metrics count (`purchase`, `signup`), sent with the next batch.
     *
     * @param context The device it happened on; its `device_id`, `user_id`, `platform`, `app_version`, `os_version`,
     * `language` and `country` go with the event. Without a `device_id` of 1 to 255 characters the event is dropped
     * (logged).
     * @param name The event's name, 1 to 128 characters, as the experiment's metrics name it.
     * @param amount What Sum and Average metrics add up; sent only when finite.
     * @param properties Details of the event: the first 50 are sent, as [Experiments.track] takes them.
     * @throws IllegalArgumentException when [name] is empty or longer than 128 characters.
     */
    public fun track(context: Map<String, JsonElement>, name: String, amount: Double? = null, properties: Map<String, JsonElement> = emptyMap()) {
        val event = trackEvent(name, amount, properties)
        val deviceId = deviceIdOf(context)
        if (deviceId == null) {
            client.logger.warn("event dropped: a device's device_id must be text of 1 to 255 characters")
            return
        }
        client.enqueue(EVENTS_ROUTE, event + device(deviceId, context))
    }

    /** Stops asking for the rules again. The rules held still answer; [ViaVeritas.shutdown] sends the events that wait. */
    public fun close() {
        timer?.cancel()
    }

    private companion object {
        const val SEEN_MAX = 50_000
    }
}
