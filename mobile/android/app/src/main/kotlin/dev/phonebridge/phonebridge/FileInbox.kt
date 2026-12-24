package dev.phonebridge.phonebridge

import android.app.Activity
import android.content.ClipData
import android.content.ContentUris
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.ImageDecoder
import android.util.Size
import android.net.Uri
import android.provider.MediaStore
import android.util.AtomicFile
import androidx.core.content.FileProvider
import okhttp3.Call
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.time.Duration
import java.time.Instant
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/**
 * Called on the main thread; only bounded file IO happens on the worker. Secrets never persist.
 * Verified files are published to the owner's media folders or Download/PhoneBridge to open, share or delete
 * them with the system file manager; deleting a file there removes it from this list.
 */
class FileInbox(private val context: Context) {
    companion object {
        /** Queued and completed files share the byte budget; file count is not a transfer limit. */
        const val MAX_BYTES = 4L * 1024 * 1024 * 1024
        private const val CHECK_INTERVAL_MS = 5_000L

        internal fun parseOffer(value: JSONObject, now: Long = System.currentTimeMillis()): Pair<IncomingFile, Long> {
            val metadata = JSONObject(value.toString())
            val deadline = if (!metadata.has("expiresAt")) now + 600000 else {
                val raw = (metadata.remove("expiresAt") as? Number)?.toDouble()
                    ?: throw IllegalArgumentException("expiresAt must be an integer timestamp.")
                require(raw.isFinite() && raw > 0 && raw < Long.MAX_VALUE.toDouble() && raw == raw.toLong().toDouble()) {
                    "expiresAt must be an integer timestamp."
                }
                raw.toLong()
            }
            return Pair(IncomingFile.parse(metadata), deadline)
        }
    }
    data class Source(val origin: String, val authorization: String, val name: String, val generation: Long, val deviceId: String = "", val system: String = "", val channel: RelayFileChannel? = null, val viaRelay: Boolean = false, val registration: String = "")
    /** [uri] is the published copy; files from older versions keep a private copy until migrated. */
    private data class Entry(val file: IncomingFile, val sourceName: String, var state: String, var time: String = Instant.now().toString(), var error: String = "", var source: Source? = null, @Volatile var expires: Long = System.currentTimeMillis() + 600000, var uri: Uri? = null, var relativePath: String = "", val deviceId: String = "", val system: String = "",
        var streamKey: String? = null, val viaRelay: Boolean = false, val registration: String = "",
        @Volatile var transferred: Long = 0, @Volatile var cancelled: Boolean = false,
        @Volatile var saving: Boolean = false, var accepted: Boolean = false)
    private data class Published(val uri: Uri, val relativePath: String)
    private val root = File(context.filesDir, "inbox").apply { mkdirs() }
    private val index = AtomicFile(File(root, "index.json"))
    private val entries = mutableListOf<Entry>()
    // The owner may cancel while offline. Send only the cancellation on the same pairing.
    private val offlineCancels = mutableListOf<Entry>()
    private val events = mutableListOf<Map<String, Any>>()
    private val preferences = context.getSharedPreferences("file_inbox", Context.MODE_PRIVATE)
    @Volatile private var galleryEnabled = preferences.getBoolean("save_media_to_gallery", true)
    private val receiveQueue = FileReceiveQueue(preferences.getBoolean("auto_receive_enabled", true))
    private val worker = Executors.newSingleThreadExecutor()
    private val previewWorker = Executors.newSingleThreadExecutor()
    private val http = OkHttpClient.Builder().followRedirects(false).followSslRedirects(false).callTimeout(60, TimeUnit.SECONDS).build()
    private var call: Call? = null
    private var lastCheck = 0L

    val autoReceiveEnabled: Boolean get() = receiveQueue.autoReceiveEnabled
    val saveMediaToGallery: Boolean get() = galleryEnabled
    fun setSaveMediaToGallery(enabled: Boolean) {
        galleryEnabled = MediaReceiptPolicy.persistGalleryPreference(galleryEnabled, enabled) { value ->
            preferences.edit().putBoolean("save_media_to_gallery", value).commit()
        }
    }

