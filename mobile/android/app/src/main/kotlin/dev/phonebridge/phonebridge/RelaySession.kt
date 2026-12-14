package dev.phonebridge.phonebridge

import java.nio.ByteBuffer
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/** Counterpart to bridge/src/relay-session.ts. Only a room ticket goes in HTTP headers. */
internal class RelaySession(
    private val secret: String,
    nonce: ByteArray = ByteArray(16).also { SecureRandom().nextBytes(it) }
) {
    private fun encode(bytes: ByteArray) = Base64.getUrlEncoder().withoutPadding().encodeToString(bytes)
    private fun mac(key: ByteArray, label: String) = Mac.getInstance("HmacSHA256").run {
        init(SecretKeySpec(key, "HmacSHA256"))
        doFinal(label.toByteArray())
    }
    private val challenge = encode(nonce)
    val room = encode(mac(secret.toByteArray(), "room"))
    val hello = "p1.$challenge." + encode(mac(secret.toByteArray(), "p1.$challenge"))
    private lateinit var outbound: SecretKeySpec
    private lateinit var inbound: SecretKeySpec
    private var sent = 0L
    private var received = 0L

    fun accept(proof: String) {
        check(!::inbound.isInitialized)
        val match = Regex("""d1\.([\w-]{22})\.([\w-]{43})""").matchEntire(proof)
            ?: throw IllegalArgumentException("Missing desktop proof")
        val root = mac(secret.toByteArray(), "PhoneBridge relay v1\n$challenge\n" + match.groupValues[1])
        require(MessageDigest.isEqual(match.groupValues[2].toByteArray(), encode(mac(root, "desktop")).toByteArray()))
        outbound = SecretKeySpec(mac(root, "to-desktop"), "AES")
        inbound = SecretKeySpec(mac(root, "to-device"), "AES")
    }

    private fun cipher(mode: Int, key: SecretKeySpec, seq: Long) = Cipher.getInstance("AES/GCM/NoPadding").apply {
        require(seq >= 0)
        init(mode, key, GCMParameterSpec(128, ByteBuffer.allocate(12).putLong(4, seq).array()))
    }

    @Synchronized fun seal(text: String): String {
        val encrypted = cipher(Cipher.ENCRYPT_MODE, outbound, sent++).doFinal(text.toByteArray())
        return "e1." + encode(encrypted)
    }

    fun open(frame: String): String {
        require(frame.startsWith("e1.") && frame.length <= 44000)
        val payload = frame.substring(3)
        val bytes = Base64.getUrlDecoder().decode(payload)
        require(bytes.size >= 17 && encode(bytes) == payload)
        val plain = cipher(Cipher.DECRYPT_MODE, inbound, received).doFinal(bytes)
        received++
        return String(plain, Charsets.UTF_8)
    }
}
