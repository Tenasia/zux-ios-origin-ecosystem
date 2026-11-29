package com.tenasia.orbit.net

import android.os.SystemClock
import android.util.Log
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.merge
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import orbit.protocol.Message
import orbit.protocol.PairingUri
import orbit.protocol.toHex
import java.net.InetAddress
import java.util.concurrent.ConcurrentHashMap

enum class Link { Searching, Connecting, Online, Waiting, Stopped }

data class MacStatus(val mac: PairedMac, val link: Link, val detail: String = "")

sealed interface PairResult {
    data class Ok(val mac: PairedMac) : PairResult
    data class Failed(val reason: String) : PairResult
}

/** Owns the control connection to each paired Mac (PROTOCOL.md "Reconnecting"). The Mac listens; we browse, connect and reconnect. */
class Hub(
    private val identity: Identity,
    private val store: PairedStore,
    private val discovery: Discovery,
    private val hello: Message.Hello,
    private val scope: CoroutineScope,
) {
    private val _status = MutableStateFlow<Map<String, MacStatus>>(emptyMap())
    val status: StateFlow<Map<String, MacStatus>> = _status
    val peers get() = discovery.peers
    private val jobs = HashMap<String, Job>()
    private val conns = ConcurrentHashMap<String, PeerConnection>()
    private val kicks = MutableSharedFlow<Unit>(extraBufferCapacity = 1)

    /** One-line state for the notification. */
    fun summary(all: Collection<MacStatus> = _status.value.values): String = when {
        all.isEmpty() -> "Not paired. Open Orbit to pair a Mac"
        all.any { it.link == Link.Online } -> "Connected to ${all.first { it.link == Link.Online }.mac.name}"
        all.all { it.link == Link.Stopped } -> all.first().detail.ifEmpty { "Stopped" }
        else -> "Searching for ${all.first().mac.name}"
    }

    @Synchronized fun start() {
        discovery.start()
        store.all().forEach { superviseMac(it.id) }
    }

    @Synchronized fun stop() {
        jobs.values.forEach { it.cancel() }; jobs.clear()
        discovery.stop()
        _status.value = emptyMap()
    }

    /** The default network changed: reconnect now instead of waiting out the backoff. */
    fun networkChanged() { kicks.tryEmit(Unit) }

    @Synchronized private fun superviseMac(id: String) {
        if (jobs[id]?.isActive == true) return
        jobs[id] = scope.launch { supervise(id) }
    }

    private fun set(mac: PairedMac, link: Link, detail: String = "") {
        _status.update { it + (mac.id to MacStatus(mac, link, detail)) }
        Log.i(TAG, "${mac.name}: $link $detail".trim())
    }

    private suspend fun supervise(id: String) {
        val controller = ReconnectController()
        while (true) {
            val mac = store.get(id) ?: run { _status.update { it - id }; return }
            set(mac, Link.Searching)
            val peer = discovery.peers.map { l -> l.firstOrNull { it.id == id } }.first { it != null }!!
            set(mac, Link.Connecting)
            var onlineAt = 0L
            val (reason, detail) = attempt(mac, peer) { onlineAt = SystemClock.elapsedRealtime(); set(mac, Link.Online) }
            val onlineSec = if (onlineAt == 0L) 0.0 else (SystemClock.elapsedRealtime() - onlineAt) / 1000.0
            val present = discovery.peers.value.any { it.id == id }
            when (val d = controller.onAttemptEnded(onlineSec, reason, present)) {
                is Decision.Stop -> {
                    if (d.reason == EndReason.Unpaired) store.remove(id)
                    set(mac, Link.Stopped, if (d.reason == EndReason.PinMismatch) "Certificate mismatch. Unpair and pair again" else "Unpaired by Mac")
                    return
                }
                is Decision.Retry -> {
                    set(mac, Link.Waiting, "$detail; retry in %.1f s".format(d.delaySec))
                    val presence = discovery.peers.map { l -> l.any { it.id == id } }.distinctUntilChanged().map { controller.onPresence(it) }
                    withTimeoutOrNull((d.delaySec * 1000).toLong()) { merge(presence, kicks.map { true }).first { it } }
                }
            }
        }
    }

    /** One connect + run cycle. Returns why it ended. The port is resolved fresh each time, never cached. */
    private suspend fun attempt(mac: PairedMac, seen: Peer, onOnline: () -> Unit): Pair<EndReason, String> {
        val peer = discovery.resolveFresh(seen.serviceName) ?: return EndReason.ConnectFailed to "resolve failed"
        val link = try {
            withContext(Dispatchers.IO) { Tls.connect(identity, peer.host, peer.port, { it.toHex() == mac.fingerprint }) }
        } catch (e: PinMismatchException) {
            return EndReason.PinMismatch to e.message.orEmpty()
        } catch (e: CancellationException) { throw e
        } catch (e: Exception) { return EndReason.ConnectFailed to "connect: ${e.message}" }
        val conn = PeerConnection(link)
        conns[mac.id] = conn
        var unpaired = false
        try {
            val why = conn.run(listOf(hello)) { m ->
                when {
                    m is Message.Hello -> if (m.id == mac.id) onOnline()
                    m is Message.Unpair || (m is Message.Error && m.code == "not_paired") -> { unpaired = true; conn.close() }
                }
            }
            return (if (unpaired) EndReason.Unpaired else EndReason.Closed) to why
        } finally { conns.remove(mac.id, conn) }
    }

    /** Pairs with a peer found by discovery: accept any certificate for this one connection, the code's HMAC binds both fingerprints. */
    suspend fun pair(peer: Peer, code: String): PairResult = pairAt(peer.host, peer.port, code, null)

    /** Pairs from a scanned QR: the TLS certificate must be the one the QR names. */
    suspend fun pair(uri: PairingUri): PairResult = pairAt(withContext(Dispatchers.IO) { InetAddress.getByName(uri.host) }, uri.port, uri.code, uri)

    internal suspend fun pairAt(host: InetAddress, port: Int, code: String, uri: PairingUri?): PairResult {
        val link = try {
            withContext(Dispatchers.IO) { Tls.connect(identity, host, port, { uri == null || qrFingerprintMatches(uri, it) }) }
        } catch (e: PinMismatchException) { return PairResult.Failed("Certificate does not match the QR code")
        } catch (e: CancellationException) { throw e
        } catch (e: Exception) { return PairResult.Failed("Cannot connect: ${e.message}") }
        val handshake = PairingHandshake(code, identity.fingerprint, link.peerFp, uri)
        val conn = PeerConnection(link)
        var outcome: PairOutcome = PairOutcome.Pending
        val ended = withTimeoutOrNull(15_000) {
            conn.run(listOf(hello, handshake.proof())) { m ->
                if (outcome == PairOutcome.Pending) { outcome = handshake.onMessage(m); if (outcome != PairOutcome.Pending) conn.close() }
            }
        }
        conn.close()
        return when (val o = outcome) {
            is PairOutcome.Paired -> {
                store.upsert(o.mac)
                Log.i(TAG, "paired with ${o.mac.name} (${o.mac.id})")
                superviseMac(o.mac.id)
                PairResult.Ok(o.mac)
            }
            is PairOutcome.Failed -> PairResult.Failed(o.reason)
            PairOutcome.Pending -> PairResult.Failed(if (ended == null) "Timed out" else "Closed before pairing finished: $ended")
        }
    }

    /** Tells the Mac if we are online, forgets it, and stops reconnecting. */
    fun unpair(id: String) {
        conns[id]?.send(Message.Unpair)
        store.remove(id)
        _status.update { it - id }
        scope.launch { delay(200); jobs.remove(id)?.cancel() } // let the unpair frame flush before the connection drops
    }

    private companion object { const val TAG = "Orbit" }
}
