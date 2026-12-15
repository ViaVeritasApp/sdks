package app.viaveritas.core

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
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** Stands the API up for a test: answers from a handler and remembers every request. */
class FakeApi(private val handler: (HttpRequest) -> Triple<Int, String?, Map<String, String>>) : Transport {
    val seen: MutableList<HttpRequest> = Collections.synchronizedList(mutableListOf())

    override suspend fun send(request: HttpRequest): HttpResponse {
        seen += request
        val (status, body, headers) = handler(request)
        return HttpResponse(status, body ?: "", headers.mapKeys { it.key.lowercase() })
    }

    fun bodyOf(index: Int): JsonObject = Json.parseToJsonElement(seen[index].body!!).jsonObject
    val events: List<JsonObject> get() = seen.filter { it.url.endsWith("/events") }.flatMap { Json.parseToJsonElement(it.body!!).jsonObject["events"]!!.jsonArray.map { e -> e.jsonObject } }
}

object Silent : ViaVeritasLogger {
    override fun error(message: String) {}
}

class CoreTest {
    private val key = "vvpk_live_abcdefghijklmnopqrstuvwxyz012345"

    private fun options(api: FakeApi, storage: KeyValueStorage = MemoryStorage(), userId: String? = null, attributes: Map<String, JsonElement> = emptyMap(), baseUrl: String? = null, headers: Map<String, String> = emptyMap()) =
        ViaVeritasOptions(baseUrl = baseUrl, userId = userId, attributes = attributes, storage = storage, transport = api, headers = headers, flushIntervalMs = 0, logger = Silent)

    @Test
    fun `a key says its kind and environment`() {
        assertEquals(AppKey(AppKey.Kind.CLIENT, AppKey.Environment.PRODUCTION), AppKey.parse("vvpk_live_abc"))
        assertEquals(AppKey(AppKey.Kind.SERVER, AppKey.Environment.DEVELOPMENT), AppKey.parse("vvsk_test_abc"))
        assertNull(AppKey.parse("vvsk_dev_abc"))
        assertNull(AppKey.parse("vvsk_stg_abc"))
        assertNull(AppKey.parse("sk_live_abc"))
        assertNull(AppKey.parse("vvpk_prod_abc"))
        assertFailsWith<IllegalArgumentException> { ViaVeritas("nope", options(FakeApi { Triple(200, null, emptyMap()) })) }
    }

    @Test
    fun `the device id is made once and kept`() {
        val storage = MemoryStorage()
        val api = FakeApi { Triple(202, "{}", emptyMap()) }
        val first = ViaVeritas(key, options(api, storage))
        assertEquals(36, first.deviceId.length)
        assertEquals(first.deviceId, ViaVeritas(key, options(api, storage)).deviceId)
    }

    @Test
    fun `requests carry the key and the SDK`() = runBlocking {
        val api = FakeApi { Triple(200, """{"ok":true}""", mapOf("ETag" to "\"v1\"")) }
        val client = ViaVeritas(key, options(api, baseUrl = "https://api.example.test/", headers = mapOf("x-app-package" to "com.shop")))
        val result = client.request("GET", "/experiments/v1/config", etag = "v0")
        val seen = api.seen[0]
        assertEquals("https://api.example.test/experiments/v1/config", seen.url)
        assertEquals("Bearer $key", seen.headers["Authorization"])
        assertEquals("\"v0\"", seen.headers["If-None-Match"])
        assertEquals("com.shop", seen.headers["x-app-package"])
        assertTrue(seen.headers["x-viaveritas-sdk"]!!.startsWith("kotlin/"))
        assertEquals(JsonObject(mapOf("ok" to JsonPrimitive(true))), result.body)
        assertEquals("\"v1\"", result.etag)
    }

    @Test
    fun `a refusal throws with its code`() = runBlocking {
        val client = ViaVeritas(key, options(FakeApi { Triple(401, """{"message":"unknown app key","message_code":"app.key-invalid"}""", emptyMap()) }))
        val error = assertFailsWith<ViaVeritasException> { client.request("POST", "experiments/v1/evaluate", JsonObject(emptyMap())) }
        assertEquals(401, error.status)
        assertEquals("app.key-invalid", error.code)
        assertFalse(error.retryable)
    }

