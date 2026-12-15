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

/**
 * How a feature was decided for a device. An experiment's names the experiment and variant, which the exposure reports.
 *
 * @property value The feature's value; null for an `unknown` feature.
 * @property reason Why: `unknown` (no such feature), `override` (a test device), `disabled` (the feature is off),
 * `prerequisite` (another feature it needs didn't match), `force`, `rollout` or `experiment` (the rule [ruleId] took
 * the device), `default` (no rule did), or `quota` (the organization's monthly devices ran out: the default).
 * @property ruleId The rule that decided it, for `force`, `rollout` and `experiment`.
 * @property experimentId The experiment, for `experiment`.
 * @property variant The variant's key, for `experiment`.
 */
public data class Evaluation(
    val value: JsonElement?,
    val reason: String,
    val ruleId: String? = null,
    val experimentId: String? = null,
    val variant: String? = null,
) {
    /**
     * The evaluation as the API answers it.
     *
     * @return `{value, reason, rule_id?, experiment_id?, variant?}`.
     */
    public fun toJson(): JsonObject = JsonObject(buildMap {
        put("value", value ?: JsonNull)
        put("reason", JsonPrimitive(reason))
        ruleId?.let { put("rule_id", JsonPrimitive(it)) }
        experimentId?.let { put("experiment_id", JsonPrimitive(it)) }
        variant?.let { put("variant", JsonPrimitive(it)) }
    })

    public companion object {
        /**
         * Reads an evaluation as the API answers it.
         *
         * @param json `{value, reason, rule_id?, experiment_id?, variant?}`.
         * @return The evaluation, or null when [json] isn't an object with a `reason`.
         */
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
 *
 * The engine is the API's, ported line for line, and checked against the shared test vectors.
 * [app.viaveritas.experiments.LocalExperiments] calls it; call it directly only to evaluate a ruleset you hold yourself.
 *
 * @param ruleset The app's rules.
 * @param key The feature's key.
 * @param context The device's attributes, `device_id` among them.
 * @param known What this device was already given, by feature key, null while a feature is being worked out (one that
 * asks for itself is never met); leave it out, or share one map across the features of one device.
 * @return How the feature is decided for the device.
 */
public fun evaluateFeature(ruleset: Ruleset, key: String, context: Map<String, JsonElement>, known: MutableMap<String, Evaluation?> = HashMap()): Evaluation {
    known[key]?.let { return it }

    known[key] = null
    val evaluation = evaluate(ruleset, key, context, known)
    known[key] = evaluation
    return evaluation
}

private fun evaluate(ruleset: Ruleset, key: String, context: Map<String, JsonElement>, known: MutableMap<String, Evaluation?>): Evaluation {
    val feature = ruleset.features[key] ?: return Evaluation(null, "unknown")

    val deviceId = (context["device_id"].scalar() as? Scalar.Text)?.value
    if (deviceId != null) ruleset.overrides[deviceId]?.get(key)?.let { return Evaluation(it, "override") }

    if (!feature.enabled) return Evaluation(feature.default, "disabled")

    for (prerequisite in feature.prerequisites) {
        val met = !(known.containsKey(prerequisite.key) && known[prerequisite.key] == null) &&
            canonicalJson(evaluateFeature(ruleset, prerequisite.key, context, known).value) == canonicalJson(prerequisite.value)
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
 *
 * @param ruleset The app's rules, for their holdout.
 * @param experiment The experiment.
 * @param id What the device is bucketed by (its `device_id`, or the rule's `bucket_by` attribute), as text.
 * @return The variant, or null when the experiment doesn't take the device.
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

/**
 * Every feature the ruleset serves, for one device.
 *
 * @param ruleset The app's rules.
 * @param context The device's attributes, `device_id` among them.
 * @return Each feature's evaluation, by key.
 */
public fun evaluateAll(ruleset: Ruleset, context: Map<String, JsonElement>): Map<String, Evaluation> {
    val known = HashMap<String, Evaluation?>()
    return ruleset.features.keys.associateWith { evaluateFeature(ruleset, it, context, known) }
}
