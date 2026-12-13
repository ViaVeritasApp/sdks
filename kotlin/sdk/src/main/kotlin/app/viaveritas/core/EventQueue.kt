package app.viaveritas.core

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.time.Instant
import java.util.concurrent.atomic.AtomicBoolean

/** An event as it waits: the event, its JSON, and the JSON's size in UTF-8 bytes. */
internal class QueuedEvent(val event: JsonObject, val text: String, val bytes: Int)

/**
 * The event as the API takes it, or why it can't be sent: a `device_id` of 1 to 255 characters once trimmed, a `user_id`
 * of 1 to 255 characters (left out otherwise), JSON that can be written, 32 KB at most.
 */
internal fun checkEvent(event: JsonObject): Pair<QueuedEvent?, String?> {
    val deviceId = event["device_id"]
    if (deviceId !is JsonPrimitive || !deviceId.isString || !isDeviceId(deviceId.content)) return null to "an event's device_id must be text of 1 to 255 characters"
    val userId = event["user_id"]
    val checked = if (userId == null || (userId is JsonPrimitive && userId.isString && userId.content.length in 1..MAX_ID)) event else JsonObject(event - "user_id")
    val text = try {
        json.encodeToString(JsonObject.serializer(), checked)
    } catch (error: Throwable) {
        return null to "an event can't be written as JSON: ${error.message ?: error::class.simpleName}"
    }
    val bytes = text.toByteArray(Charsets.UTF_8).size
    if (bytes > MAX_EVENT_BYTES) return null to "an event is over 32 KB"
    return QueuedEvent(checked, text, bytes) to null
}

/** Whether [id] is a `device_id` the API takes: text of 1 to 255 characters once trimmed as JavaScript trims. */
internal fun isDeviceId(id: String): Boolean = id.trim(::isJsSpace).length in 1..MAX_ID

private const val MAX_ID = 255
private const val MAX_EVENT_BYTES = 32 * 1024

/**
 * Events waiting to be sent, per route: batched (500 events and 1 MB a request), sent on an interval, when enough wait,
 * and when the app leaves the screen; kept in storage (at most every 250 ms) so a closed app sends them next time. A
 * full route drops the new event, never one waiting. A batch the network or the server failed waits 1 s doubling to a
 * minute (or the API's `Retry-After`); one refused as malformed is split until the event refused alone is dropped; one
 * refused otherwise is dropped.
 */