    @Test
    fun `events are batched, kept through a failure, and sent later`() = runBlocking {
        val storage = MemoryStorage()
        var up = false
        val api = FakeApi { if (up) Triple(202, """{"accepted":1}""", emptyMap()) else Triple(503, """{"message":"down"}""", emptyMap()) }
        val client = ViaVeritas(key, options(api, storage, userId = "u1"))
        client.enqueue("experiments/v1/events", mapOf("type" to JsonPrimitive("track"), "name" to JsonPrimitive("purchase")))
        client.enqueue("experiments/v1/events", mapOf("type" to JsonPrimitive("track"), "name" to JsonPrimitive("signup")))
        client.flush()
        assertEquals(1, api.seen.size)
        val events = api.events
        assertEquals(2, events.size)
        assertEquals(client.deviceId, events[0]["device_id"]!!.jsonPrimitive.content)
        assertEquals("u1", events[0]["user_id"]!!.jsonPrimitive.content)
        assertNotNull(events[0]["timestamp"])
        client.shutdown()

        up = true
        val next = ViaVeritas(key, options(api, storage))
        next.flush()
        assertEquals(2, api.seen.size)
        val sent = api.bodyOf(1)["events"] as JsonArray
        assertEquals(2, sent.size)
        assertEquals("signup", sent[1].jsonObject["name"]!!.jsonPrimitive.content)
    }

    @Test
    fun `a batch the API refuses is dropped`() = runBlocking {
        val api = FakeApi { Triple(400, """{"message":"bad"}""", emptyMap()) }
        val client = ViaVeritas(key, options(api))
        client.enqueue("r", mapOf("type" to JsonPrimitive("track"), "name" to JsonPrimitive("x")))
        client.flush()
        client.flush()
        assertEquals(1, api.seen.size)
    }

    @Test
    fun `attributes change by patch`() {
        val client = ViaVeritas(key, options(FakeApi { Triple(200, null, emptyMap()) }, attributes = mapOf("app_version" to JsonPrimitive("1.2.0"), "plan" to JsonPrimitive("pro"))))
        var told = 0
        client.onContextChange { told++ }
        client.setAttributes(mapOf("plan" to JsonNull, "country" to JsonPrimitive("GR")))
        assertEquals(mapOf("app_version" to JsonPrimitive("1.2.0"), "country" to JsonPrimitive("GR"), "device_id" to JsonPrimitive(client.deviceId)), client.context())
        client.setUserId("u2")
        assertEquals(JsonPrimitive("u2"), client.context()["user_id"])
        assertEquals(2, told)
    }

    @Test
    fun `numbers read as JavaScript reads them`() {
        assertEquals("5", jsString(5.0))
        assertEquals("1.5", jsString(1.5))
        assertEquals("-0.25", jsString(-0.25))
        assertEquals("1e+21", jsString(1e21))
        assertEquals("1e-7", jsString(1e-7))
        assertEquals(17.0, jsNumber(" 17 "))
        assertEquals(16.0, jsNumber("0x10"))
        assertEquals(0.0, jsNumber(""))
        assertTrue(jsNumber("abc").isNaN())
        assertTrue(jsNumber("1.5f").isNaN())
        assertEquals("""{"a":[true,null,"x"],"b":1}""", canonicalJson(Json.parseToJsonElement("""{"b":1.0,"a":[true,null,"x"]}""")))
    }

    @Test
    fun `jsNumber reads long text in linear time and nothing past 1024 characters`() {
        assertEquals(5.0, jsNumber("5."))
        assertEquals(0.5, jsNumber("+.5"))
        assertEquals(1500.0, jsNumber("1.5e3"))
        assertTrue(jsNumber(".").isNaN())
        assertTrue(jsNumber("1.2.3").isNaN())
        assertEquals(1e300, jsNumber("1" + "0".repeat(300)))
        assertTrue(jsNumber("1".repeat(1024) + "x").isNaN())
        assertTrue(jsNumber("1".repeat(1025)).isNaN())
        val started = System.nanoTime()
        repeat(200) { jsNumber("1".repeat(1023) + "x") }
        assertTrue(System.nanoTime() - started < 2_000_000_000L)
    }

    @Test
    fun `an event the API wouldn't take is dropped before it is queued`() = runBlocking {
        val api = FakeApi { Triple(202, "{}", emptyMap()) }
        val client = ViaVeritas(key, options(api, userId = "u".repeat(256)))
        val route = "experiments/v1/events"
        client.enqueue(route, mapOf("type" to JsonPrimitive("track"), "name" to JsonPrimitive("bad-device"), "device_id" to JsonPrimitive("")))
        client.enqueue(route, mapOf("type" to JsonPrimitive("track"), "name" to JsonPrimitive("nan"), "amount" to JsonPrimitive(Double.POSITIVE_INFINITY)))
        client.enqueue(route, mapOf("type" to JsonPrimitive("track"), "name" to JsonPrimitive("huge"), "value" to JsonPrimitive("x".repeat(40_000))))
        client.enqueue(route, mapOf("type" to JsonPrimitive("track"), "name" to JsonPrimitive("ok")))
        client.flush()
        assertEquals(listOf("ok"), api.events.map { it["name"]!!.jsonPrimitive.content })
        assertNull(api.events[0]["user_id"])
    }
}
