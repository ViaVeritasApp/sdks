package app.viaveritas.core

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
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
 * @property retryAfterMs How long the API asked to wait (ms), from `Retry-After`; null when it didn't.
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
 * @property timeoutMs How long to wait to connect, and again to read (ms).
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

/** `HttpURLConnection`, on [Dispatchers.IO]: on the JVM and on Android, with no dependency. The client's default. */
public object UrlConnectionTransport : Transport {
    override suspend fun send(request: HttpRequest): HttpResponse = withContext(Dispatchers.IO) {
        val connection = URL(request.url).openConnection() as HttpURLConnection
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
            val body = stream?.use { it.readBytes().toString(Charsets.UTF_8) } ?: ""
            val headers = connection.headerFields.filterKeys { it != null }.mapKeys { it.key.lowercase() }.mapValues { it.value.firstOrNull() ?: "" }
            HttpResponse(status, body, headers)
        } finally {
            connection.disconnect()
        }
    }
}

internal val json = Json { ignoreUnknownKeys = true }

internal suspend fun send(transport: Transport, request: HttpRequest): HttpResult {
    val response = try {
        transport.send(request)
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
        response.headers["retry-after"]?.toDoubleOrNull()?.let { (it * 1000).toLong() },
    )
}
