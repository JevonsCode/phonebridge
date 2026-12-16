package dev.phonebridge.phonebridge

import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import java.security.MessageDigest
import java.security.SecureRandom
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

/** A single reachability challenge. No device commands enter this listener. */
object RelayPresence {
    private val client = OkHttpClient.Builder().followRedirects(false).followSslRedirects(false).build()
    private val random = SecureRandom()
    private fun hex(bytes: ByteArray) = bytes.joinToString("") { "%02x".format(it.toInt() and 255) }
    private fun hash(value: String) = hex(MessageDigest.getInstance("SHA-256").digest(value.toByteArray()))
    private fun sign(key: String, value: String) = Mac.getInstance("HmacSHA256").run {
        init(SecretKeySpec(key.toByteArray(), "HmacSHA256"))
        hex(doFinal(value.toByteArray()))
    }
    fun request(key: String, origin: String): Request {
        require(origin.matches(Regex("wss://[A-Za-z0-9.-]+(:[0-9]{1,5})?")))
        require(key.matches(Regex("[A-Za-z0-9_-]{43}")))
        val phone = sign(key, "phone")
        val peer = hash(sign(key, "desktop"))
        val room = hash("PhoneBridge room v1\n$peer\n" + hash(phone))
        return Request.Builder().url("$origin/v1/rooms/$room/phone")
            .header("Authorization", "Bearer $phone").header("X-PhoneBridge-Peer", peer).build()
    }
    fun check(key: String, origin: String, verified: (WebSocket) -> Unit): WebSocket {
        val nonce = hex(ByteArray(16).also(random::nextBytes))
        val expected = "proof $nonce " + sign(key, "online:$nonce")
        return client.newWebSocket(request(key, origin), object : WebSocketListener() {
            override fun onOpen(webSocket: WebSocket, response: Response) { webSocket.send("check $nonce") }
            override fun onMessage(webSocket: WebSocket, text: String) {
                if (MessageDigest.isEqual(text.toByteArray(), expected.toByteArray())) verified(webSocket)
                webSocket.close(1000, "Finished")
            }
            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) { webSocket.close(1000, null) }
        })
    }
}
