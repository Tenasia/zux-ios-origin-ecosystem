package com.tenasia.orbit.net

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.util.Log
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.update
import orbit.protocol.DeviceKind
import java.net.InetAddress
import java.net.ServerSocket
import kotlin.coroutines.resume
import kotlinx.coroutines.suspendCancellableCoroutine

const val ORBIT_SERVICE_TYPE = "_orbit._tcp."

/** What we advertise (PROTOCOL.md §1). `fp` is the first 16 hex chars of the cert SHA-256. */
data class DeviceInfo(val id: String, val name: String, val kind: DeviceKind, val fingerprintHex: String)

/** A resolved `_orbit._tcp` peer. The port is only as fresh as the last resolve; connect paths re-resolve first. */
data class Peer(val serviceName: String, val id: String, val name: String, val kind: DeviceKind, val fingerprintPrefix: String, val host: InetAddress, val port: Int)

/** NsdManager browse (continuous) + advertise. Own advertisement is filtered out by `id`. */
@Suppress("DEPRECATION") // resolveService is deprecated on API 34+ but works on 29..36; the replacement needs API 34
class Discovery(context: Context, private val own: DeviceInfo) {
    private val nsd = context.getSystemService(Context.NSD_SERVICE) as NsdManager
    private val _peers = MutableStateFlow<List<Peer>>(emptyList())
    val peers: StateFlow<List<Peer>> = _peers
    private val resolveQueue = ArrayDeque<Pair<String, (Peer?) -> Unit>>() // serviceName to callback; NSD resolves one at a time
    private var resolving = false
    private var registration: NsdManager.RegistrationListener? = null
    private var browse: NsdManager.DiscoveryListener? = null
    // shortcut: NSD needs a port to advertise but we never accept connections; reserving one is enough. Revisit if the Mac should dial us.
    private var reserved: ServerSocket? = null

    @Synchronized fun start() {
        if (browse != null) return
        reserved = ServerSocket(0)
        val info = NsdServiceInfo().apply {
            serviceName = own.name; serviceType = ORBIT_SERVICE_TYPE; port = reserved!!.localPort
            setAttribute("id", own.id); setAttribute("name", own.name); setAttribute("kind", own.kind.wire)
            setAttribute("v", "1"); setAttribute("fp", own.fingerprintHex.take(16))
        }
        registration = object : NsdManager.RegistrationListener {
            override fun onServiceRegistered(i: NsdServiceInfo) { Log.i(TAG, "advertising as ${i.serviceName}") }
            override fun onRegistrationFailed(i: NsdServiceInfo, code: Int) { Log.w(TAG, "advertise failed $code") }
            override fun onServiceUnregistered(i: NsdServiceInfo) {}
            override fun onUnregistrationFailed(i: NsdServiceInfo, code: Int) {}
        }.also { nsd.registerService(info, NsdManager.PROTOCOL_DNS_SD, it) }
        browse = object : NsdManager.DiscoveryListener {
            override fun onDiscoveryStarted(t: String) { Log.i(TAG, "browsing $t") }
            override fun onStartDiscoveryFailed(t: String, code: Int) { Log.w(TAG, "browse failed $code") }
            override fun onStopDiscoveryFailed(t: String, code: Int) {}
            override fun onDiscoveryStopped(t: String) {}
            override fun onServiceFound(i: NsdServiceInfo) {
                Log.i(TAG, "found ${i.serviceName}")
                enqueue(i.serviceName) { p -> if (p != null) _peers.update { l -> l.filter { it.serviceName != p.serviceName } + p } }
            }
            override fun onServiceLost(i: NsdServiceInfo) {
                Log.i(TAG, "lost ${i.serviceName}")
                _peers.update { l -> l.filter { it.serviceName != i.serviceName } }
            }
        }.also { nsd.discoverServices(ORBIT_SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, it) }
    }

    @Synchronized fun stop() {
        registration?.let { runCatching { nsd.unregisterService(it) } }; registration = null
        browse?.let { runCatching { nsd.stopServiceDiscovery(it) } }; browse = null
        reserved?.close(); reserved = null
        _peers.value = emptyList()
    }

    /** Resolves the service again right now, so the port is never taken from a cache. Null if it fails or is not an Orbit peer. */
    suspend fun resolveFresh(serviceName: String): Peer? = suspendCancellableCoroutine { c -> enqueue(serviceName) { c.resume(it) } }

    private fun enqueue(serviceName: String, done: (Peer?) -> Unit) {
        synchronized(resolveQueue) { resolveQueue.addLast(serviceName to done) }
        pump()
    }

    private fun pump() {
        val next = synchronized(resolveQueue) {
            if (resolving) return
            resolveQueue.removeFirstOrNull()?.also { resolving = true } ?: return
        }
        val (name, done) = next
        val finish = { p: Peer? -> synchronized(resolveQueue) { resolving = false }; done(p); pump() }
        val query = NsdServiceInfo().apply { serviceName = name; serviceType = ORBIT_SERVICE_TYPE }
        try {
            nsd.resolveService(query, object : NsdManager.ResolveListener {
                override fun onResolveFailed(i: NsdServiceInfo, code: Int) { Log.w(TAG, "resolve ${i.serviceName} failed $code"); finish(null) }
                override fun onServiceResolved(i: NsdServiceInfo) = finish(toPeer(i))
            })
        } catch (e: Exception) { Log.w(TAG, "resolve threw ${e.message}"); finish(null) }
    }

    private fun toPeer(i: NsdServiceInfo): Peer? {
        fun txt(k: String) = i.attributes[k]?.toString(Charsets.UTF_8)
        val id = txt("id") ?: return null
        if (id == own.id) return null
        val kind = txt("kind")?.let { k -> DeviceKind.entries.firstOrNull { it.wire == k } } ?: return null
        val host = i.host ?: return null
        return Peer(i.serviceName, id, txt("name") ?: i.serviceName, kind, txt("fp") ?: "", host, i.port)
    }

    private companion object { const val TAG = "Orbit" }
}
