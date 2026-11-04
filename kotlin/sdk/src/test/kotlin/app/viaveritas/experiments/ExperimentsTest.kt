package app.viaveritas.experiments

import app.viaveritas.core.HttpRequest
import app.viaveritas.core.HttpResponse
import app.viaveritas.core.KeyValueStorage
import app.viaveritas.core.MemoryStorage
import app.viaveritas.core.Transport
import app.viaveritas.core.ViaVeritas
import app.viaveritas.core.ViaVeritasLogger
import app.viaveritas.core.ViaVeritasOptions
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.util.Collections
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertTrue

private class Api(private val handler: (HttpRequest) -> Triple<Int, String?, Map<String, String>>) : Transport {
    val seen: MutableList<HttpRequest> = Collections.synchronizedList(mutableListOf())

    override suspend fun send(request: HttpRequest): HttpResponse {
        seen += request
        val (status, body, headers) = handler(request)
        return HttpResponse(status, body ?: "", headers.mapKeys { it.key.lowercase() })
    }

    val events: List<JsonObject> get() = seen.filter { it.url.endsWith("/events") }.flatMap { Json.parseToJsonElement(it.body!!).jsonObject["events"]!!.jsonArray.map { e -> e.jsonObject } }
}

private object Quiet : ViaVeritasLogger {
    override fun error(message: String) {}
}

class ExperimentsTest {
    private val clientKey = "vvpk_live_abcdefghijklmnopqrstuvwxyz012345"
    private val serverKey = "vvsk_live_abcdefghijklmnopqrstuvwxyz0123456789abcd"
    private val experiment = "11111111-1111-4111-8111-111111111111"
    private val rule = "22222222-2222-4222-8222-222222222222"

    private val evaluated = """{"version":"v1","features":{
        "new-checkout":{"value":true,"reason":"rollout","rule_id":"$rule"},
        "button-label":{"value":"Buy now","reason":"experiment","rule_id":"$rule","experiment_id":"$experiment","variant":"treatment"},
        "limit":{"value":5,"reason":"default"},
        "theme":{"value":{"dark":true},"reason":"force","rule_id":"$rule"}}}"""

    private fun client(api: Api, key: String = clientKey, storage: KeyValueStorage = MemoryStorage(), attributes: Map<String, JsonElement> = emptyMap()) =
        ViaVeritas(key, ViaVeritasOptions(attributes = attributes, storage = storage, transport = api, flushIntervalMs = 0, logger = Quiet))

    private fun text(vararg pairs: Pair<String, String>) = pairs.associate { it.first to JsonPrimitive(it.second) as JsonElement }

    @Test
    fun `a client key reads its values, typed, with fallbacks`() = runBlocking {
        val api = Api { if (it.url.endsWith("/evaluate")) Triple(200, evaluated, emptyMap()) else Triple(202, "{}", emptyMap()) }
        val client = client(api, attributes = text("app_version" to "2.0.0", "platform" to "android"))
        val flags = Experiments(client, refreshIntervalMs = 0)
        flags.ready()

        val context = Json.parseToJsonElement(api.seen[0].body!!).jsonObject["context"]!!.jsonObject
        assertEquals(JsonPrimitive("2.0.0"), context["app_version"])
        assertEquals(JsonPrimitive(client.deviceId), context["device_id"])
        assertTrue(flags.getBoolean("new-checkout", false))
        assertEquals("x", flags.getString("new-checkout", "x"))
        assertEquals(5, flags.getInt("limit", 1))
        assertEquals(JsonObject(mapOf("dark" to JsonPrimitive(true))), flags.getJson("theme", JsonObject(emptyMap())))
        assertEquals("fallback", flags.getString("missing", "fallback"))
        assertEquals("v1", flags.rulesetVersion)
        flags.close()
    }

