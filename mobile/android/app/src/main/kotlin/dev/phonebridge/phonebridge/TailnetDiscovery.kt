package dev.phonebridge.phonebridge

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import okhttp3.Call
import okhttp3.Callback
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import java.io.IOException
import java.net.URI
import java.security.SecureRandom
import java.util.concurrent.TimeUnit

object TailnetDiscovery {
    fun vpn(context: Context?): Network? {
        val manager = context?.getSystemService(ConnectivityManager::class.java) ?: return null
        return manager.activeNetwork?.takeIf {
            manager.getNetworkCapabilities(it)?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true
        }
    }

    /** Learn over the existing pairing, then challenge the exact candidate on the active VPN. */
    fun challenge(client: OkHttpClient, endpoint: String, pairing: TrustedPairing, learn: Boolean,
                  network: Network?, complete: (String?) -> Unit): Call? {
        if (!pairing.allowInsecureLocal || (!learn && (network == null || !TailnetEndpoint.isValid(endpoint)))) {
            complete(null); return null
        }
        val uri = URI(endpoint)
        if (uri.scheme != "ws" || !EndpointPolicy.isPrivateLiteral(uri.host)) { complete(null); return null }
        val nonce = ByteArray(16).also { SecureRandom().nextBytes(it) }.joinToString("") { "%02x".format(it) }
        val path = if (learn) "/tailscale-discovery" else "/discovery"
        val query = "identity=${ComputerDiscoveryProtocol.identity(pairing.token)}&nonce=$nonce"
        val url = URI("http", null, uri.host, uri.port, path, query, null).toASCIIString()
        val probe = client.newBuilder().apply { network?.let { socketFactory(it.socketFactory) } }
            .callTimeout(4, TimeUnit.SECONDS).build()
        return probe.newCall(Request.Builder().url(url).build()).also { call ->
            call.enqueue(object : Callback {
                override fun onFailure(call: Call, e: IOException) = complete(null)
                override fun onResponse(call: Call, response: Response) {
                    val verified = runCatching { response.use {
                        if (!it.isSuccessful) return@use null
                        val body = it.peekBody(4097)
                        if (body.contentLength() > 4096) return@use null
                        ComputerDiscoveryProtocol.verify(body.string(), pairing, nonce)
                            ?.takeIf { result -> TailnetEndpoint.isValid(result) && (learn || result == endpoint) }
                    } }.getOrNull()
                    complete(verified)
                }
            })
        }
    }
}
