package app.viaveritas.experiments.engine

import app.viaveritas.core.Scalar
import app.viaveritas.core.canonicalJson
import app.viaveritas.core.jsString
import app.viaveritas.core.scalar
import app.viaveritas.core.textOrNull
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

/** How a feature was decided for a device. An experiment's names the experiment and variant, which the exposure reports. */
public data class Evaluation(
    val value: JsonElement?,
    /** `unknown`, `override`, `disabled`, `prerequisite`, `force`, `rollout`, `experiment`, `default` or `quota`. */
    val reason: String,
    val ruleId: String? = null,
    val experimentId: String? = null,
    val variant: String? = null,
) {
    /** As the API answers it. */
    public fun toJson(): JsonObject = JsonObject(buildMap {
        put("value", value ?: JsonNull)
        put("reason", JsonPrimitive(reason))
        ruleId?.let { put("rule_id", JsonPrimitive(it)) }
        experimentId?.let { put("experiment_id", JsonPrimitive(it)) }
        variant?.let { put("variant", JsonPrimitive(it)) }
    })

    public companion object {
        public fun fromJson(json: JsonElement?): Evaluation? {
            val obj = json as? JsonObject ?: return null
            return Evaluation(obj["value"], obj["reason"].textOrNull ?: return null, obj["rule_id"].textOrNull, obj["experiment_id"].textOrNull, obj["variant"].textOrNull)
        }
    }
}

/**
 * A feature's value for a device: a test device's forced value, else the default while the feature is off or a
 * prerequisite fails, else the first rule that takes the device, else the default. A feature the ruleset doesn't serve
 * is `unknown`, null: the app keeps the fallback its code holds.
 */
public fun evaluateFeature(ruleset: Ruleset, key: String, context: Map<String, JsonElement>, chain: List<String> = emptyList()): Evaluation {
    val feature = ruleset.features[key] ?: return Evaluation(null, "unknown")

    val deviceId = (context["device_id"].scalar() as? Scalar.Text)?.value
    if (deviceId != null) ruleset.overrides[deviceId]?.get(key)?.let { return Evaluation(it, "override") }

    if (!feature.enabled) return Evaluation(feature.default, "disabled")

    for (prerequisite in feature.prerequisites) {
        val met = prerequisite.key !in chain &&
            canonicalJson(evaluateFeature(ruleset, prerequisite.key, context, chain + key).value) == canonicalJson(prerequisite.value)
        if (!met) return Evaluation(feature.default, "prerequisite")
    }

    for (rule in feature.rules) {
        if (!matches(rule.conditions, context, ruleset)) continue
        if (rule.type == "force") return Evaluation(rule.value ?: JsonNull, "force", rule.id)

        val id = when (val raw = context[rule.bucketBy ?: "device_id"].scalar()) {
            is Scalar.Text -> raw.value.takeIf { it.isNotEmpty() }
            is Scalar.Number -> jsString(raw.value)
            is Scalar.Bool -> raw.value.toString()
            null -> null
        } ?: continue

        if (rule.type == "rollout") {
            if (bucket(rule.salt ?: "", id) < (rule.coverage ?: 0)) return Evaluation(rule.value ?: JsonNull, "rollout", rule.id)
            continue
        }

        val experiment = rule.experiment ?: continue
        val variant = assignVariant(ruleset, experiment, id) ?: continue
        return Evaluation(variant.value, "experiment", rule.id, experiment.id, variant.key)
    }

    return Evaluation(feature.default, "default")
}

/**
 * The variant a device gets, or none when the experiment doesn't take it: held out, outside its layer slice, or above
 * its traffic. The variant comes from a second hash, so changing the traffic never moves a device to another variant.
 */
public fun assignVariant(ruleset: Ruleset, experiment: Ruleset.Experiment, id: String): Ruleset.Variant? {
    ruleset.holdout?.let { if (bucket(it.salt, id) < it.coverage) return null }

    val layer = experiment.layer
    if (layer != null) {
        val slot = bucket(layer.salt, id)
        if (slot < layer.from || slot >= layer.to) return null
    } else if (bucket(experiment.salt, id) >= experiment.traffic) {
        return null
    }

    val point = bucket("${experiment.salt}:variant", id)
    var reached = 0
    for (variant in experiment.variants) {
        reached += variant.weight
        if (point < reached) return variant
    }
    return experiment.variants.lastOrNull()
}

/** Every feature the ruleset serves, for one device. */
public fun evaluateAll(ruleset: Ruleset, context: Map<String, JsonElement>): Map<String, Evaluation> =
    ruleset.features.keys.associateWith { evaluateFeature(ruleset, it, context) }
