package app.viaveritas.core

import kotlinx.coroutines.runBlocking
import java.net.ServerSocket
import kotlin.concurrent.thread
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertTrue

/** The default transport against a local server that answers as told. */
class HttpTest {
    private val server = ServerSocket(0)
    private val url = "http://127.0.0.1:${server.localPort}/experiments/v1/config"

    private fun answer(write: (java.io.OutputStream) -> Unit) = thread(isDaemon = true) {
        server.accept().use { socket ->
            val input = socket.getInputStream().bufferedReader()
            while (input.readLine()?.isNotEmpty() == true) Unit
            runCatching { write(socket.getOutputStream()) }
        }
    }

    @AfterTest
    fun close() = server.close()

    @Test
    fun `a body that stalls fails the request at its timeout`() = runBlocking {
        answer { out ->
            out.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{\"a\":".toByteArray())
            out.flush()
            while (true) {
                Thread.sleep(200)
                out.write(" ".toByteArray())
                out.flush()
            }
        }
        val started = System.currentTimeMillis()
        val error = assertFailsWith<ViaVeritasException> { send(UrlConnectionTransport, HttpRequest("GET", url, emptyMap(), null, 1_000)) }
        assertEquals(0, error.status)
        assertTrue(System.currentTimeMillis() - started < 5_000)
    }

    @Test
    fun `a body over 10 MB fails the request`() = runBlocking {
        answer { out ->
            out.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n".toByteArray())
            val chunk = ByteArray(64 * 1024) { ' '.code.toByte() }
            repeat(11 * 16 + 1) { out.write(chunk) }
            out.flush()
        }
        val error = assertFailsWith<ViaVeritasException> { send(UrlConnectionTransport, HttpRequest("GET", url, emptyMap(), null, 10_000)) }
        assertEquals(0, error.status)
    }

    @Test
    fun `an answer within the limits is read`() = runBlocking {
        answer { out ->
            out.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nETag: \"v1\"\r\nContent-Length: 11\r\nConnection: close\r\n\r\n{\"ok\":true}".toByteArray())
            out.flush()
        }
        val result = send(UrlConnectionTransport, HttpRequest("GET", url, emptyMap(), null, 5_000))
        assertEquals(200, result.status)
        assertEquals("\"v1\"", result.etag)
    }

    @Test
    fun `a transport that never answers fails at the timeout`() = runBlocking {
        val hanging = Transport { kotlinx.coroutines.awaitCancellation() }
        val error = assertFailsWith<ViaVeritasException> { send(hanging, HttpRequest("GET", url, emptyMap(), null, 200)) }
        assertEquals(0, error.status)
    }
}
