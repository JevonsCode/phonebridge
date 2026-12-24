package dev.phonebridge.phonebridge

import org.json.JSONObject
import java.io.File
import java.io.RandomAccessFile
import java.security.MessageDigest
import java.util.Base64
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.TimeUnit

/** One channel per paired socket. A pull authorizes at most 32 ordinary sized frames.
 * Only the inbox worker blocks. All writes, including resumed ones, are verified before publish. */
class RelayFileChannel(private val timeoutMs: Long = 30000, private val send: (JSONObject) -> Unit) {
    private companion object {
        const val CHUNK = 16 * 1024
        const val BATCH = 32
    }
    private class Pending(val id: String, val expected: String) {
        val frames = ArrayBlockingQueue<JSONObject>(BATCH + 1)
        @Volatile var aborted = false
        fun abort() {
            aborted = true
            frames.clear()
            frames.offer(JSONObject())
        }
    }
    private var waiting: Pending? = null
    @Volatile var closed = false
        private set

    @Synchronized fun close() {
        closed = true
        waiting?.abort()
    }
    @Synchronized fun abort(id: String) { waiting?.takeIf { it.id == id }?.abort() }

    @Synchronized fun onFrame(frame: JSONObject) {
        val pending = waiting ?: return
        if (pending.id != frame.opt("id")) return
        when (frame.opt("type")) {
            "file_error" -> pending.abort()
            pending.expected -> if (!pending.frames.offer(frame)) pending.abort()
        }
    }

    private fun exchange(request: JSONObject, expected: String, count: Int = 1, consume: (JSONObject) -> Unit) {
        val pending = Pending(request.getString("id"), expected)
        synchronized(this) { check(!closed && waiting == null); waiting = pending }
        try {
            send(request)
            repeat(count) {
                val frame = pending.frames.poll(timeoutMs, TimeUnit.MILLISECONDS)
                check(!closed && !pending.aborted && frame != null) { "File transfer interrupted." }
                consume(frame)
            }
        } finally { synchronized(this) { waiting = null } }
    }
    private fun request(type: String, id: String, key: String) =
        JSONObject().put("type", type).put("id", id).put("streamKey", key)

    fun download(file: IncomingFile, key: String, partial: File, progress: (Long) -> Unit) {
        require(file.size in 1..IncomingFile.MAX_BYTES)
        val digest = MessageDigest.getInstance("SHA-256")
        RandomAccessFile(partial, "rw").use { out ->
            var offset = out.length()
            require(offset in 0..file.size && (offset == file.size || offset % CHUNK == 0L))
            val buffer = ByteArray(CHUNK)
            while (out.filePointer < offset) {
                check(!closed)
                val n = out.read(buffer)
                check(n > 0)
                digest.update(buffer, 0, n)
                progress(out.filePointer)
            }
            while (offset < file.size) {
                val count = minOf(BATCH, ((file.size - offset + CHUNK - 1) / CHUNK).toInt())
                exchange(request("file_pull", file.id, key).put("offset", offset), "file_chunk", count) { frame ->
                    val rawOffset = frame.get("offset")
                    require((rawOffset is Int || rawOffset is Long) && (rawOffset as Number).toLong() == offset)
                    val encoded = frame.get("data") as String
                    val expected = minOf(CHUNK.toLong(), file.size - offset).toInt()
                    require(encoded.length == 4 * ((expected + 2) / 3))
                    val bytes = Base64.getDecoder().decode(encoded)
                    require(bytes.size == expected)
                    out.write(bytes)
                    digest.update(bytes)
                    offset += bytes.size
                    progress(offset)
                }
            }
        }
        require(digest.digest().joinToString("") { "%02x".format(it) } == file.sha256) { "Checksum mismatch." }
        check(!closed)
    }

    fun commit(id: String, key: String) = exchange(request("file_commit",id,key), "file_ready") {}
    fun receipt(id: String, key: String, state: String, location: String?): Boolean = try {
        val msg = request("file_receipt",id,key).put("state",state)
        if (location != null) msg.put("location", location)
        exchange(msg, "file_ack") { require(it.opt("state") == state) }
        true
    } catch (_: Exception) { false }
}
