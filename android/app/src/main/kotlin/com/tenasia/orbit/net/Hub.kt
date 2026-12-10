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
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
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
    private val pairing = Mutex()
    private val kicks = MutableSharedFlow<Unit>(extraBufferCapacity = 1)
    /** Receives every message the hub does not handle itself (files, drops). Called on an IO thread: must not block. */
    @Volatile var messageHandler: ((PairedMac, PeerConnection, Message) -> Unit)? = null
    @Volatile var closeHandler: ((PeerConnection) -> Unit)? = null
    fun connection(id: String): PeerConnection? = conns[id]
    fun peerName(id: String): String? = store.get(id)?.name
    fun hasPairedMac(): Boolean = store.all().isNotEmpty()
    fun pinnedFingerprint(id: String): String? = store.get(id)?.fingerprint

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

    @Synchronized private fun refreshSupervisor(id: String) {
        if (_status.value[id]?.link != Link.Online) jobs.remove(id)?.cancel()
        superviseMac(id)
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
            val cached = mac.endpoint
            val seen = discovery.peers.value.firstOrNull { it.id == id }
                ?: if (cached == null) discovery.peers.map { peers -> peers.firstOrNull { it.id == id } }.first { it != null } else null
            set(mac, Link.Connecting)
            var onlineAt = 0L
            val (reason, detail) = attempt(mac, seen) { model ->
                onlineAt = SystemClock.elapsedRealtime()
                store.updateModel(mac.id, model)
                store.get(mac.id)?.let { set(it, Link.Online) }
            }
            val onlineSec = if (onlineAt == 0L) 0.0 else (SystemClock.elapsedRealtime() - onlineAt) / 1000.0
            val present = discovery.peers.value.any { it.id == id }
            when (val d = controller.onAttemptEnded(onlineSec, reason, present)) {
                is Decision.Stop -> {
                    if (d.reason == EndReason.Unpaired) {
                        store.remove(id)
                        _status.update { it - id }
                    } else {
                        set(mac, Link.Stopped, "Certificate mismatch. Unpair and pair again")
                    }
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

    /** Try the address received directly from the Mac before a Bonjour record that may outlive a network switch. */
    private suspend fun attempt(mac: PairedMac, seen: Peer?, onOnline: (String?) -> Unit): Pair<EndReason, String> {
        val cached = mac.endpoint
        val cachedResult = cached?.let { endpoint ->
            try {
                Result.success(connectPinned(mac, InetAddress.getByName(endpoint.host), endpoint.port, if (seen == null) 10_000 else 2_500))
            } catch (e: CancellationException) { throw e }
            catch (e: Exception) { Result.failure(e) }
        }
        val link = cachedResult?.getOrNull() ?: run {
            val fresh = seen?.let { discovery.resolveFresh(it.serviceName) }
            val failure = cachedResult?.exceptionOrNull()
            if (fresh == null) return EndReason.ConnectFailed to (failure?.message ?: "resolve failed")
            // A cached IP may have been reassigned. Only a mismatch at the freshly resolved address stops reconnecting.
            if (cached != null && fresh.host.hostAddress == cached.host && fresh.port == cached.port && failure !is PinMismatchException) {
                return EndReason.ConnectFailed to (failure?.message ?: "connect failed")
            }
            try {
                connectPinned(mac, fresh.host, fresh.port)
            } catch (e: PinMismatchException) { return EndReason.PinMismatch to e.message.orEmpty() }
            catch (e: CancellationException) { throw e }
            catch (e: Exception) { return EndReason.ConnectFailed to "connect: ${e.message}" }
        }
        val conn = PeerConnection(link)
        conns[mac.id] = conn
        var unpaired = false
        var online = false
        try {
            val why = conn.run(listOf(hello)) { m ->
                when {
                    m is Message.Hello -> if (m.id == mac.id) {
                        conn.capabilities = m.caps
                        online = true
                        onOnline(m.model)
                    }
                    m is Message.Unpair || (m is Message.Error && m.code == "not_paired") -> { unpaired = true; conn.close() }
                    else -> if (online) messageHandler?.invoke(mac, conn, m)
                }
            }
            return (if (unpaired) EndReason.Unpaired else EndReason.Closed) to why
        } finally {
            conns.remove(mac.id, conn)
            closeHandler?.invoke(conn)
        }
    }

    private suspend fun connectPinned(mac: PairedMac, host: InetAddress, port: Int, timeoutMs: Int = 10_000) =
        withContext(Dispatchers.IO) { Tls.connect(identity, host, port, { it.toHex() == mac.fingerprint }, timeoutMs) }

    /** Pairs with a peer found by discovery: accept any certificate for this one connection, the code's HMAC binds both fingerprints. */
    suspend fun pair(peer: Peer, code: String): PairResult = pairAt(peer.host, peer.port, code, null)

    /** Pairs from a scanned QR: the TLS certificate must be the one the QR names. */
    suspend fun pair(uri: PairingUri): PairResult = pairAt(withContext(Dispatchers.IO) { InetAddress.getByName(uri.host) }, uri.port, uri.code, uri)

    suspend fun pairNearby(uri: PairingUri): PairResult = pairAt(
        withContext(Dispatchers.IO) { InetAddress.getByName(uri.host) }, uri.port, uri.code, uri, PairedEndpoint(uri.host, uri.port),
    )

    internal suspend fun pairAt(
        host: InetAddress, port: Int, code: String, uri: PairingUri?, endpoint: PairedEndpoint? = null,
    ): PairResult = pairing.withLock {
        if (store.all().isNotEmpty()) return@withLock PairResult.Failed("Unpair your current Mac before pairing another.")
        val link = try {
            withContext(Dispatchers.IO) { Tls.connect(identity, host, port, { uri == null || qrFingerprintMatches(uri, it) }) }
        } catch (e: PinMismatchException) { return@withLock PairResult.Failed("Certificate does not match the selected Mac")
        } catch (e: CancellationException) { throw e
        } catch (e: Exception) { return@withLock PairResult.Failed("Cannot connect: ${e.message}") }
        val handshake = PairingHandshake(code, identity.fingerprint, link.peerFp, uri)
        val conn = PeerConnection(link)
        var outcome: PairOutcome = PairOutcome.Pending
        val ended = withTimeoutOrNull(15_000) {
            conn.run(listOf(hello, handshake.proof())) { m ->
                if (outcome == PairOutcome.Pending) { outcome = handshake.onMessage(m); if (outcome != PairOutcome.Pending) conn.close() }
            }
        }
        conn.close()
        when (val o = outcome) {
            is PairOutcome.Paired -> {
                val old = store.get(o.mac.id)
                // Cache the authenticated address so the first connection can succeed before discovery catches up.
                val verifiedEndpoint = endpoint ?: PairedEndpoint(uri?.host ?: host.hostAddress, port)
                val paired = o.mac.copy(endpoint = verifiedEndpoint)
                store.upsert(paired)
                Log.i(TAG, "paired with ${paired.name} (${paired.id})")
                if (old?.endpoint != verifiedEndpoint) refreshSupervisor(paired.id)
                else superviseMac(paired.id)
                PairResult.Ok(paired)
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
