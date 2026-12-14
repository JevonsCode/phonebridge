package dev.phonebridge.phonebridge

import okhttp3.*
import okio.ByteString
import org.junit.Assert.*
import org.junit.Test

class RelaySocketTest {
    @Test fun transportGatesConnectionAndNeverSendsPairingKeyOrPlaintext() {
        val key = "pbr1_" + "A".repeat(43)
        val writes = mutableListOf<String>()
        lateinit var handler: WebSocketListener
        lateinit var wire: WebSocket
        var opened = false
        var received = ""
        val factory = object : WebSocket.Factory {
            override fun newWebSocket(request: Request, listener: WebSocketListener): WebSocket {
                assertEquals("Bearer YYEWD6k7WYMoTIyW5my-pCiGkfpk3pshD8V_4Em2bXc", request.header("Authorization"))
                handler = listener
                wire = object : WebSocket {
                    override fun request() = request
                    override fun queueSize() = 0L
                    override fun send(text: String) = writes.add(text)
                    override fun send(bytes: ByteString) = false
                    override fun cancel() {}
                    override fun close(code: Int, reason: String?) = true
                }
                return wire
            }
        }
        val socket = RelaySocket(factory, "wss://relay.example/phonebridge/device", RelaySession(key, ByteArray(16) { 1 }),
            object : WebSocketListener() {
                override fun onOpen(webSocket: WebSocket, response: Response) { opened = true }
                override fun onMessage(webSocket: WebSocket, text: String) { received = text }
            })
        handler.onOpen(wire, Response.Builder().request(wire.request()).protocol(Protocol.HTTP_1_1).code(101).message("OK").build())
        assertFalse(opened)
        assertEquals(listOf("p1.AQEBAQEBAQEBAQEBAQEBAQ.yV33dDw0ilbhdSyPjG5FPKuU9pRSLsoUUO6QWJrlTV8"), writes)
        handler.onMessage(wire, "d1.AgICAgICAgICAgICAgICAg.JbQnYkaJJoXOZs3ZjLUa_8F5V_hWv0F1v9rlnVRIKmA")
        assertTrue(opened)
        assertTrue(socket.send("hello 你好"))
        assertEquals("e1.Jgr4rXmgaUgf-eHdFOayLYLqqrN-UVXjau3lA84", writes.last())
        handler.onMessage(wire, "e1.91LqJX0IdGeCoeM9zlgLG2niwZkGEA")
        assertEquals("world", received)
    }
}
