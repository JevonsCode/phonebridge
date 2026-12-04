package dev.phonebridge.phonebridge

import java.net.URI

object TailnetEndpoint {
    fun isValid(endpoint: String): Boolean = runCatching {
        val uri = URI(endpoint)
        val host = uri.host ?: return false
        val octets = host.split('.')
        EndpointPolicy.validate(endpoint, true) == endpoint && uri.scheme == "ws" &&
            uri.port in 1..65535 && octets.size == 4 && octets[0] == "100" && octets[1].toInt() in 64..127
    }.getOrDefault(false)
}
