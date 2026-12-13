package app.viaveritas.experiments

import app.viaveritas.core.HttpRequest
import app.viaveritas.core.HttpResponse
import app.viaveritas.core.KeyValueStorage
import app.viaveritas.core.MemoryStorage
import app.viaveritas.core.Transport
import app.viaveritas.core.ViaVeritas
import app.viaveritas.core.ViaVeritasLogger
import app.viaveritas.core.ViaVeritasOptions
import app.viaveritas.experiments.engine.Ruleset
import app.viaveritas.experiments.engine.evaluateAll
import app.viaveritas.experiments.engine.evaluateFeature
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.util.Collections
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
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

    private val serverRuleset = """{"format":2,"app_id":"app","environment":{"id":"env","name":"Production","kind":"production"},"attributes":{},
        "features":{"on":{"type":"boolean","default":true,"enabled":true,"prerequisites":[],"rules":[]}},
        "segments":{},"overrides":{},"holdout":null}"""

    private suspend fun local(api: Api, logger: ViaVeritasLogger = Quiet): Pair<ViaVeritas, LocalExperiments> {
        val client = ViaVeritas(serverKey, ViaVeritasOptions(transport = api, flushIntervalMs = 0, flushAt = 100_000, logger = logger))
        val local = LocalExperiments(client, refreshIntervalMs = 0)
        local.ready()
        return client to local
    }

    private fun serverApi() = Api { if (it.url.endsWith("/config")) Triple(200, """{"version":"r1","ruleset":$serverRuleset}""", emptyMap()) else Triple(202, "{}", emptyMap()) }

    @Test
    fun `the device's description carries only what the API takes`() {
        val device = eventDevice(text("platform" to "p".repeat(33), "app_version" to "1.0", "os_version" to "", "language" to "el", "country" to "12"))
        assertEquals(text("app_version" to "1.0", "language" to "el"), device)
        assertEquals(text("country" to "GR"), eventDevice(text("country" to "gr")))
        assertEquals(emptyMap(), eventDevice(text("country" to "Ελ")))
    }

    @Test
    fun `a tracked event keeps the first 50 properties the API takes`() {
        val properties = buildMap<String, JsonElement> {
            put("nan", JsonPrimitive(Double.NaN))
            put("inf", JsonPrimitive(Double.NEGATIVE_INFINITY))
            put("list", JsonArray(listOf(JsonPrimitive(1))))
            put("map", JsonObject(mapOf("a" to JsonPrimitive(1))))
            put("long", JsonPrimitive("x".repeat(1025)))
            put("", JsonPrimitive(1))
            put("n".repeat(65), JsonPrimitive(1))
            put("null", JsonNull)
            put("yes", JsonPrimitive(true))
            repeat(60) { put("p$it", JsonPrimitive(it)) }
        }
        val kept = trackEvent("purchase", Double.POSITIVE_INFINITY, properties)["properties"] as JsonObject
        assertEquals(listOf("null", "yes") + (0 until 48).map { "p$it" }, kept.keys.toList())
        assertFalse("amount" in trackEvent("purchase", Double.NaN, emptyMap()))
        assertFailsWith<IllegalArgumentException> { trackEvent("n".repeat(129), null, emptyMap()) }
    }

    @Test
    fun `a server counts and reports nothing for a device without a usable id`() = runBlocking {
        val api = serverApi()
        val (client, local) = local(api)
        val long = "d".repeat(256)
        for (context in listOf(text("device_id" to ""), text("device_id" to "   "), text("device_id" to long), mapOf("device_id" to JsonPrimitive(7)), emptyMap())) {
            assertTrue(local.getBoolean("on", false, context))
            local.track(context, "purchase")
        }
        client.flush()
        assertEquals(0, api.events.size)

        local.getBoolean("on", false, text("device_id" to "  d1 ", "user_id" to "u".repeat(256)))
        local.getBoolean("on", false, text("device_id" to "d1"))
        local.track(text("device_id" to "d1", "user_id" to "u1"), "purchase")
        client.flush()
        assertEquals(listOf("identify:d1:null", "track:d1:u1"), api.events.map { "${it["type"]!!.jsonPrimitive.content}:${it["device_id"]!!.jsonPrimitive.content}:${it["user_id"]?.jsonPrimitive?.content}" })
        local.close()
    }

    @Test
    fun `a user change during a read is read again, and the joining refresh gets the new user's values`() = runBlocking {
        val release = CountDownLatch(1)
        val api = Api { request ->
            if (!request.url.endsWith("/evaluate")) return@Api Triple(202, "{}", emptyMap())
            val user = Json.parseToJsonElement(request.body!!).jsonObject["context"]!!.jsonObject["user_id"]?.jsonPrimitive?.content
            if (user == "u1") release.await(5, TimeUnit.SECONDS)
            Triple(200, """{"version":"v1","features":{"label":{"value":"for-$user","reason":"default"}}}""", emptyMap())
        }
        val client = ViaVeritas(clientKey, ViaVeritasOptions(userId = "u1", transport = api, flushIntervalMs = 0, logger = Quiet))
        val flags = Experiments(client, refreshIntervalMs = 0)
        val seen = Collections.synchronizedList(mutableListOf<String>())
        flags.onChange { seen += flags.getString("label", "none") }
        while (api.seen.isEmpty()) delay(10)

        flags.identify("u2")
        val joining = client.scope.async { flags.refresh() }
        delay(50)
        release.countDown()
        joining.await()
        assertEquals("for-u2", flags.getString("label", "none"))
        assertFalse("for-u1" in seen)
        flags.close()
    }

    @Test
    fun `values belong to a user, dropped when the user changes and restored only for the same one`() = runBlocking {
        var up = true
        val api = Api {
            when {
                !it.url.endsWith("/evaluate") -> Triple(202, "{}", emptyMap())
                up -> Triple(200, evaluated, emptyMap())
                else -> Triple(503, null, emptyMap())
            }
        }
        val storage = MemoryStorage()
        val client = ViaVeritas(clientKey, ViaVeritasOptions(userId = "u1", storage = storage, transport = api, flushIntervalMs = 0, logger = Quiet))
        val flags = Experiments(client, refreshIntervalMs = 0)
        flags.ready()
        assertTrue(flags.getBoolean("new-checkout", false))

        up = false
        val dropped = Collections.synchronizedList(mutableListOf<List<String>>())
        flags.onChange { dropped += it }
        client.setAttributes(text("plan" to "pro"))
        flags.refresh()
        assertTrue(flags.getBoolean("new-checkout", false))
        client.setUserId("u2")
        assertFalse(flags.getBoolean("new-checkout", false))
        assertEquals(listOf("button-label", "limit", "new-checkout", "theme"), dropped.first())
        flags.refresh()
        assertFalse(flags.getBoolean("new-checkout", false))
        flags.close()

        val sameUser = Experiments(ViaVeritas(clientKey, ViaVeritasOptions(userId = "u1", storage = storage, transport = api, flushIntervalMs = 0, logger = Quiet)), refreshIntervalMs = 0)
        assertTrue(sameUser.getBoolean("new-checkout", false))
        sameUser.close()
        val otherUser = Experiments(ViaVeritas(clientKey, ViaVeritasOptions(userId = "u2", storage = storage, transport = api, flushIntervalMs = 0, logger = Quiet)), refreshIntervalMs = 0)
        assertFalse(otherUser.getBoolean("new-checkout", false))
        otherUser.close()
        val signedOut = Experiments(ViaVeritas(clientKey, ViaVeritasOptions(storage = storage, transport = api, flushIntervalMs = 0, logger = Quiet)), refreshIntervalMs = 0)
        assertFalse(signedOut.getBoolean("new-checkout", false))
        signedOut.close()
    }

    @Test
    fun `prerequisites are worked out once per evaluation, and a cycle is never met`() {
        val layers = 40
        val features = (0 until layers).flatMap { layer ->
            listOf("a", "b").map { side ->
                val prerequisites = if (layer == layers - 1) "[]" else """[{"key":"a${layer + 1}","value":true},{"key":"b${layer + 1}","value":true}]"""
                """"$side$layer":{"type":"boolean","default":false,"enabled":true,"prerequisites":$prerequisites,"rules":[{"id":"$rule","type":"force","conditions":null,"value":true}]}"""
            }
        } + listOf(
            """"loop-a":{"type":"boolean","default":false,"enabled":true,"prerequisites":[{"key":"loop-b","value":true}],"rules":[{"id":"$rule","type":"force","conditions":null,"value":true}]}""",
            """"loop-b":{"type":"boolean","default":false,"enabled":true,"prerequisites":[{"key":"loop-a","value":true}],"rules":[{"id":"$rule","type":"force","conditions":null,"value":true}]}""",
        )
        val ruleset = Ruleset.parse(Json.parseToJsonElement("""{"format":2,"attributes":{},"features":{${features.joinToString(",")}},"segments":{},"overrides":{},"holdout":null}"""))!!
        val started = System.nanoTime()
        assertEquals(JsonPrimitive(true), evaluateFeature(ruleset, "a0", text("device_id" to "d1")).value)
        assertEquals(layers * 2 + 2, evaluateAll(ruleset, text("device_id" to "d1")).size)
        assertTrue(System.nanoTime() - started < 2_000_000_000L)
        assertEquals("prerequisite", evaluateFeature(ruleset, "loop-a", text("device_id" to "d1")).reason)
    }

    @Test
    fun `numbers out of range in a ruleset never crash it`() {
        val ruleset = Ruleset.parse(Json.parseToJsonElement("""{"format":2,"attributes":{"n":"number"},"features":{"f":{"type":"string","default":"d","enabled":true,"prerequisites":[],
            "rules":[{"id":"$rule","type":"rollout","conditions":{"attribute":"n","operator":"gt","value":1e400},"coverage":1e300,"salt":"s","value":"r"},
                     {"id":"$rule","type":"experiment","conditions":null,"experiment":{"id":"$experiment","salt":"s","traffic":-1e30,"variants":[{"key":"v","value":"x","weight":9e99}],"layer":{"salt":"l","from":-5e20,"to":"x"}}}]}},
            "segments":{},"overrides":{},"holdout":{"salt":"h","coverage":1e40}}"""))
        assertNotNull(ruleset)
        assertNotNull(evaluateFeature(ruleset, "f", text("device_id" to "d1", "n" to "5")))
    }
}
