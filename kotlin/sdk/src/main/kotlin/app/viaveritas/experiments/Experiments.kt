package app.viaveritas.experiments

import app.viaveritas.core.AppKey
import app.viaveritas.core.ViaVeritas
import app.viaveritas.core.textOrNull
import app.viaveritas.experiments.engine.Evaluation
import kotlinx.coroutines.CancellationException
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
 *
 * On start, the values kept from the last run (when they were this device's and this user's) are served at once, then
 * read from the API. They are read again every [refreshIntervalMs] (5 minutes), when the app comes back to the screen
 * and they are over [foregroundAfterMs] (a minute) old, when the user or the attributes change, and on [refresh]. A read
 * that fails keeps the values held, and nothing it does throws. A read whose answer comes after the user or the
 * attributes changed is made again, so one user's values never reach another; a change of user drops the values held at
 * once (the getters answer their fallback) until the new user's are read.
 *
 * It is safe to use from any thread. Its reads run on the client's [ViaVeritas.scope], so [onChange] listeners are
 * called off the main thread. Use it in apps; on a server, with a server key, use [LocalExperiments].
 *
 * ```kotlin
 * val client = ViaVeritas("vvpk_live_…")
 * val flags = Experiments(client)
 * lifecycleScope.launch { flags.ready() }   // the first read, or 3 s with the values kept
 *
 * if (flags.getBoolean("new-checkout", false)) showNewCheckout()
 * val label = flags.getString("button-label", "Buy")
 * flags.onChange { keys -> runOnUiThread { render() } }
 * flags.track("purchase", amount = 24.9)
 * ```
 *
 * @constructor Starts reading the device's values: the kept ones at once, then the API's. Nothing waits for it; [ready]
 * does.
 * @property client The app's connection, made with a client key (`vvpk_…`): what this reads through, and whose events
 * it queues.
 * @param refreshIntervalMs Values are read again this often while the app is open (ms, 5 minutes); 0 reads them only on
 * start, on [refresh], on coming back to the screen and when the user or the attributes change.
 * @param foregroundAfterMs Coming back to the screen reads the values again when they are older than this (ms, a minute).
 * @throws IllegalArgumentException when the client's key is a server key: a server evaluates with [LocalExperiments].
 */