    /** Applies to offers from existing paired connections; changing it never interrupts a download. */
    fun setAutoReceiveEnabled(enabled: Boolean, resumePending: Boolean = true) {
        receiveQueue.setAutoReceiveEnabled(enabled) { value ->
            preferences.edit().putBoolean("auto_receive_enabled", value).commit()
        }
        if (resumePending) receiveNext()
    }

    internal fun resumePending() = receiveNext()

    init {
        try {
            val data = JSONObject(index.openRead().use { String(it.readBytes()) })
            val records = data.optJSONArray("files") ?: JSONArray()
            for (i in 0 until records.length()) {
                val record = records.getJSONObject(i)
                val file = IncomingFile.parse(record.getJSONObject("file"))
                val uri = record.optString("uri").takeIf { it.startsWith("content://") }?.let(Uri::parse)
                val entry = Entry(file, record.optString("sourceName").take(180), "received", record.getString("time"), uri = uri,
                    deviceId = record.optString("deviceId"), system = record.optString("system"),
                    relativePath = record.optString("relativePath").ifEmpty { uri?.toString()?.let { MediaReceiptPolicy.storedDestination(it)?.relativePath } ?: "" })
                if (uri != null || (privateCopy(file).isFile && privateCopy(file).length() == file.size)) entries.add(entry)
            }
            val history = data.optJSONArray("events") ?: JSONArray()
            for (i in maxOf(0, history.length() - 100) until history.length()) {
                val event = history.getJSONObject(i)
                events.add(mapOf("time" to event.getString("time"), "method" to "file_transfer", "status" to event.getString("status"), "requestId" to event.getString("requestId"), "sourceName" to event.optString("sourceName").take(180)))
            }
        } catch (_: Exception) { /* A missing index never makes unverified files shareable. */ }
        root.listFiles()?.filter { it.isFile && it.name.endsWith(".part") }?.forEach { it.delete() }
        // Preserve completed files even if their index is unreadable. Never erase owner data during recovery.
        migrateLegacyFiles()
    }

    private fun privateCopy(file: IncomingFile) = File(File(root, file.id), file.name)

    /** Moves files received by earlier versions into the visible folder, one at a time. */
    private fun migrateLegacyFiles() {
        entries.filter { it.uri == null }.forEach { entry ->
            val source = privateCopy(entry.file)
            worker.execute {
                val published = try { publish(entry.file, source) } catch (_: Exception) { null }
                BridgeSession.main.post {
                    if (published == null) return@post
                    if (entries.contains(entry)) {
                        entry.uri = published.uri
                        entry.relativePath = published.relativePath
                        try { persist() } catch (_: Exception) { }
                        source.parentFile?.deleteRecursively()
                    } else {
                        // Removed while copying: do not leave an orphan in the owner's folder.
                        delete(published.uri)
                    }
                }
            }
        }
    }

    /** Copies a verified file into its selected visible collection. Worker thread only. */
    private fun publish(file: IncomingFile, verified: File): Published =
        MediaReceiptPolicy.publish(file.mimeType, saveMediaToGallery) { destination -> publish(file, verified, destination) }

