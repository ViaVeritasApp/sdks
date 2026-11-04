package app.viaveritas.experiments.engine

import app.viaveritas.core.numberOrNull
import app.viaveritas.core.textOrNull
import app.viaveritas.core.boolOrNull
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject

/**
 * Everything one app's environment serves, as `GET experiments/v1/config` hands it to a server key (`format` 2):
 * features by key, segments by id, and the values test devices are forced to. Conditions stay JSON, read as they are
 * matched, as the API's engine reads them.
 *
 * Shares (coverage, traffic, weights) are hundredths of a percent, 0 to 10000. Made only by [parse].
 *
 * @property appId The app's id.
 * @property environment The app's environment the key serves.
 * @property attributes Every attribute the rules may read, by name, with the type it is compared as: `string`,
 * `number`, `boolean` or `version`.
 * @property features Every feature, by key.
 * @property segments Every segment's conditions, by id.
 * @property overrides The values test devices are forced to: by device id, then by feature key.
 * @property holdout The share of devices held out of every experiment, or null.
 */
public class Ruleset private constructor(
    public val appId: String,
    public val environment: Environment,
    public val attributes: Map<String, String>,
    public val features: Map<String, Feature>,
    public val segments: Map<String, JsonElement>,
    public val overrides: Map<String, Map<String, JsonElement>>,
    public val holdout: Holdout?,
) {
    /**
     * The app's environment the key serves: one of its own, of kind `production` or `development`.
     *
     * @property id The environment's id.
     * @property name Its name, as the portal shows it.
     * @property kind `production` or `development`.
     */
    public class Environment(public val id: String, public val name: String, public val kind: String)

    /**
     * The devices held out of every experiment: those whose bucket for [salt] is below [coverage].
     *
     * @property salt What the holdout's buckets are hashed with.
     * @property coverage The share held out (0–10000).
     */
    public class Holdout(public val salt: String, public val coverage: Int)

    /**
     * The slice of a layer an experiment runs in, so experiments in one layer never share a device.
     *
     * @property salt What the layer's buckets are hashed with.
     * @property from The slice's first bucket.
     * @property to The bucket past its last.
     */
    public class Layer(public val salt: String, public val from: Int, public val to: Int)

    /**
     * One of an experiment's variants.
     *
     * @property key The variant's key, which evaluations and exposures name.
     * @property value The value it gives.
     * @property weight Its share of the experiment's devices (0–10000).
     */
    public class Variant(public val key: String, public val value: JsonElement, public val weight: Int)

    /**
     * A running experiment: a device it takes gets the variant its second hash falls in.
     *
     * @property id The experiment's id, which its exposures name.
     * @property salt What its buckets are hashed with.
     * @property traffic The share of devices it takes (0–10000), when it isn't in a [layer].
     * @property variants Its variants, in order.
     * @property layer The slice of a layer it runs in, or null.
     */
    public class Experiment(public val id: String, public val salt: String, public val traffic: Int, public val variants: List<Variant>, public val layer: Layer?)

    /**
     * Another feature that must have [value] for a device before the feature's rules are tried.
     *
     * @property key The other feature's key.
     * @property value The value it must have.
     */
    public class Prerequisite(public val key: String, public val value: JsonElement)

    /**
     * One of a feature's rules, tried in order: the first that takes the device decides its value.
     *
     * @property id The rule's id, which an evaluation names as its rule.
     * @property type `force` (gives [value]), `rollout` (gives [value] to [coverage] of the devices) or `experiment`
     * (assigns a variant of [experiment]).
     * @property conditions Who the rule is for, as JSON; null for everyone.
     * @property value The value a `force` or `rollout` rule gives.
     * @property coverage A rollout's share of devices (0–10000).
     * @property salt What a rollout's buckets are hashed with.
     * @property bucketBy The attribute devices are bucketed by; `device_id` when null.
     * @property experiment An `experiment` rule's experiment.
     */
    public class Rule(
        public val id: String,
        public val type: String,
        public val conditions: JsonElement?,
        public val value: JsonElement?,
        public val coverage: Int?,
        public val salt: String?,
        public val bucketBy: String?,
        public val experiment: Experiment?,
    )

    /**
     * One feature as the rules hold it.
     *
     * @property type The type its values are of: `boolean`, `string`, `number` or `json`.
     * @property default Its value when it is off, a prerequisite fails, or no rule takes the device.
     * @property enabled Its kill switch: off, every device gets [default].
     * @property prerequisites Other features that must have the given values first.
     * @property rules Its rules, in order.
     */
    public class Feature(public val type: String, public val default: JsonElement, public val enabled: Boolean, public val prerequisites: List<Prerequisite>, public val rules: List<Rule>)

    public companion object {
        /**
         * Reads a ruleset as `GET experiments/v1/config` answers it (its `ruleset`).
         *
         * @param json The ruleset's JSON.
         * @return The ruleset; null for a format this SDK doesn't know (only `2`), or a shape it can't read.
         */
        public fun parse(json: JsonElement): Ruleset? {
            val root = json as? JsonObject ?: return null
            if (root["format"].numberOrNull != 2.0) return null
            fun obj(value: JsonElement?) = value as? JsonObject
            fun list(value: JsonElement?) = (value as? JsonArray).orEmpty()
            fun int(value: JsonElement?) = value.numberOrNull?.toInt()

            val features = obj(root["features"]).orEmpty().mapNotNull { (key, raw) ->
                val feature = obj(raw) ?: return@mapNotNull null
                val rules = list(feature["rules"]).mapNotNull { rawRule ->
                    val rule = obj(rawRule) ?: return@mapNotNull null
                    val id = rule["id"].textOrNull ?: return@mapNotNull null
                    val type = rule["type"].textOrNull ?: return@mapNotNull null
                    val experiment = obj(rule["experiment"])?.let { it ->
                        val experimentId = it["id"].textOrNull ?: return@let null
                        val salt = it["salt"].textOrNull ?: return@let null
                        val layer = obj(it["layer"])?.let { layer ->
                            val layerSalt = layer["salt"].textOrNull
                            val from = int(layer["from"])
                            val to = int(layer["to"])
                            if (layerSalt != null && from != null && to != null) Layer(layerSalt, from, to) else null
                        }
                        val variants = list(it["variants"]).mapNotNull { rawVariant ->
                            val variant = obj(rawVariant) ?: return@mapNotNull null
                            Variant(variant["key"].textOrNull ?: return@mapNotNull null, variant["value"] ?: JsonNull, int(variant["weight"]) ?: 0)
                        }
                        Experiment(experimentId, salt, int(it["traffic"]) ?: 0, variants, layer)
                    }
                    Rule(id, type, rule["conditions"]?.takeIf { it !is JsonNull }, rule["value"], int(rule["coverage"]), rule["salt"].textOrNull, rule["bucket_by"].textOrNull, experiment)
                }
                val prerequisites = list(feature["prerequisites"]).mapNotNull { rawPrerequisite ->
                    val it = obj(rawPrerequisite) ?: return@mapNotNull null
                    Prerequisite(it["key"].textOrNull ?: return@mapNotNull null, it["value"] ?: JsonNull)
                }
                key to Feature(feature["type"].textOrNull ?: "json", feature["default"] ?: JsonNull, feature["enabled"].boolOrNull ?: false, prerequisites, rules)
            }.toMap()

            val holdout = obj(root["holdout"])?.let { holdout ->
                val salt = holdout["salt"].textOrNull
                val coverage = int(holdout["coverage"])
                if (salt != null && coverage != null) Holdout(salt, coverage) else null
            }
            return Ruleset(
                appId = root["app_id"].textOrNull ?: "",
                environment = obj(root["environment"]).let { Environment(it?.get("id").textOrNull ?: "", it?.get("name").textOrNull ?: "", it?.get("kind").textOrNull ?: "") },
                attributes = obj(root["attributes"]).orEmpty().mapNotNull { (key, it) -> it.textOrNull?.let { type -> key to type } }.toMap(),
                features = features,
                segments = obj(root["segments"]).orEmpty(),
                overrides = obj(root["overrides"]).orEmpty().mapNotNull { (key, it) -> obj(it)?.let { values -> key to values.toMap() } }.toMap(),
                holdout = holdout,
            )
        }
    }
}
