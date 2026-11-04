package app.viaveritas.core

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import java.net.HttpURLConnection
import java.net.URL

/** A refusal from the API: its status (0 for the network), its `message_code`, and the wait it asked for (ms) when throttled. */
public class ViaVeritasException(
    message: String,
    public val status: Int,
    public val code: String?,
    public val retryAfterMs: Long?,
) : Exception(message) {
    /** Worth sending again later: the network, a throttle, a timeout or the server's own failure. */
    public val retryable: Boolean get() = status == 0 || status == 408 || status == 429 || status >= 500
}

public class HttpRequest(
    public val method: String,
    public val url: String,
    public val headers: Map<String, String>,
    public val body: String?,
    public val timeoutMs: Int,
)

public class HttpResponse(public val status: Int, public val body: String, public val headers: Map<String, String>)

public class HttpResult(public val status: Int, public val body: JsonElement?, public val etag: String?)

/** Sends one request: what the client calls with, and what tests replace. */
public fun interface Transport {
    public suspend fun send(request: HttpRequest): HttpResponse
}

/** `HttpURLConnection`: on the JVM and on Android, with no dependency. */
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