internal class EventQueue(
    private val send: suspend (route: String, body: String) -> Unit,
    private val storage: KeyValueStorage,
    private val storageKey: String,
    private val flushAt: Int,
    private val maxQueued: Int,
    private val logger: ViaVeritasLogger,
    private val scope: CoroutineScope,
    private val onFull: () -> Unit,
) {
    private class Route {
        val events = ArrayDeque<QueuedEvent>()
        var bytes = 0L
        var limit = MAX_BATCH
        var serverFailures = 0
        var sentSinceSplit = false
        var full = false
    }

    private val routes = LinkedHashMap<String, Route>()
    private val sending = Mutex()
    private val persistPending = AtomicBoolean(false)
    private var failures = 0
    private var notBefore = 0L

    init {
        restore()
    }

    val size: Int get() = synchronized(routes) { routes.values.sumOf { it.events.size } }

    fun push(route: String, event: QueuedEvent) {
        var warnFull = false
        val total = synchronized(routes) {
            val queue = routes.getOrPut(route) { Route() }
            if (queue.events.size >= maxQueued || queue.bytes + event.bytes > MAX_QUEUED_BYTES) {
                warnFull = !queue.full
                queue.full = true
                -1
            } else {
                queue.full = false
                queue.events.addLast(event)
                queue.bytes += event.bytes
                routes.values.sumOf { it.events.size }
            }
        }
        if (total < 0) {
            if (warnFull) logger.warn("the events waiting for $route are at their limit: new ones are dropped until some are sent")
            return
        }
        persistSoon()
        if (total >= flushAt) onFull()
    }

    /** Sends what waits, a batch at a time, until done or a failure stops it. `force` ignores the backoff (the app leaving). */
    suspend fun flush(force: Boolean = false) {
        if (!force && System.currentTimeMillis() < synchronized(routes) { notBefore }) return
        if (!sending.tryLock()) return
        try {
            for (route in synchronized(routes) { routes.keys.toList() }) {
                while (true) {
                    val batch = synchronized(routes) { routes[route]?.let(::nextBatch) }.orEmpty()
                    if (batch.isEmpty()) break
                    val failure = try {
                        send(route, body(batch))
                        null
                    } catch (error: CancellationException) {
                        throw error
                    } catch (error: ViaVeritasException) {
                        error
                    } catch (error: Throwable) {
                        ViaVeritasException("the events couldn't be written: ${error.message ?: error::class.simpleName}", LOCAL_FAILURE, null, null)
                    }
                    if (!settle(route, batch.size, failure)) return
                }
            }
        } finally {
            sending.unlock()
            persist()
        }
    }

    /** Applies a batch's answer; false when sending stops until the backoff ends. */
    private fun settle(route: String, sent: Int, failure: ViaVeritasException?): Boolean {
        var log: (() -> Unit)? = null
        val goOn = synchronized(routes) {
            val queue = routes[route] ?: return@synchronized true
            if (failure == null) {
                remove(queue, sent)
                failures = 0
                notBefore = 0
                queue.serverFailures = 0
                queue.sentSinceSplit = true
                if (queue.events.isEmpty()) queue.limit = MAX_BATCH
                return@synchronized true
            }
            val status = failure.status
            when {
                status == 400 || status == 413 || status == LOCAL_FAILURE -> {
                    if (sent > 1) {
                        queue.limit = (sent + 1) / 2
                    } else {
                        remove(queue, 1)
                        queue.limit = MAX_BATCH
                        log = { logger.error("an event was refused and dropped (${failure.code ?: status}): ${failure.message}") }
                    }
                    true
                }
                failure.retryable -> {
                    failures += 1
                    notBefore = System.currentTimeMillis() + (failure.retryAfterMs ?: minOf(60_000L, 1_000L shl (failures - 1).coerceAtMost(6)))
                    log = { logger.warn("events not sent, trying again later: ${failure.message}") }
                    if (status >= 500 && ++queue.serverFailures >= SERVER_FAILURES_TO_SPLIT) {
                        queue.serverFailures = 0
                        if (sent > 1) {
                            if (queue.limit == MAX_BATCH) queue.sentSinceSplit = false
                            queue.limit = (sent + 1) / 2
                        } else if (queue.limit < MAX_BATCH && queue.sentSinceSplit) {
                            remove(queue, 1)
                            queue.limit = MAX_BATCH
                            log = { logger.error("an event the server failed $SERVER_FAILURES_TO_SPLIT times running was dropped: ${failure.message}") }
                        } else {
                            queue.limit = MAX_BATCH
                        }
                    }
                    false
                }
                else -> {
                    remove(queue, sent)
                    queue.limit = MAX_BATCH
                    log = { logger.error("events refused and dropped (${failure.code ?: status}): ${failure.message}") }
                    true
                }
            }
        }
        log?.invoke()
        return goOn
    }

    private fun nextBatch(queue: Route): List<QueuedEvent> {
        val batch = mutableListOf<QueuedEvent>()
        var bytes = BODY_OVERHEAD
        for (event in queue.events) {
            if (batch.size >= minOf(MAX_BATCH, queue.limit)) break
            val more = event.bytes + if (batch.isEmpty()) 0 else 1
            if (batch.isNotEmpty() && bytes + more > MAX_BODY_BYTES) break
            batch += event
            bytes += more
        }
        return batch
    }

    private fun remove(queue: Route, count: Int) {
        repeat(minOf(count, queue.events.size)) { queue.bytes -= queue.events.removeFirst().bytes }
    }

    private fun restore() {
        val saved = runCatching { storage.get(storageKey)?.let { json.parseToJsonElement(it) as? JsonObject } }.getOrNull() ?: return
        val oldest = Instant.now().minusSeconds(OLDEST_SECONDS)
        for ((route, events) in saved) {
            val queue = Route()
            for (event in (events as? JsonArray).orEmpty().filterIsInstance<JsonObject>()) {
                val at = event["timestamp"].textOrNull?.let { runCatching { Instant.parse(it) }.getOrNull() }
                if (at != null && at.isBefore(oldest)) continue
                val checked = checkEvent(event).first ?: continue
                if (queue.events.size >= maxQueued || queue.bytes + checked.bytes > MAX_QUEUED_BYTES) break
                queue.events.addLast(checked)
                queue.bytes += checked.bytes
            }
            if (queue.events.isNotEmpty()) routes[route] = queue
        }
    }

    private fun persistSoon() {
        if (!persistPending.compareAndSet(false, true)) return
        scope.launch {
            delay(PERSIST_EVERY_MS)
            persistPending.set(false)
            persist()
        }
    }

    fun persist() {
        val waiting = synchronized(routes) { routes.filterValues { it.events.isNotEmpty() }.mapValues { it.value.events.map(QueuedEvent::text) } }
        runCatching {
            if (waiting.isEmpty()) storage.remove(storageKey)
            else storage.set(storageKey, waiting.entries.joinToString(",", "{", "}") { (route, texts) -> "${JsonPrimitive(route)}:${texts.joinToString(",", "[", "]")}" })
        }.onFailure { logger.warn("could not keep the events not sent yet: ${it.message}") }
    }

    private fun body(batch: List<QueuedEvent>): String = batch.joinToString(",", "{\"events\":[", "]}") { it.text }

    private companion object {
        const val MAX_BATCH = 500
        const val MAX_BODY_BYTES = 1_000_000
        const val MAX_QUEUED_BYTES = 1_000_000L
        const val BODY_OVERHEAD = 13 // {"events":[ and ]}
        const val SERVER_FAILURES_TO_SPLIT = 3
        const val PERSIST_EVERY_MS = 250L
        const val OLDEST_SECONDS = 7L * 24 * 60 * 60
        const val LOCAL_FAILURE = -1
    }
}
