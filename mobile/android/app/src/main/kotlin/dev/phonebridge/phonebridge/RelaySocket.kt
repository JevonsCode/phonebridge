package dev.phonebridge.phonebridge

import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString

/** OkHttp still verifies the server certificate. The owner-authorized session starts
 * only after the paired desktop proves possession of the separate relay secret. */
internal class RelaySocket(
    factory: WebSocket.Factory,
    url: String,
    private val session: RelaySession,
    private val target: WebSocketListener
) : WebSocket, WebSocketListener() {
    private val request = Request.Builder().url(url).header("Authorization", "Bearer " + session.room).build()
    private var handshake: Response? = null
    @Volatile private var ready = false
    private val wire = factory.newWebSocket(request, this)

    override fun request() = request
    override fun queueSize() = wire.queueSize()
    override fun cancel() = wire.cancel()
    override fun close(code: Int, reason: String?) = wire.close(1000, null)
    override fun send(bytes: ByteString) = false
    override fun send(text: String): Boolean = synchronized(this) {
        ready && runCatching { wire.send(session.seal("M$text")) }.getOrDefault(false)
    }

    override fun onOpen(webSocket: WebSocket, response: Response) {
        handshake = response
        if (!webSocket.send(session.hello)) webSocket.cancel()
    }

    override fun onMessage(webSocket: WebSocket, text: String) {
        try {
            val response = handshake
            if (response != null) {
                session.accept(text)
                handshake = null
                ready = true
                // Relay v1 requires a v2 Hub. Do not trust any metadata from the proxy.
                target.onOpen(this, response.newBuilder()
                    .removeHeader("X-PhoneBridge-System")
                    .header("X-PhoneBridge-Protocol", "2")
                    .header("X-PhoneBridge-Device-Management", "1").build())
                return
            }
            check(ready)
            val plain = session.open(text)
            when {
                plain.startsWith("M") -> target.onMessage(this, plain.substring(1))
                plain == "C4004" || plain == "C4003" || plain == "C1008" -> {
                    ready = false
                    target.onClosing(this, plain.substring(1).toInt(), "")
                    webSocket.close(1000, null)
                }
                else -> reject(webSocket)
            }
        } catch (_: Exception) { reject(webSocket) }
    }

    private fun reject(webSocket: WebSocket) {
        ready = false
        target.onClosing(this, 1008, "Relay authentication failed")
        webSocket.cancel()
    }

    override fun onMessage(webSocket: WebSocket, bytes: ByteString) = reject(webSocket)

    // A proxy close is a transport interruption. It cannot revoke a saved phone.
    override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
        ready = false
        target.onClosing(this, 1012, "")
    }
    override fun onClosed(webSocket: WebSocket, code: Int, reason: String) = target.onClosed(this, 1012, "")
    override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) = target.onFailure(this, t, response)
}