public class Experiments(
    public val client: ViaVeritas,
    private val refreshIntervalMs: Long = 300_000,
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
    private var generation = 0L
    private var user: String? = client.userId
    @Volatile private var lastRead = -1L

    init {
        require(client.keyKind == AppKey.Kind.CLIENT) { "ViaVeritas: Experiments takes a client key (vvpk_…); a server key evaluates with LocalExperiments" }
        restore()
        cleanup += client.onContextChange {
            contextChanged()
            client.scope.launch { refresh() }
        }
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

    /**
     * Waits for the first read from the API, at most [timeoutMs]; the values kept from last time serve meanwhile.
     *
     * Calling it is optional: the getters answer at once, with the values kept or the fallback. Wait for it before
     * reading a value that must not change on screen (a first screen's layout). It never throws, even when the read
     * fails.
     *
     * ```kotlin
     * lifecycleScope.launch {
     *     flags.ready()
     *     render(flags.getString("home-layout", "grid"))
     * }
     * ```
     *
     * @param timeoutMs How long to wait at most (ms, 3 s).
     */
    public suspend fun ready(timeoutMs: Long = 3_000) {
        withTimeoutOrNull(timeoutMs) { first.await() }
    }

    /**
     * Reads the values again now, without waiting for the interval. A call made while a read is under way waits for it
     * instead of starting another, and reads again after it when the user or the attributes changed since that read
     * began. It never throws: on failure the values held stay, and the failure is logged.
     */
    public suspend fun refresh() {
        val wanted = synchronized(this) { generation }
        if (loading.isLocked) return loading.withLock { if (lastRead < wanted) load() }
        loading.withLock { load() }
    }

    private suspend fun load() {
        repeat(MAX_TRIES) {
            val read = synchronized(this) { generation }
            try {
                val context = client.context()
                val response = client.request("POST", "experiments/v1/evaluate", JsonObject(mapOf("context" to JsonObject(context))))
                val body = response.body as? JsonObject
                if (body == null) {
                    lastRead = read
                    return
                }
                val next = (body["features"] as? JsonObject).orEmpty().mapNotNull { (key, it) -> Evaluation.fromJson(it)?.let { evaluation -> key to evaluation } }.toMap()
                val nextVersion = body["version"].textOrNull
                if (!apply(next, nextVersion, read)) return@repeat
                readAt = System.currentTimeMillis()
                lastRead = read
                val kept = JsonObject(mapOf(
                    "device_id" to JsonPrimitive(client.deviceId),
                    "user_id" to (context["user_id"] ?: JsonNull),
                    "version" to (nextVersion?.let(::JsonPrimitive) ?: JsonNull),
                    "features" to JsonObject(next.mapValues { it.value.toJson() }),
                ))
                runCatching { client.storage.set(client.storageKey("experiments"), kept.toString()) }
                return
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                lastRead = read
                client.logger.warn("could not read the feature values; keeping those held: ${error.message}")
                return
            }
        }
        client.logger.warn("the user or the attributes kept changing while the feature values were read; keeping those held")
    }

    private fun restore() {
        val kept = runCatching { client.storage.get(client.storageKey("experiments"))?.let { Json.parseToJsonElement(it) as? JsonObject } }.getOrNull() ?: return
        if (kept["device_id"].textOrNull != client.deviceId || kept["user_id"].textOrNull != client.userId) return
        apply((kept["features"] as? JsonObject).orEmpty().mapNotNull { (key, it) -> Evaluation.fromJson(it)?.let { evaluation -> key to evaluation } }.toMap(), kept["version"].textOrNull, generation)
    }

    private fun contextChanged() {
        val dropped = synchronized(this) {
            generation += 1
            val now = client.userId
            if (now == user) return@synchronized emptyList()
            user = now
            val keys = features.keys.sorted()
            features = emptyMap()
            version = null
            keys
        }
        listeners.emit(dropped)
    }

    /** Takes the values a read for context [read] answered; false when the context changed since. */
    private fun apply(next: Map<String, Evaluation>, nextVersion: String?, read: Long): Boolean {
        val changed = synchronized(this) {
            if (read != generation) return false
            val keys = next.keys + features.keys
            val changed = keys.filter { next[it] != features[it] }.sorted()
            features = next
            version = nextVersion
            changed
        }
        listeners.emit(changed)
        return true
    }

    /**
     * How a feature was decided for this device, without reporting an exposure: for debugging, or to show which variant a
     * device is in.
     *
     * [Evaluation.reason] says why: `override` (a test device), `disabled` (the feature is off), `prerequisite` (another
     * feature it needs didn't match), `force`, `rollout` or `experiment` (the rule [Evaluation.ruleId] took the device),
     * `default` (no rule did), `quota` (the organization's monthly devices ran out: the default), or `unknown` (no such
     * feature). An experiment's also names [Evaluation.experimentId] and [Evaluation.variant].
     *
     * @param key The feature's key.
     * @return The evaluation, or null before the first read, or for a key the API didn't answer.
     * @see all
     */
    public fun evaluation(key: String): Evaluation? = features[key]

    /**
     * Every value held, by feature key, without reporting exposures.
     *
     * @return A new map; empty before the first read.
     */
    public fun all(): Map<String, JsonElement> = features.mapValues { it.value.value ?: JsonNull }

    /** The version of the app's rules the values came from; null before the first read. */
    public val rulesetVersion: String? get() = version

    /** A number that goes up each time any value changes: what a UI's state can compare. */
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

    /**
     * A feature's value for this device as yes or no: a feature flag.
     *
     * Answers at once from the values held, never waiting for the API. When the value came from an experiment, the first
     * read of each variant reports an exposure (what the experiment's results count); reading it again doesn't.
     *
     * ```kotlin
     * if (flags.getBoolean("new-checkout", false)) showNewCheckout()
     * ```
     *
     * @param key The feature's key, as the portal shows it.
     * @param default What to answer when the value is missing (before the first read, an unknown key, null) or isn't a
     * boolean.
     * @return The feature's value, or [default].
     * @see evaluation to read how it was decided without reporting anything.
     */
    public fun getBoolean(key: String, default: Boolean): Boolean = Read.bool(read(key), default)

    /**
     * A feature's value for this device as text: remote config, a variant's label.
     *
     * Answers at once from the values held; an experiment's value reports its exposure once per variant, as [getBoolean]
     * does.
     *
     * @param key The feature's key.
     * @param default What to answer when the value is missing, null, or isn't text.
     * @return The feature's value, or [default].
     */
    public fun getString(key: String, default: String): String = Read.string(read(key), default)

    /**
     * A feature's value for this device as a number: a limit, a price, a delay.
     *
     * Answers at once from the values held; an experiment's value reports its exposure once per variant, as [getBoolean]
     * does.
     *
     * @param key The feature's key.
     * @param default What to answer when the value is missing, null, or isn't a finite number.
     * @return The feature's value, or [default].
     */
    public fun getDouble(key: String, default: Double): Double = Read.number(read(key), default)

    /**
     * A feature's value for this device as a whole number. A number with a fraction is cut toward zero (`2.7` is 2).
     *
     * Answers at once from the values held; an experiment's value reports its exposure once per variant, as [getBoolean]
     * does.
     *
     * @param key The feature's key.
     * @param default What to answer when the value is missing, null, or isn't a finite number.
     * @return The feature's value, or [default].
     */
    public fun getInt(key: String, default: Int): Int = Read.number(read(key), default.toDouble()).toInt()

    /**
     * A feature's value for this device as any JSON value: an object, a list, or a scalar, as it is.
     *
     * Answers at once from the values held; an experiment's value reports its exposure once per variant, as [getBoolean]
     * does.
     *
     * ```kotlin
     * val onboarding = flags.getJson("onboarding", buildJsonObject { put("steps", 3) }).jsonObject
     * ```
     *
     * @param key The feature's key.
     * @param default What to answer when the value is missing or JSON null.
     * @return The feature's value, or [default].
     */
    public fun getJson(key: String, default: JsonElement): JsonElement = Read.json(read(key), default)

    /**
     * Listens for values changing: after a read from the API. The values kept from last time are restored in the
     * constructor, before any listener can be added.
     *
     * @param listener Called with the keys whose values (or how they were decided) changed, sorted. It is called where
     * the read ran: the client's [ViaVeritas.scope] (not the main thread), or the caller of [refresh]; what it throws is
     * logged.
     * @return A function that stops listening.
     */
    public fun onChange(listener: (List<String>) -> Unit): () -> Unit = listeners.add(listener)

    /**
     * Records an event the app's metrics count (`purchase`, `signup`), sent with the next batch.
     *
     * The event carries the device's id, the user's id, the time, and the device's `platform`, `app_version`,
     * `os_version`, `language` and `country` (never the app's own attributes).
     *
     * ```kotlin
     * flags.track("purchase", amount = 24.9, properties = mapOf("sku" to JsonPrimitive("A-1")))
     * ```
     *
     * @param name The event's name, 1 to 128 characters, as the experiment's metrics name it.
     * @param amount What Sum and Average metrics add up (a price, a duration); sent only when finite.
     * @param properties Details of the event: the first 50 the API takes are sent, each a name of 1 to 64 characters and
     * a value that is text (up to 1024 characters), a finite number, yes or no, or null; any other is left out.
     * @throws IllegalArgumentException when [name] is empty or longer than 128 characters.
     */
    public fun track(name: String, amount: Double? = null, properties: Map<String, JsonElement> = emptyMap()) {
        client.enqueue(EVENTS_ROUTE, trackEvent(name, amount, properties) + eventDevice(client.attributes))
    }

    /**
     * Sets who uses the device from now on, and tells the API: the values are read again for them, and an `identify`
     * event links the device to the user.
     *
     * Call it when a user signs in, and with null when they sign out (the values are read again; no event is sent).
     *
     * @param userId The signed-in user's id, or null.
     * @see ViaVeritas.setUserId, which sets the user without the event.
     */
    public fun identify(userId: String?) {
        client.setUserId(userId)
        if (userId != null) client.enqueue(EVENTS_ROUTE, mapOf("type" to JsonPrimitive("identify"), "user_id" to JsonPrimitive(userId)) + eventDevice(client.attributes))
    }

    /**
     * Stops reading values: the interval, and listening to the client. The values held still answer, and the client goes
     * on ([ViaVeritas.shutdown] sends what waits).
     */
    public fun close() {
        timer?.cancel()
        cleanup.forEach { it() }
        cleanup.clear()
    }

    private companion object {
        const val MAX_TRIES = 5
    }
}
