package dev.phonebridge.phonebridge

/** Main-thread state. Elapsed time includes sleep. A grant is not evidence of a live binding. */
internal class BindingRecovery {
    private var missingSince: Long? = null
    private var failedSince: Long? = null

    fun state(authorized: Boolean, ready: Boolean, now: Long): String {
        if (!authorized || ready) {
            missingSince = null
            return if (authorized) "ready" else "disabled"
        }
        val since = missingSince ?: now.also { missingSince = it }
        return if (now - since >= GRACE_MS) "stalled" else "reconnecting"
    }

    fun stale(healthy: Boolean, now: Long): Boolean {
        if (healthy) {
            failedSince = null
            return false
        }
        val since = failedSince ?: now.also { failedSince = it }
        return now - since >= GRACE_MS
    }

    companion object {
        const val GRACE_MS = 8000L

        // Never infer a relay address or reuse a LAN credential. An unbound owner can
        // maintain only an explicitly enabled relay, only while the UI is visible.
        fun standby(foreground: Boolean, authorized: Boolean, resume: Boolean, relay: Boolean) =
            foreground && authorized && resume && relay

        fun routes(entries: List<TrustedComputer>, bound: Boolean): List<TrustedComputer> =
            entries.filter { it.pairing.resumeAllowed && (bound || EndpointPolicy.isRelay(it.pairing.endpoint)) }
                .sortedByDescending { EndpointPolicy.isRelay(it.pairing.endpoint) }

        fun deadline(relay: Boolean, usb: Boolean) = if (relay || usb) 12000L else 6000L

        fun delay(relay: Boolean, attempt: Int) =
            ReconnectPolicy.delayMillis(attempt).coerceAtMost(if (relay) 8000L else 30000L)
    }
}