    @Test
    fun `an experiment value reports its exposure once, with only the fields the API takes`() = runBlocking {
        val api = Api { if (it.url.endsWith("/evaluate")) Triple(200, evaluated, emptyMap()) else Triple(202, """{"accepted":1}""", emptyMap()) }
        val client = client(api, attributes = text("platform" to "android", "app_version" to "3.1", "plan" to "pro", "country" to "gr"))
        val flags = Experiments(client, refreshIntervalMs = 0)
        flags.ready()
        flags.getString("button-label", "Buy")
        flags.getString("button-label", "Buy")
        flags.getBoolean("new-checkout", false)
        flags.track("purchase", 12.5, text("sku" to "a1"))
        client.flush()

        val events = api.events
        assertEquals(2, events.size)
        val exposure = events[0].toMutableMap()
        assertNotNull(exposure.remove("timestamp"))
        assertEquals(
            text("type" to "exposure", "feature" to "button-label", "value" to "Buy now", "rule_id" to rule, "experiment_id" to experiment, "variant" to "treatment", "device_id" to client.deviceId, "platform" to "android", "app_version" to "3.1", "country" to "GR"),
            exposure,
        )
        assertEquals("purchase", events[1]["name"]!!.jsonPrimitive.content)
        assertEquals(12.5, events[1]["amount"]!!.jsonPrimitive.content.toDouble())
        assertEquals(JsonObject(text("sku" to "a1")), events[1]["properties"])
        assertFalse("plan" in events[1])
        flags.close()
    }

    @Test
    fun `values kept from last time are read at once`() = runBlocking {
        val storage = MemoryStorage()
        val first = Experiments(client(Api { Triple(200, evaluated, emptyMap()) }, storage = storage), refreshIntervalMs = 0)
        first.ready()
        first.close()
        val again = Experiments(client(Api { Triple(503, null, emptyMap()) }, storage = storage), refreshIntervalMs = 0)
        assertTrue(again.getBoolean("new-checkout", false))
        again.close()
    }

    @Test
    fun `each class takes its own kind of key`() {
        val api = Api { Triple(200, null, emptyMap()) }
        assertFailsWith<IllegalArgumentException> { Experiments(client(api, key = serverKey)) }
        assertFailsWith<IllegalArgumentException> { LocalExperiments(client(api)) }
    }

    @Test
    fun `a server key downloads once, evaluates here, and counts each device once`() = runBlocking {
        val ruleset = """{"format":2,"app_id":"app","environment":{"id":"env","name":"Production","kind":"production"},"attributes":{"platform":"string","app_version":"version"},
            "features":{"new-checkout":{"type":"boolean","default":false,"enabled":true,"prerequisites":[],
            "rules":[{"id":"$rule","type":"force","conditions":{"attribute":"app_version","operator":"gte","value":"2.0"},"value":true}]}},
            "segments":{},"overrides":{},"holdout":null}"""
        val api = Api {
            when {
                it.url.endsWith("/config") && it.headers["If-None-Match"] == "\"r1\"" -> Triple(304, null, mapOf("ETag" to "\"r1\""))
                it.url.endsWith("/config") -> Triple(200, """{"version":"r1","ruleset":$ruleset}""", mapOf("ETag" to "\"r1\""))
                else -> Triple(202, "{}", emptyMap())
            }
        }
        val client = client(api, key = serverKey)
        val local = LocalExperiments(client, refreshIntervalMs = 0)
        local.ready()
        local.refresh()
        assertEquals(2, api.seen.count { it.url.endsWith("/config") })
        assertEquals("r1", local.rulesetVersion)

        assertTrue(local.getBoolean("new-checkout", false, text("device_id" to "d1", "app_version" to "2.1.0")))
        assertFalse(local.getBoolean("new-checkout", false, text("device_id" to "d1", "app_version" to "1.9")))
        assertFalse(local.getBoolean("new-checkout", false, text("device_id" to "d2")))
        assertEquals("unknown", local.evaluate("missing", text("device_id" to "d1")).reason)
        client.flush()
        assertEquals(listOf("identify:d1", "identify:d2"), api.events.map { "${it["type"]!!.jsonPrimitive.content}:${it["device_id"]!!.jsonPrimitive.content}" })
        local.close()
    }
}