    private fun publish(file: IncomingFile, verified: File, destination: MediaReceiptPolicy.Destination): Published {
        val resolver = context.contentResolver
        val collection = when (destination.collection) {
            "images" -> MediaStore.Images.Media.EXTERNAL_CONTENT_URI
            "video" -> MediaStore.Video.Media.EXTERNAL_CONTENT_URI
            else -> MediaStore.Downloads.EXTERNAL_CONTENT_URI
        }
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, file.name)
            put(MediaStore.MediaColumns.MIME_TYPE, file.mimeType)
            put(MediaStore.MediaColumns.RELATIVE_PATH, destination.relativePath)
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }
        val uri = resolver.insert(collection, values)
            ?: throw IllegalStateException("Could not create the received file.")
        try {
            resolver.openOutputStream(uri, "w")!!.use { output -> verified.inputStream().use { it.copyTo(output) } }
            MediaReceiptPolicy.requirePublished(resolver.update(uri, ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }, null, null))
        } catch (error: Exception) {
            delete(uri); throw error
        }
        return Published(uri, destination.relativePath)
    }

    private fun delete(uri: Uri) = try { context.contentResolver.delete(uri, null, null) > 0 } catch (_: Exception) { false }

    /** Drops entries the owner deleted; each collection/volume is queried at most once per check. */
    private fun forgetDeletedFiles() {
        val now = System.currentTimeMillis()
        if (now - lastCheck < CHECK_INTERVAL_MS) return
        lastCheck = now
        val published = entries.filter { it.state == "received" && it.uri != null }
        if (published.isEmpty()) return
        val gone = mutableListOf<Entry>()
        var changed = false
        for ((collection, files) in published.groupBy { MediaReceiptPolicy.collectionUri(it.uri!!.toString()) }) {
            if (collection == null) continue
            val ids = files.map { ContentUris.parseId(it.uri!!) }
            val existing = mutableMapOf<Long, String>()
            try {
                context.contentResolver.query(Uri.parse(collection), arrayOf(MediaStore.MediaColumns._ID, MediaStore.MediaColumns.RELATIVE_PATH),
                    "${MediaStore.MediaColumns._ID} IN (${ids.joinToString(",")})", null, null)?.use { cursor ->
                    while (cursor.moveToNext()) existing[cursor.getLong(0)] = cursor.getString(1) ?: ""
                } ?: continue
            } catch (_: Exception) { continue }
            files.forEach { entry ->
                val id = ContentUris.parseId(entry.uri!!)
                if (id !in existing) gone.add(entry)
                else existing[id]?.takeIf { it.isNotEmpty() && it != entry.relativePath }?.let { entry.relativePath = it; changed = true }
            }
        }
        if (gone.isEmpty() && !changed) return
        entries.removeAll(gone)
        try { persist() } catch (_: Exception) { }
    }

    private fun persist() {
        val data = JSONObject().put("files", JSONArray(entries.filter { it.state == "received" }.map {
            JSONObject().put("file", it.file.json()).put("sourceName", it.sourceName).put("deviceId", it.deviceId).put("system", it.system).put("time", it.time).put("uri", it.uri?.toString() ?: "").put("relativePath", it.relativePath)
        })).put("events", JSONArray(events.map { JSONObject(it) }))
        val output = index.startWrite()
        try { output.write(data.toString().toByteArray()); index.finishWrite(output) }
        catch (error: Exception) { index.failWrite(output); throw error }
    }
    private fun record(entry: Entry, state: String) {
        entry.state = state; entry.time = Instant.now().toString()
        events.add(mapOf("time" to entry.time, "method" to "file_transfer", "status" to state, "requestId" to "${entry.file.id}:$state", "sourceName" to entry.sourceName))
        while (events.size > 100) events.removeAt(0)
        try { persist() } catch (_: Exception) { entry.error = "无法保存接收记录，请检查手机存储空间" }
    }
    fun history(): List<Map<String, Any>> = events.toList()
    private fun expirePending() {
        entries.filter { it.state in setOf("pending", "interrupted") && System.currentTimeMillis() >= it.expires }.forEach {
            receiveQueue.removePending(it.file.id)
            it.source = null; record(it, "expired")
            deletePartial(it.file.id)
        }
    }
    fun status(): List<Map<String, Any>> {
        expirePending()
        forgetDeletedFiles()
        return entries.asReversed().map { entry ->
            val mime = previewType(entry.file)
            mutableMapOf<String, Any>("id" to entry.file.id, "name" to entry.file.name, "size" to entry.file.size,
                "sourceName" to entry.sourceName, "deviceId" to entry.deviceId, "system" to entry.system, "mimeType" to mime, "canPreview" to (entry.state == "received" && supportsPreview(mime)), "state" to entry.state, "error" to entry.error, "time" to entry.time,
                "autoReceiveEnabled" to autoReceiveEnabled).apply {
                if (entry.state in setOf("pending", "receiving", "interrupted")) put("expiresAt", entry.expires)
                if (entry.streamKey != null && entry.state in setOf("pending", "receiving", "interrupted")) {
                    put("transferred", entry.transferred)
                    put("canCancel", !entry.saving && entry.state in setOf("interrupted", "receiving"))
                    put("saving", entry.saving)
                }
                entry.uri?.toString()?.let { uri -> MediaReceiptPolicy.storedDestination(uri)?.let { destination ->
                    put("location", if (destination.collection == "downloads") "downloads" else "gallery")
                    put("relativePath", entry.relativePath.ifEmpty { destination.relativePath })
                } }
            }
        }
    }
    fun storage(): Map<String, Any> {
        val received = entries.filter { it.state == "received" }
        val downloads = received.count { it.uri?.toString()?.let { uri -> MediaReceiptPolicy.storedDestination(uri)?.collection } == "downloads" }
        val gallery = received.count { it.uri?.toString()?.let { uri -> MediaReceiptPolicy.storedDestination(uri)?.collection } in setOf("images", "video") }
        return mapOf("folder" to AppStorage.relativePath.trimEnd('/'), "mediaInGalleryEnabled" to saveMediaToGallery,
            "galleryFolders" to listOf("Pictures/PhoneBridge", "Movies/PhoneBridge"), "files" to received.size,
            "downloadFiles" to downloads, "galleryFiles" to gallery,
              "downloadBytes" to received.filter { it.uri?.toString()?.let { uri -> MediaReceiptPolicy.storedDestination(uri)?.collection } == "downloads" }.sumOf { it.file.size },
            "bytes" to received.sumOf { it.file.size }, "cacheBytes" to AppStorage.cacheBytes(context))
    }
    fun offer(value: JSONObject, source: Source): Map<String, Any> {
        val params = JSONObject(value.toString())
        val key = params.remove("streamKey") as? String
        require((key != null) == (source.channel != null))
        if (key != null) require(java.util.UUID.fromString(key).toString() == key)
        val (file, deadline) = parseOffer(params)
        require(deadline > System.currentTimeMillis())
        require(file.size <= if (key == null) 50L * 1024 * 1024 else IncomingFile.MAX_BYTES)
        status()
        require(BridgeSession.isFileSourceCurrent(source.generation)) { "Computer disconnected. Send the file again after reconnecting." }
        require(entries.none { it.file.id == file.id } &&
            events.none { (it["requestId"] as? String)?.substringBefore(':') == file.id }) { "Duplicate file offer." }
        val reserved = entries.filter { it.state in setOf("received", "pending", "receiving", "interrupted") }
        require(reserved.sumOf { it.file.size } + file.size <= MAX_BYTES) { "Inbox full. Remove received files first." }
        entries.removeAll { it.state != "received" && it.state !in setOf("pending", "receiving", "interrupted") }
        val entry = Entry(file, source.name, "pending", source = source, expires = deadline, deviceId = source.deviceId, system = source.system, streamKey = key, viaRelay = source.viaRelay, registration = source.registration)
        receiveQueue.offer(file.id, source.generation)
        entries.add(entry); record(entry, "pending")
        receiveNext()
        return mapOf("queued" to true, "id" to file.id, "state" to entry.state, "autoReceiveEnabled" to autoReceiveEnabled)
    }
    private fun deletePartial(id: String) { worker.execute { File(root, "$id.part").delete() } }

    fun disconnected(sourceGeneration: Long? = null, interrupted: Boolean = false) {
        val affected = entries.filter { (it.state == "pending" || it.state == "receiving") &&
            (sourceGeneration == null || it.source?.generation == sourceGeneration) }
        if (receiveQueue.disconnected(sourceGeneration) != null) { call?.cancel(); call = null }
        affected.forEach {
            it.source = null
            if (interrupted && it.streamKey != null && it.accepted && !it.saving && !it.cancelled) {
                it.expires = System.currentTimeMillis() + 600000
                record(it, "interrupted")
                BridgeSession.main.postDelayed({ expirePending() }, 600001)
            } else {
                it.cancelled = true
                record(it, "cancelled")
                deletePartial(it.file.id)
            }
        }
        receiveNext()
    }

    fun abandonInterrupted(computer: String? = null) {
        offlineCancels.removeAll { computer == null || it.deviceId == computer }
        entries.filter { it.state == "interrupted" && (computer == null || it.deviceId == computer) }
            .forEach { cancel(it.file.id, notify = false) }
    }

    fun reconnected(source: Source) {
        expirePending()
        offlineCancels.filter { it.deviceId == source.deviceId && it.registration == source.registration &&
            it.viaRelay == source.viaRelay }.forEach { item ->
            offlineCancels.remove(item)
            if (item.expires > System.currentTimeMillis()) worker.execute { acknowledge(source, item, "cancelled") }
        }
        entries.filter { it.state == "interrupted" && it.deviceId == source.deviceId &&
            it.viaRelay == source.viaRelay && it.registration == source.registration }.forEach {
            it.source = source
            receiveQueue.offer(it.file.id, source.generation, accepted = true)
            record(it, "pending")
        }
        receiveNext()
    }

    fun cancelFromComputer(id: String, generation: Long) {
        val match = entries.firstOrNull { it.file.id == id && it.source?.generation == generation } ?: return
        if (!match.saving && match.state in setOf("pending","receiving")) cancel(id, notify = false)
    }

    fun cancel(id: String, notify: Boolean = true) {
        val item = entry(id)
        require(item.streamKey != null && !item.saving && item.state in setOf("pending","receiving","interrupted"))
        item.cancelled = true
        val source = item.source
        source?.channel?.abort(id)
        receiveQueue.active?.takeIf { it.id == id }?.let { receiveQueue.finish(it) }
        receiveQueue.removePending(id)
        item.source = null
        record(item, "cancelled")
        deletePartial(id)
        when {
            !notify -> item.streamKey = null
            source != null -> worker.execute { acknowledge(source, item, "cancelled") }
            else -> {
                offlineCancels.add(item)
                BridgeSession.main.postDelayed({
                    if (offlineCancels.remove(item)) item.streamKey = null
                }, 600001)
            }
        }
        receiveNext()
    }
    private fun entry(id: String) = entries.find { it.file.id == id } ?: throw IllegalArgumentException("File unavailable.")
    private fun request(source: Source, path: String) = Request.Builder().url(source.origin + path).header("Authorization", source.authorization)
    fun receive(id: String) {
        status()
        val entry = entry(id); val source = entry.source
        require(entry.state == "pending" && source != null && receiveQueue.active == null &&
            BridgeSession.isFileSourceCurrent(source.generation)) { "File expired or disconnected. Ask the computer to send it again." }
        val transfer = receiveQueue.receive(id) ?: throw IllegalArgumentException("File unavailable.")
        startReceiving(entry, source, transfer)
    }
    private fun receiveNext() {
        expirePending()
        while (true) {
            val transfer = receiveQueue.nextAutomatic() ?: return
            val entry = entries.find { it.file.id == transfer.id }
            val source = entry?.source
            if (entry == null || entry.state != "pending" || source == null || source.generation != transfer.generation ||
                !BridgeSession.isFileSourceCurrent(source.generation)) {
                receiveQueue.finish(transfer)
                if (entry?.state == "pending") { entry.source = null; record(entry, "cancelled") }
                continue
            }
            startReceiving(entry, source, transfer)
            return
        }
    }
    private fun startReceiving(entry: Entry, source: Source, transfer: FileReceiveQueue.Transfer) {
        val id = entry.file.id
        val partial = File(root, "$id.part")
        val download = if (source.channel != null) null else http.newCall(request(source, "/files/$id").build())
        entry.accepted = true
        call = download; record(entry, "receiving")
        worker.execute {
            var published: Published? = null
            try {
                if (source.channel != null) {
                    val key = requireNotNull(entry.streamKey)
                    // Private partial and pending MediaStore copy coexist briefly.
                    require(root.usableSpace >= entry.file.size - partial.length() + 16L * 1024 * 1024)
                    check(!entry.cancelled)
                    source.channel.download(entry.file, key, partial) { count ->
                        check(!entry.cancelled)
                        entry.transferred = count
                        entry.expires = System.currentTimeMillis() + 600000
                    }
                    check(!entry.cancelled)
                    source.channel.commit(id, key)
                    entry.saving = true
                    check(!entry.cancelled && !source.channel.closed)
                } else download!!.execute().use { response ->
                    require(response.isSuccessful && response.body != null)
                    val body = response.body!!
                    require(body.contentLength() == entry.file.size)
                    body.byteStream().use { input -> partial.outputStream().use { output -> entry.file.copyVerified(input, output) } }
                }
                // Only a verified file ever reaches the visible folder.
                published = publish(entry.file, partial)
            } catch (_: Exception) { }
            // Keep only an authenticated interrupted prefix. The single worker fences it
            // against the next generation re-opening the same partial after reconnection.
            if (published != null || entry.cancelled || source.channel?.closed != true) partial.delete()
            BridgeSession.main.post {
                val result = published
                if (!receiveQueue.isCurrent(transfer)) {
                    result?.uri?.let(::delete); return@post
                }
                call = null; receiveQueue.finish(transfer)
                if (entry !in entries || entry.source !== source || !BridgeSession.isFileSourceCurrent(source.generation)) {
                    result?.uri?.let(::delete)
                    if (entry in entries && entry.state == "receiving") { entry.source = null; record(entry, "cancelled") }
                    receiveNext()
                    return@post
                }
                if (result == null) {
                    entry.error = "接收失败，文件可能已过期，请让电脑重新发送"; entry.source = null; record(entry, "failed")
                    // Release the hub's slot after a failed local reception.
                    worker.execute { acknowledge(source, entry, "failed") }
                } else {
                    entry.uri = result.uri; entry.relativePath = result.relativePath; entry.source = null; record(entry, "received")
                    worker.execute {
                        val location = if (MediaReceiptPolicy.storedDestination(result.uri.toString())?.collection in setOf("images", "video")) "gallery" else "downloads"
                        val acknowledged = acknowledge(source, entry, "received", location)
                        if (!acknowledged) BridgeSession.main.post { entry.error = "文件已接收，电脑未收到回执" }
                    }
                }
                receiveNext()
            }
        }
    }
    private fun acknowledge(source: Source, entry: Entry, state: String, location: String? = null): Boolean {
        val id = entry.file.id
        if (source.channel != null) {
            val key = entry.streamKey ?: return false
            val acknowledged = source.channel.receipt(id, key, state, location)
            BridgeSession.main.post { entry.streamKey = null }
            return acknowledged
        }
        return try {
            val received = state == "received"
            val builder = request(source, "/files/$id" + if (received) "/received" else "")
            if (received) builder.post(ByteArray(0).toRequestBody()) else builder.delete()
            http.newCall(builder.build()).execute().use { it.isSuccessful }
        } catch (_: Exception) { false }
    }
    fun decline(id: String) {
        val entry = entry(id); require(entry.state == "pending")
        receiveQueue.removePending(id)
        val source = entry.source; entry.source = null; record(entry, "declined")
        if (source != null) worker.execute { acknowledge(source, entry, "declined") }
        receiveNext()
    }
    private fun discard(entry: Entry) {
        val uri = entry.uri
        if (uri != null) {
            context.revokeUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION)
            delete(uri)
        } else if (entry.state == "received") {
            val legacy = FileProvider.getUriForFile(context, "${context.packageName}.files", privateCopy(entry.file))
            context.revokeUriPermission(legacy, Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        privateCopy(entry.file).parentFile?.let { if (it.exists()) it.deleteRecursively() }
        entries.remove(entry)
    }
    fun remove(id: String) {
        val entry = entry(id); require(entry.state !in setOf("receiving", "pending", "interrupted"))
        discard(entry); persist()
    }
    /** Deletes finished files older than [olderThanDays]; null clears every finished file. */
    fun cleanup(olderThanDays: Int?): Int {
        require(olderThanDays == null || olderThanDays in 1..3650)
        val cutoff = olderThanDays?.let { Instant.now().minus(Duration.ofDays(it.toLong())) }
        val old = entries.filter { it.state !in setOf("pending", "receiving", "interrupted") }
            .filter { cutoff == null || (runCatching { Instant.parse(it.time) }.getOrNull() ?: Instant.EPOCH).isBefore(cutoff) }
        old.forEach(::discard)
        persist()
        return old.size
    }
    private fun previewType(file: IncomingFile): String {
        if (file.mimeType != "application/octet-stream") return file.mimeType
        val extension = file.name.substringAfterLast('.', "").lowercase(java.util.Locale.ROOT)
        return android.webkit.MimeTypeMap.getSingleton().getMimeTypeFromExtension(extension) ?: file.mimeType
    }

    private fun supportsPreview(type: String) = type.startsWith("image/") || type.startsWith("video/") ||
        type.startsWith("audio/") || type.startsWith("text/") || type.startsWith("application/vnd.openxmlformats-officedocument.") ||
        type.startsWith("application/vnd.oasis.opendocument.") || type in setOf("application/pdf", "application/rtf",
            "application/msword", "application/vnd.ms-excel", "application/vnd.ms-powerpoint")

    private fun readableUri(entry: Entry): Uri {
        require(entry.state == "received")
        return entry.uri ?: privateCopy(entry.file).let {
            require(it.isFile); FileProvider.getUriForFile(context, "${context.packageName}.files", it)
        }
    }

    fun previewImage(id: String, thumbnail: Boolean, complete: (ByteArray?) -> Unit) {
        val entry = entries.find { it.file.id == id && it.state == "received" }
        if (entry == null) { complete(null); return }
        val uri = readableUri(entry)
        val resolver = context.contentResolver
        previewWorker.execute {
            val bytes = runCatching {
                val size = if (thumbnail) 144 else 1920
                fun decodeImage(): Bitmap {
                    require(previewType(entry.file).startsWith("image/"))
                    return ImageDecoder.decodeBitmap(ImageDecoder.createSource(resolver, uri)) { decoder, info, _ ->
                        val scale = minOf(1.0, size.toDouble() / maxOf(info.size.width, info.size.height))
                        decoder.setTargetSize(maxOf(1, (info.size.width * scale).toInt()), maxOf(1, (info.size.height * scale).toInt()))
                        decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
                    }
                }
                val bitmap = if (thumbnail) runCatching { resolver.loadThumbnail(uri, Size(size, size), null) }
                    .getOrElse { decodeImage() } else decodeImage()
                try {
                    java.io.ByteArrayOutputStream().use { out ->
                        check(bitmap.compress(Bitmap.CompressFormat.PNG, 100, out))
                        out.toByteArray()
                    }
                } finally { bitmap.recycle() }
            }.getOrNull()
            BridgeSession.main.post { complete(bytes.takeIf { entry in entries }) }
        }
    }

    fun openPreview(activity: Activity, id: String) {
        val entry = entry(id)
        val uri = readableUri(entry)
        val type = previewType(entry.file)
        require(supportsPreview(type)) { "Unsupported preview format." }
        activity.startActivity(Intent(Intent.ACTION_VIEW).setDataAndType(uri, type).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION))
    }

    fun share(activity: Activity, id: String) {
        val entry = entry(id)
        val uri = readableUri(entry)
        val intent = Intent(Intent.ACTION_SEND).setType(entry.file.mimeType)
            .putExtra(Intent.EXTRA_STREAM, uri).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        intent.clipData = ClipData.newUri(context.contentResolver, entry.file.name, uri)
        activity.startActivity(Intent.createChooser(intent, null))
        events.add(mapOf("time" to Instant.now().toString(), "method" to "file_transfer", "status" to "share_opened", "requestId" to "${entry.file.id}:share:${System.currentTimeMillis()}", "sourceName" to entry.sourceName))
        while (events.size > 100) events.removeAt(0)
        persist()
    }
    fun readHistory(source: Source, complete: (String?, String?) -> Unit) {
        worker.execute {
            val result = try {
                http.newCall(request(source, "/operations?limit=100").build()).execute().use { response ->
                    require(response.isSuccessful)
                    val input = response.body!!.byteStream()
                    val output = java.io.ByteArrayOutputStream()
                    val buffer = ByteArray(8192)
                    while (true) {
                        val count = input.read(buffer); if (count < 0) break
                        require(output.size() + count <= 1024 * 1024)
                        output.write(buffer, 0, count)
                    }
                    val bytes = output.toByteArray()
                    require(bytes.size <= 1024 * 1024)
                    JSONObject(String(bytes)).getJSONArray("operations").toString()
                }
            } catch (_: Exception) { null }
            BridgeSession.main.post {
                if (!BridgeSession.isFileSourceCurrent(source.generation)) complete(null, "连接已切换，请刷新日志")
                else complete(result, if (result == null) "无法读取电脑日志，请检查连接后刷新" else null)
            }
        }
    }
}
