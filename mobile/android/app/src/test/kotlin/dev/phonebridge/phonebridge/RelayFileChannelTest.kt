package dev.phonebridge.phonebridge

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.io.File
import java.security.MessageDigest
import java.util.Base64
import java.util.UUID

class RelayFileChannelTest {
    private val bytes = ByteArray(1024 * 1024 + 101) { (it * 7).toByte() }
    private val key = UUID.randomUUID().toString()
    private val file = IncomingFile(UUID.randomUUID().toString(), "archive.bin", "application/octet-stream", bytes.size.toLong(),
        MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) })
    private fun chunk(offset: Int, data: ByteArray) = JSONObject().put("id", file.id).put("type", "file_chunk")
        .put("offset", offset).put("data", Base64.getEncoder().encodeToString(data))

    private fun channel(pulls: MutableList<Int>): RelayFileChannel {
        lateinit var channel: RelayFileChannel
        channel = RelayFileChannel(100) { frame ->
            assertEquals(file.id, frame.getString("id"))
            assertEquals(key, frame.getString("streamKey"))
            when (frame.getString("type")) {
                "file_pull" -> {
                    val offset = frame.getInt("offset")
                    pulls.add(offset)
                    channel.onFrame(chunk(offset, byteArrayOf(9)).put("id", UUID.randomUUID().toString()))
                    for (start in offset until minOf(bytes.size,offset + 32 * 16384) step 16384) {
                        channel.onFrame(chunk(start, bytes.copyOfRange(start, minOf(bytes.size, start + 16384))))
                    }
                }
                "file_commit" -> channel.onFrame(JSONObject().put("id",file.id).put("type","file_ready"))
                "file_receipt" -> {
                    assertEquals("downloads", frame.getString("location"))
                    assertEquals("received", frame.getString("state"))
                    channel.onFrame(JSONObject(frame.toString()).put("type", "file_ack"))
                }
                else -> fail()
            }
        }
        return channel
    }

    @Test fun resumesOnlyAcceptedOffersAndVerifiesPrefixAndRemainder() {
        val part = File.createTempFile("inbox-", ".part")
        try {
            val pulls = mutableListOf<Int>()
            val first = channel(pulls)
            assertTrue(pulls.isEmpty())
            assertThrows(IllegalStateException::class.java) {
                first.download(file,key,part) { if (it == 49152L) first.close() }
            }
            assertEquals(49152L, part.length())
            val second = channel(pulls)
            second.download(file,key,part) {}
            assertEquals(listOf(0,49152,573440), pulls)
            assertArrayEquals(bytes, part.readBytes())
            second.commit(file.id,key)
            assertTrue(second.receipt(file.id,key,"received","downloads"))
            part.writeBytes(ByteArray(16384))
            assertThrows(IllegalArgumentException::class.java) { second.download(file,key,part) {} }
        } finally { part.delete() }
    }

    @Test fun refusesUnorderedChunksOversizedFilesMissingAcksAndInterruptions() {
        val part = File.createTempFile("inbox-", ".part")
        try {
            val idle = RelayFileChannel(10) {}
            for (size in listOf(0L,IncomingFile.MAX_BYTES+1)) {
                assertThrows(IllegalArgumentException::class.java) { idle.download(file.copy(size=size),key,part) {} }
            }
            assertThrows(IllegalStateException::class.java) { idle.download(file,key,part) {} }
            assertFalse(idle.receipt(file.id,key,"received","downloads"))
            lateinit var c: RelayFileChannel
            for (offset in listOf(0,16384)) {
                c = RelayFileChannel { c.onFrame(chunk(offset,byteArrayOf(1))) }
                assertThrows(IllegalArgumentException::class.java) { c.download(file,key,part) {} }
            }
            c = RelayFileChannel { c.abort(file.id) }
            assertThrows(IllegalStateException::class.java) { c.download(file,key,part) {} }
            assertEquals(0L,part.length())
            c = RelayFileChannel { c.onFrame(JSONObject().put("type","file_error").put("id",file.id)) }
            assertFalse(c.receipt(file.id,key,"declined",null))
        } finally { part.delete() }
    }

    @Test fun manualQueueKeepsConsentForOnlyTheInterruptedFile() {
        val queue = FileReceiveQueue(false)
        queue.offer("new",1)
        queue.offer("partial",2)
        assertNull(queue.nextAutomatic())
        val accepted = queue.receive("partial")
        assertSame(accepted,queue.disconnected(2))
        queue.offer("partial",3,accepted=true)
        val resumed = queue.nextAutomatic()!!
        assertEquals("partial",resumed.id)
        assertFalse(queue.finish(accepted!!))
        queue.finish(resumed)
        assertNull(queue.nextAutomatic())
    }
}
