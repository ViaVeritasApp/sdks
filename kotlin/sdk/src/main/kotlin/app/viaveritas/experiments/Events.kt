package app.viaveritas.experiments

import app.viaveritas.core.Scalar
import app.viaveritas.core.scalar
import app.viaveritas.experiments.engine.Evaluation
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger

/** Where every experiments event goes. */
internal const val EVENTS_ROUTE = "experiments/v1/events"

/** The device's description an event carries, only as the API's event takes it: any other field refuses the batch. */
internal fun eventDevice(attributes: Map<String, JsonElement>): Map<String, JsonElement> = buildMap {
    for ((key, max) in listOf("platform" to 32, "app_version" to 64, "os_version" to 64, "language" to 16)) {
        val value = (attributes[key].scalar() as? Scalar.Text)?.value
        if (!value.isNullOrEmpty() && value.length <= max) put(key, JsonPrimitive(value))
    }
    val country = (attributes["country"].scalar() as? Scalar.Text)?.value
    if (country != null && COUNTRY.matches(country)) put("country", JsonPrimitive(country.uppercase()))
}

private val COUNTRY = Regex("^[A-Za-z]{2}$")

internal fun exposureEvent(feature: String, evaluation: Evaluation): Map<String, JsonElement> = buildMap {
    put("type", JsonPrimitive("exposure"))
    put("feature", JsonPrimitive(feature))
    put("value", evaluation.value ?: JsonNull)
    evaluation.ruleId?.let { put("rule_id", JsonPrimitive(it)) }
    evaluation.experimentId?.let { put("experiment_id", JsonPrimitive(it)) }
    evaluation.variant?.let { put("variant", JsonPrimitive(it)) }
}

internal fun trackEvent(name: String, amount: Double?, properties: Map<String, JsonElement>): Map<String, JsonElement> {
    require(name.isNotEmpty() && name.length <= 128) { "ViaVeritas: an event name is 1 to 128 characters" }
    return buildMap {
        put("type", JsonPrimitive("track"))
        put("name", JsonPrimitive(name))
        if (amount != null && amount.isFinite()) put("amount", JsonPrimitive(amount))
        val kept = properties.entries.asSequence().filter { (name, value) -> name.length in 1..64 && isPropertyValue(value) }.take(50).associate { it.key to it.value }
        if (kept.isNotEmpty()) put("properties", JsonObject(kept))
    }
}

private fun isPropertyValue(value: JsonElement): Boolean {
    if (value is JsonNull) return true
    if (value !is JsonPrimitive) return false
    return when (val scalar = value.scalar()) {
        is Scalar.Text -> scalar.value.length <= 1024
        is Scalar.Number -> scalar.value.isFinite()
        is Scalar.Bool -> true
        null -> false
    }
}

/** A value read as a type: the fallback when it is missing or of another type. */
internal object Read {
    fun bool(value: JsonElement?, fallback: Boolean) = (value.scalar() as? Scalar.Bool)?.value ?: fallback
    fun string(value: JsonElement?, fallback: String) = (value.scalar() as? Scalar.Text)?.value ?: fallback
    fun number(value: JsonElement?, fallback: Double) = (value.scalar() as? Scalar.Number)?.value?.takeIf { it.isFinite() } ?: fallback
    fun json(value: JsonElement?, fallback: JsonElement) = value?.takeIf { it !is JsonNull } ?: fallback
}

/** Listeners of the features whose values changed. */
internal class Listeners(private val onError: (Throwable) -> Unit) {
    private val listeners = CopyOnWriteArrayList<(List<String>) -> Unit>()
    private val count = AtomicInteger()
    val revision: Int get() = count.get()

    fun add(listener: (List<String>) -> Unit): () -> Unit {
        listeners.add(listener)
        return { listeners.remove(listener) }
    }

    fun emit(changed: List<String>) {
        if (changed.isEmpty()) return
        count.incrementAndGet()
        listeners.forEach { runCatching { it(changed) }.onFailure(onError) }
    }
}
