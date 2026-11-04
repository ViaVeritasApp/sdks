package app.viaveritas.experiments

import app.viaveritas.core.canonicalJson
import app.viaveritas.core.numberOrNull
import app.viaveritas.core.textOrNull
import app.viaveritas.experiments.engine.Ruleset
import app.viaveritas.experiments.engine.bucket
import app.viaveritas.experiments.engine.compareVersions
import app.viaveritas.experiments.engine.evaluateFeature
import app.viaveritas.experiments.engine.murmur3
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import java.io.File
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull

/** The vectors every SDK and the API run (`spec/test-vectors/experiments.json`): any difference fails. */
class VectorsTest {
    private val vectors = Json.parseToJsonElement(File(System.getProperty("viaveritas.vectors")).readText()).jsonObject

    @Test
    fun format() = assertEquals(1.0, vectors["format"].numberOrNull)

    @Test
    fun murmur3() {
        for (it in vectors["murmur3"]!!.jsonArray.map { it.jsonObject }) {
            assertEquals(it["hash"].numberOrNull!!.toLong(), murmur3(it["input"].textOrNull!!, it["seed"].numberOrNull!!.toLong().toInt()), it["input"].textOrNull)
        }
    }

    @Test
    fun bucket() {
        for (it in vectors["bucket"]!!.jsonArray.map { it.jsonObject }) {
            assertEquals(it["bucket"].numberOrNull!!.toInt(), bucket(it["salt"].textOrNull!!, it["id"].textOrNull!!))
        }
    }

    @Test
    fun versions() {
        for (it in vectors["versions"]!!.jsonArray.map { it.jsonObject }) {
            assertEquals(it["compare"].numberOrNull?.toInt(), compareVersions(it["a"].textOrNull!!, it["b"].textOrNull!!), "${it["a"]} vs ${it["b"]}")
        }
    }

    @Test
    fun evaluate() {
        val evaluate = vectors["evaluate"]!!.jsonObject
        val ruleset = assertNotNull(Ruleset.parse(evaluate["ruleset"]!!))
        for (it in evaluate["cases"]!!.jsonArray.map { it.jsonObject }) {
            val result = evaluateFeature(ruleset, it["feature"].textOrNull!!, it["context"]!!.jsonObject)
            val expected = JsonObject(buildMap {
                put("value", it["value"] ?: JsonNull)
                put("reason", it["reason"]!!)
                it["rule_id"]?.let { rule -> put("rule_id", rule) }
            })
            val actual = JsonObject(buildMap {
                put("value", result.value ?: JsonNull)
                put("reason", JsonPrimitive(result.reason))
                result.ruleId?.let { rule -> put("rule_id", JsonPrimitive(rule)) }
            })
            assertEquals(canonicalJson(expected), canonicalJson(actual), it["name"].textOrNull)
        }
    }
}
