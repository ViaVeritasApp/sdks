package app.viaveritas.core

import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import java.time.Instant

/**
 * Events waiting to be sent, per route: batched (500 a request), sent on an interval, when enough wait, and when the
 * app leaves the screen; kept in storage so a closed app sends them next time. A batch the network or the server failed
 * waits 1 s doubling to a minute (or the API's `Retry-After`); one the API refuses is dropped.
 */
internal class EventQueue(
    private val send: suspend (route: String, events: List<JsonObject>) -> Unit,
    private val storage: KeyValueStorage,
    private val storageKey: String,
    private val flushAt: Int,
    private val maxQueued: Int,
    private val logger: ViaVeritasLogger,
    private val onFull: () -> Unit,
) {
    private val queues = LinkedHashMap<String, MutableList<JsonObject>>()
    private val sending = Mutex()
    private var failures = 0
    private var notBefore = 0L

    init {
        restore()
    }

    val size: Int get() = synchronized(queues) { queues.values.sumOf { it.size } }

    fun push(route: String, event: JsonObject) {
        val total = synchronized(queues) {
            val queue = queues.getOrPut(route) { mutableListOf() }
            queue.add(event)
            if (queue.size > maxQueued) queue.subList(0, queue.size - maxQueued).clear()
            queues.values.sumOf { it.size }
        }
        persist()
        if (total >= flushAt) onFull()
    }

    /** Sends what waits, a batch at a time, until done or a failure stops it. `force` ignores the backoff (the app leaving). */
    suspend fun flush(force: Boolean = false) {
        if (!force && System.currentTimeMillis() < synchronized(queues) { notBefore }) return
        if (!sending.tryLock()) return
        try {
            for (route in synchronized(queues) { queues.keys.toList() }) {
                while (true) {
                    val batch = synchronized(queues) { queues[route]?.take(MAX_BATCH)?.toList() }.orEmpty()
                    if (batch.isEmpty()) break
                    try {
                        send(route, batch)
                        synchronized(queues) { failures = 0; notBefore = 0 }
                    } catch (error: ViaVeritasException) {
                        if (error.retryable) {
                            synchronized(queues) {
                                failures += 1
                                notBefore = System.currentTimeMillis() + (error.retryAfterMs ?: minOf(60_000L, 1_000L shl (failures - 1).coerceAtMost(6)))
                            }
                            logger.warn("events not sent, trying again later: ${error.message}")
                            return
                        }
                        logger.error("events refused and dropped (${error.code ?: error.status}): ${error.message}")
                    }
                    synchronized(queues) { queues[route]?.let { queue -> queue.subList(0, minOf(batch.size, queue.size)).clear() } }
                }
            }
        } finally {
            sending.unlock()
            persist()
        }
    }

    private fun restore() {
        val saved = runCatching { storage.get(storageKey)?.let { json.parseToJsonElement(it) as? JsonObject } }.getOrNull() ?: return
        val oldest = Instant.now().minusSeconds(OLDEST_SECONDS)
        for ((route, events) in saved) {
            val kept = (events as? JsonArray).orEmpty().filterIsInstance<JsonObject>().filter { event ->
                val at = event["timestamp"].textOrNull?.let { runCatching { Instant.parse(it) }.getOrNull() }
                at == null || !at.isBefore(oldest)
            }
            if (kept.isNotEmpty()) queues[route] = kept.toMutableList()
        }
    }

    fun persist() {
        val waiting = synchronized(queues) { queues.filterValues { it.isNotEmpty() }.mapValues { JsonArray(it.value.toList()) } }
        runCatching {
            if (waiting.isEmpty()) storage.remove(storageKey) else storage.set(storageKey, JsonObject(waiting).toString())
        }.onFailure { logger.warn("could not keep the events not sent yet: ${it.message}") }
    }

    private companion object {
        const val MAX_BATCH = 500
        const val OLDEST_SECONDS = 7L * 24 * 60 * 60
    }
}
