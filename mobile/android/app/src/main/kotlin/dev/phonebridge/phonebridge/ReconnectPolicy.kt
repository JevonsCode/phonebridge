package dev.phonebridge.phonebridge

object ReconnectPolicy {
    fun timedOutReadCanReconnect(method: String) = method == "state" || method == "screenshot"
    enum class EndReason { NETWORK, SERVICE_UNAVAILABLE, OWNER_STOP, PROTOCOL, TIMEOUT, AUTHENTICATION, NOTIFICATIONS }

    fun permitsAutomaticResume(reason: EndReason) =
        reason == EndReason.NETWORK || reason == EndReason.SERVICE_UNAVAILABLE

    fun shouldReconnect(hasPairing: Boolean, resumeAllowed: Boolean, hasService: Boolean) =
        hasPairing && resumeAllowed && hasService

    fun resumeAllowedAfterEnd(previouslyAllowed: Boolean, reason: EndReason) =
        previouslyAllowed && permitsAutomaticResume(reason)

    /** Hub v2 answers a reconnect that races the old socket with 1008 "Device already connected". */
    fun isStaleConnectionRejection(code: Int, reason: String?) = code == 1008 && reason == "Device already connected"

    fun isPermanentHttpRejection(status: Int?) =
        status != null && status in 400..499 && status !in setOf(408, 409, 425, 429)

    // A reset or EOF during negotiation is a network interruption. The next
    // connection still uses the normal trust store and hostname verification.
    fun isTrustFailure(error: Throwable): Boolean {
        val chain = generateSequence(error) { it.cause }.take(12).toList()
        if (chain.any { it is javax.net.ssl.SSLPeerUnverifiedException ||
                it is java.security.cert.CertificateException ||
                it is java.security.cert.CertPathValidatorException }) return true
        if (chain.none { it is javax.net.ssl.SSLException }) return false
        return chain.none { it is java.net.SocketException || it is java.io.EOFException ||
            it is java.net.SocketTimeoutException }
    }

    enum class Recovery { KEEP, RETRY, REPLACE }
    fun onNetworkAvailable(retry: Boolean, active: Boolean, previousNetworkGone: Boolean,
                           protectedRoute: Boolean, busy: Boolean): Recovery = when {
        busy || protectedRoute -> Recovery.KEEP
        retry && !active -> Recovery.RETRY
        active && previousNetworkGone -> Recovery.REPLACE
        else -> Recovery.KEEP
    }

    fun delayMillis(attempt: Int): Long = minOf(30000L, 2000L shl attempt.coerceIn(0, 4))
}
