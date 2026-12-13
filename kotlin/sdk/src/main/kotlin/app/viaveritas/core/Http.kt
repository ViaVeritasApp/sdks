package app.viaveritas.core

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.net.HttpURLConnection
import java.net.URL

/**
 * A refusal from the API, or the network failing: its status (0 for the network), its `message_code`, and the wait it
 * asked for when throttled.
 *
 * Only [ViaVeritas.request] throws it. Features catch it, log it and keep the values they hold.
 *
 * @param message The API's `message`, or what went wrong (`network: …`, `HTTP 502`).
 * @property status The HTTP status, or 0 when no answer came (the network, a timeout).
 * @property code The API's `message_code` (`app.key-invalid`, `app.key-restricted`, `auth.insufficient-perk`…), or null.
 * @property retryAfterMs How long the API asked to wait (ms), from `Retry-After` (at most an hour); null when it didn't.
 */
public class ViaVeritasException(
    message: String,
    public val status: Int,
    public val code: String?,
    public val retryAfterMs: Long?,
) : Exception(message) {
    /** Whether it is worth sending again later: the network, a throttle (429), a timeout (408) or the server's own failure (5xx). A refusal isn't. */
    public val retryable: Boolean get() = status == 0 || status == 408 || status == 429 || status >= 500
}

/**
 * One request as a [Transport] sends it.
 *
 * @property method `GET` or `POST`.
 * @property url The whole URL.
 * @property headers Every header to send: the key, the SDK's version, and any the app gave.
 * @property body The JSON body, or null.
 * @property timeoutMs How long the whole exchange may take, the response's body included (ms).
 */
public class HttpRequest(
    public val method: String,
    public val url: String,
    public val headers: Map<String, String>,
    public val body: String?,
    public val timeoutMs: Int,
)

/**
 * What a [Transport] answers, whatever the status.
 *
 * @property status The HTTP status.
 * @property body The body as text; empty when there is none.
 * @property headers The headers, with lowercase names.
 */
public class HttpResponse(public val status: Int, public val body: String, public val headers: Map<String, String>)

/**
 * What [ViaVeritas.request] returns for a 2xx or a `304`.
 *
 * @property status The HTTP status.
 * @property body The body parsed as JSON; null for a `304`, an empty body, or one that isn't JSON.
 * @property etag The `ETag` header, or null.
 */
public class HttpResult(public val status: Int, public val body: JsonElement?, public val etag: String?)

/** Sends one request: what the client calls with, and what tests replace. */
public fun interface Transport {
    /**
     * Sends [request] and answers what came back, whatever its status.
     *
     * @param request The request.
     * @return The response.
     * @throws Exception when no answer came (the network, a timeout): the client turns it into a [ViaVeritasException]
     * with status 0.
     */
    public suspend fun send(request: HttpRequest): HttpResponse
}

/**
 * `HttpURLConnection`, on [Dispatchers.IO]: on the JVM and on Android, with no dependency. The client's default.
 *
 * The request's timeout covers the whole exchange, the body included: past it the connection is closed and the request
 * fails. A body over 10 MB fails it too.
 */
public object UrlConnectionTransport : Transport {
    private val exchanges = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    override suspend fun send(request: HttpRequest): HttpResponse {
        val connection = URL(request.url).openConnection() as HttpURLConnection
        val deadline = System.currentTimeMillis() + request.timeoutMs
        val exchange = exchanges.async { exchange(connection, request, deadline) }
        try {
            return withTimeoutOrNull(request.timeoutMs.toLong()) { exchange.await() } ?: throw IOException("timed out")
        } finally {
            if (!exchange.isCompleted) exchanges.launch { connection.disconnect() }
        }
    }

    private fun exchange(connection: HttpURLConnection, request: HttpRequest, deadline: Long): HttpResponse {
        try {
            connection.requestMethod = request.method
            connection.connectTimeout = request.timeoutMs
            connection.readTimeout = request.timeoutMs
            request.headers.forEach { (name, value) -> connection.setRequestProperty(name, value) }
            if (request.body != null) {
                connection.doOutput = true
                connection.outputStream.use { it.write(request.body.toByteArray(Charsets.UTF_8)) }
            }
            val status = connection.responseCode
            val stream = if (status >= 400) connection.errorStream else connection.inputStream
            val body = stream?.use { readAtMost(it, MAX_RESPONSE_BYTES, deadline).toString(Charsets.UTF_8) } ?: ""
            val headers = connection.headerFields.filterKeys { it != null }.mapKeys { it.key.lowercase() }.mapValues { it.value.firstOrNull() ?: "" }
            return HttpResponse(status, body, headers)
        } finally {
            connection.disconnect()
        }
    }
}

internal const val MAX_RESPONSE_BYTES = 10 * 1024 * 1024

private const val MAX_RETRY_AFTER_SECONDS = 3600.0

private fun readAtMost(stream: InputStream, max: Int, deadline: Long): ByteArray {
    val out = ByteArrayOutputStream()
    val chunk = ByteArray(16 * 1024)
    while (true) {
        val read = stream.read(chunk)
        if (read < 0) return out.toByteArray()
        if (System.currentTimeMillis() > deadline) throw IOException("timed out")
        if (out.size() + read > max) throw IOException("the response is over ${max / (1024 * 1024)} MB")
        out.write(chunk, 0, read)
    }
}

/** `Retry-After` in ms: a finite number of seconds above 0, at most an hour; null for anything else. */
internal fun retryAfterMs(header: String?): Long? {
    val seconds = header?.trim()?.toDoubleOrNull() ?: return null
    if (!seconds.isFinite() || seconds <= 0) return null
    return (minOf(seconds, MAX_RETRY_AFTER_SECONDS) * 1000).toLong()
}

internal val json = Json { ignoreUnknownKeys = true }

internal suspend fun send(transport: Transport, request: HttpRequest): HttpResult {
    val response = try {
        withTimeoutOrNull(request.timeoutMs.toLong()) { transport.send(request) }
            ?: throw ViaVeritasException("network: timed out", 0, null, null)
    } catch (error: ViaVeritasException) {
        throw error
    } catch (error: CancellationException) {
        throw error
    } catch (error: Exception) {
        throw ViaVeritasException("network: ${error.message}", 0, null, null)
    }
    val etag = response.headers["etag"]
    if (response.status == 304) return HttpResult(304, null, etag)
    val body = response.body.takeIf { it.isNotEmpty() }?.let { runCatching { json.parseToJsonElement(it) }.getOrNull() }
    if (response.status in 200..299) return HttpResult(response.status, body, etag)
    val error = body as? JsonObject
    throw ViaVeritasException(
        error?.get("message").textOrNull ?: "HTTP ${response.status}",
        response.status,
        error?.get("message_code").textOrNull,
        retryAfterMs(response.headers["retry-after"]),
    )
}
