package app.viaveritas.core

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.time.Instant
import java.util.Collections
import java.util.concurrent.atomic.AtomicInteger
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class EventQueueTest {
    private val route = "experiments/v1/events"

    private class Recorder : ViaVeritasLogger {
        val warnings: MutableList<String> = Collections.synchronizedList(mutableListOf())
        val errors: MutableList<String> = Collections.synchronizedList(mutableListOf())
        override fun warn(message: String) { warnings += message }
        override fun error(message: String) { errors += message }
    }

    private fun event(name: String, device: String = "d1", extra: Map<String, kotlinx.serialization.json.JsonElement> = emptyMap()) =
        checkEvent(JsonObject(mapOf("type" to JsonPrimitive("track"), "name" to JsonPrimitive(name), "device_id" to JsonPrimitive(device)) + extra)).first!!

    private fun queue(
        storage: KeyValueStorage = MemoryStorage(),
        logger: ViaVeritasLogger = Silent,
        send: suspend (String, String) -> Unit,
    ) = EventQueue(send, storage, "vv:test:events", flushAt = 100_000, maxQueued = 1_000, logger = logger, scope = CoroutineScope(SupervisorJob() + Dispatchers.IO), onFull = {})

    private fun names(body: String) = Json.parseToJsonElement(body).jsonObject["events"]!!.jsonArray.map { it.jsonObject["name"]!!.jsonPrimitive.content }

    private fun failure(status: Int, retryAfterMs: Long? = null) = ViaVeritasException("HTTP $status", status, null, retryAfterMs)

    @Test
    fun `an event the API wouldn't take is never queued`() {
        val base = mapOf("type" to JsonPrimitive("track"), "name" to JsonPrimitive("x"))
        assertNull(checkEvent(JsonObject(base + ("device_id" to JsonPrimitive("")))).first)
        assertNull(checkEvent(JsonObject(base + ("device_id" to JsonPrimitive("  ﻿ ")))).first)
        assertNull(checkEvent(JsonObject(base + ("device_id" to JsonPrimitive("d".repeat(256))))).first)
        assertNull(checkEvent(JsonObject(base + ("device_id" to JsonPrimitive(42)))).first)
        assertNull(checkEvent(JsonObject(base)).first)
        assertNotNull(checkEvent(JsonObject(base + ("device_id" to JsonPrimitive("  ${"d".repeat(255)}  ")))).first)

        val user = checkEvent(JsonObject(base + mapOf("device_id" to JsonPrimitive("d1"), "user_id" to JsonPrimitive("u".repeat(256))))).first!!
        assertNull(user.event["user_id"])
        assertNull(checkEvent(JsonObject(base + mapOf("device_id" to JsonPrimitive("d1"), "user_id" to JsonPrimitive("")))).first!!.event["user_id"])
        assertEquals(JsonPrimitive("u1"), checkEvent(JsonObject(base + mapOf("device_id" to JsonPrimitive("d1"), "user_id" to JsonPrimitive("u1")))).first!!.event["user_id"])

        assertNull(checkEvent(JsonObject(base + mapOf("device_id" to JsonPrimitive("d1"), "amount" to JsonPrimitive(Double.NaN)))).first)
        assertNull(checkEvent(JsonObject(base + mapOf("device_id" to JsonPrimitive("d1"), "value" to JsonPrimitive("v".repeat(33_000))))).first)

        var deep: kotlinx.serialization.json.JsonElement = JsonPrimitive(1)
        repeat(50_000) { deep = JsonObject(mapOf("a" to deep)) }
        assertNull(checkEvent(JsonObject(base + mapOf("device_id" to JsonPrimitive("d1"), "value" to deep))).first)
    }

    @Test
    fun `a full route drops the new event and warns once`() = runBlocking {
        val sent = Collections.synchronizedList(mutableListOf<String>())
        val logger = Recorder()
        val queue = queue(logger = logger) { _, body -> sent += names(body) }
        repeat(1_005) { queue.push(route, event("e$it")) }
        assertEquals(1_000, queue.size)
        assertEquals(1, logger.warnings.count { "limit" in it })
        queue.flush()
        assertEquals((0 until 1_000).map { "e$it" }, sent)
        queue.push(route, event("after"))
        queue.flush()
        assertEquals("after", sent.last())
    }

    @Test
    fun `a route holds at most 1 MB and a batch is at most 1 MB`() = runBlocking {
        val bodies = Collections.synchronizedList(mutableListOf<String>())
        val queue = queue { _, body -> bodies += body }
        val padding = mapOf("value" to JsonPrimitive("p".repeat(3_000)))
        repeat(400) { queue.push(route, event("e$it", extra = padding)) }
        assertTrue(queue.size in 300 until 400)
        val kept = queue.size
        queue.flush()
        assertTrue(bodies.all { it.toByteArray().size <= 1_000_000 })
        assertEquals((0 until kept).map { "e$it" }, bodies.flatMap(::names))
    }

    @Test
    fun `a malformed batch is split until the one bad event is dropped alone`() = runBlocking {
        val accepted = Collections.synchronizedList(mutableListOf<String>())
        val calls = AtomicInteger()
        val queue = queue { _, body ->
            calls.incrementAndGet()
            if ("\"bad\"" in body) throw failure(400)
            accepted += names(body)
        }
        repeat(9) { queue.push(route, event("e$it")) }
        queue.push(route, event("bad"))
        repeat(9) { queue.push(route, event("f$it")) }
        queue.flush()
        assertEquals((0 until 9).map { "e$it" } + (0 until 9).map { "f$it" }, accepted)
        assertEquals(0, queue.size)
        assertTrue(calls.get() < 19)
    }

    @Test
    fun `a body that can't be written counts as malformed, and nothing escapes the flush`() = runBlocking {
        val logger = Recorder()
        val queue = queue(logger = logger) { _, _ -> throw StackOverflowError() }
        repeat(3) { queue.push(route, event("e$it")) }
        queue.flush()
        assertEquals(0, queue.size)
        assertEquals(3, logger.errors.size)
    }

    @Test
    fun `an event the server keeps failing is dropped only once others got through`() = runBlocking {
        val accepted = Collections.synchronizedList(mutableListOf<String>())
        val queue = queue { _, body ->
            if ("poison" in body) throw failure(500)
            accepted += names(body)
        }
        queue.push(route, event("a"))
        queue.push(route, event("poison"))
        queue.push(route, event("b"))
        queue.push(route, event("c"))
        repeat(12) { queue.flush(force = true) }
        assertEquals(listOf("a", "b", "c"), accepted)
        assertEquals(0, queue.size)
    }

    @Test
    fun `while the server is down nothing is dropped`() = runBlocking {
        val calls = AtomicInteger()
        val queue = queue { _, _ ->
            calls.incrementAndGet()
            throw failure(503)
        }
        queue.push(route, event("a"))
        queue.push(route, event("b"))
        queue.push(route, event("c"))
        repeat(20) { queue.flush(force = true) }
        assertEquals(20, calls.get())
        assertEquals(3, queue.size)
    }

    @Test
    fun `a lone event is kept through an outage that follows a success`() = runBlocking {
        var down = false
        val accepted = Collections.synchronizedList(mutableListOf<String>())
        val queue = queue { _, body ->
            if (down) throw failure(503)
            accepted += names(body)
        }
        queue.push(route, event("a"))
        queue.flush(force = true)
        down = true
        queue.push(route, event("b"))
        repeat(9) { queue.flush(force = true) }
        assertEquals(1, queue.size)
        down = false
        queue.flush(force = true)
        assertEquals(listOf("a", "b"), accepted)
    }

    @Test
    fun `another refusal drops the batch`() = runBlocking {
        val calls = AtomicInteger()
        val queue = queue { _, _ ->
            calls.incrementAndGet()
            throw failure(403)
        }
        repeat(3) { queue.push(route, event("e$it")) }
        queue.flush()
        assertEquals(1, calls.get())
        assertEquals(0, queue.size)
    }

    @Test
    fun `events pushed while a batch is in flight are never lost`() = runBlocking {
        val sent = Collections.synchronizedList(mutableListOf<String>())
        lateinit var queue: EventQueue
        var first = true
        queue = queue { _, body ->
            if (first) {
                first = false
                repeat(1_000) { queue.push(route, event("f$it")) }
            }
            sent += names(body)
        }
        repeat(600) { queue.push(route, event("e$it")) }
        queue.flush()
        assertEquals((0 until 600).map { "e$it" } + (0 until 400).map { "f$it" }, sent)
        assertEquals(0, queue.size)
    }

    @Test
    fun `a failure waits before the next flush, as long as Retry-After says up to an hour`() = runBlocking {
        val calls = AtomicInteger()
        val queue = queue { _, _ ->
            calls.incrementAndGet()
            throw failure(429, retryAfterMs("100000"))
        }
        queue.push(route, event("a"))
        queue.flush()
        queue.flush()
        assertEquals(1, calls.get())
        assertEquals(3_600_000L, retryAfterMs("100000"))
        assertEquals(120_000L, retryAfterMs("120"))
        assertEquals(1_500L, retryAfterMs("1.5"))
        for (bad in listOf("0", "-5", "NaN", "Infinity", "1e400", "soon", "", null)) assertNull(retryAfterMs(bad), bad)
    }

    @Test
    fun `the queue is kept in storage at most every 250 ms, and on each flush`() = runBlocking {
        val writes = AtomicInteger()
        val storage = object : KeyValueStorage {
            val inner = MemoryStorage()
            override fun get(key: String) = inner.get(key)
            override fun set(key: String, value: String) { writes.incrementAndGet(); inner.set(key, value) }
            override fun remove(key: String) = inner.remove(key)
        }
        val queue = queue(storage) { _, _ -> throw failure(503) }
        repeat(200) { queue.push(route, event("e$it")) }
        assertEquals(0, writes.get())
        delay(600)
        assertEquals(1, writes.get())
        assertEquals(200, (Json.parseToJsonElement(storage.get("vv:test:events")!!).jsonObject[route] as JsonArray).size)
        queue.flush()
        assertEquals(2, writes.get())
    }

    @Test
    fun `restoring keeps only what the API would take, the oldest first`() = runBlocking {
        val storage = MemoryStorage()
        val now = Instant.now().toString()
        val old = Instant.now().minusSeconds(8L * 24 * 60 * 60).toString()
        fun stored(name: String, device: String, at: String, user: String? = null) =
            """{"type":"track","name":"$name","device_id":"$device","timestamp":"$at"${user?.let { ""","user_id":"$it"""" } ?: ""}}"""
        storage.set(
            "vv:test:events",
            """{"$route":[${stored("ok", "d1", now)},${stored("empty", "", now)},${stored("old", "d1", old)},${stored("long-user", "d1", now, "u".repeat(300))},{"type":"track","name":"no-device"}]}""",
        )
        val sent = Collections.synchronizedList(mutableListOf<JsonObject>())
        val queue = queue(storage) { _, body -> sent += Json.parseToJsonElement(body).jsonObject["events"]!!.jsonArray.map { it.jsonObject } }
        queue.flush()
        assertEquals(listOf("ok", "long-user"), sent.map { it["name"]!!.jsonPrimitive.content })
        assertNull(sent[1]["user_id"])
    }
}
