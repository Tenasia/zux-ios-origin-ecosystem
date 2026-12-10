package com.tenasia.orbit.media

import android.content.Context
import android.media.projection.MediaProjection
import android.os.Handler
import android.os.Looper
import android.util.Log
import com.tenasia.orbit.net.Hub
import com.tenasia.orbit.net.Identity
import com.tenasia.orbit.net.Link
import com.tenasia.orbit.net.PairedMac
import com.tenasia.orbit.net.PeerConnection
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import orbit.protocol.Message
import java.io.IOException
import java.net.Socket
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

enum class CaptureMode { AUDIO, SCREEN }

data class CaptureSize(val width: Int, val height: Int, val densityDpi: Int) {
    fun forEncoder(longEdge: Int = 1920): CaptureSize {
        val scale = minOf(1.0, longEdge.toDouble() / maxOf(width, height).coerceAtLeast(1))
        return copy(
            width = ((width * scale).toInt() and -2).coerceAtLeast(16),
            height = ((height * scale).toInt() and -2).coerceAtLeast(16),
        )
    }
}

data class MediaState(
    val capture: CaptureMode? = null,
    val captureMac: String? = null,
    val playingMac: String? = null,
    val error: String? = null,
)

internal class MediaExchange(val mode: CaptureMode, val connection: PeerConnection) {
    val sid = UUID.randomUUID().toString()
    val accept = CompletableDeferred<Message>()
    val requestKeyframe = AtomicBoolean(true)
    val controlReady = AtomicBoolean(false)
    val socket = AtomicReference<Socket?>()

    fun offer(message: Message) = connection.send(message)
    suspend fun answer(): Message =
        withTimeoutOrNull(15_000) { accept.await() } ?: throw IOException("The Mac did not answer")

    fun notifyStop() {
        val message = if (mode == CaptureMode.AUDIO) Message.AudioStop(sid) else Message.ScreenStop(sid)
        connection.send(message)
    }

    fun closeTransport() { runCatching { socket.getAndSet(null)?.close() } }
}

/** Lifecycle and incoming control messages are serialized on the main thread. Media I/O stays off it. */
class MediaStreams(private val context: Context, private val hub: Hub, private val identity: Identity, private val scope: CoroutineScope) {
    private val current = MutableStateFlow(MediaState())
    val state: StateFlow<MediaState> = current

    private class Capture(
        val projection: MediaProjection,
        val mode: CaptureMode,
        val peer: PairedMac,
        val connection: PeerConnection,
        initialSize: CaptureSize,
        val control: Boolean,
        val ended: () -> Unit,
    ) {
        val size = AtomicReference(initialSize)
        val exchange = AtomicReference<MediaExchange?>(null)
        lateinit var callback: MediaProjection.Callback
        var job: Job? = null
        @Volatile var notifyRemote = true
    }

    private class Playback(val sid: String, val connection: PeerConnection) {
        var job: Job? = null
    }

    private var capture: Capture? = null
    private var playback: Playback? = null
    private var debugPlayback: Pair<String, PlaybackProbe>? = null

    internal fun configureDebugPlayback(macId: String, probe: PlaybackProbe) { debugPlayback = macId to probe }

    internal fun isCapturingAudioTo(macId: String): Boolean =
        capture?.let { it.mode == CaptureMode.AUDIO && it.peer.id == macId } == true

    fun startCapture(projection: MediaProjection, mode: CaptureMode, macId: String, initial: CaptureSize, control: Boolean, ended: () -> Unit) {
        val available = hub.status.value[macId]?.takeIf { it.link == Link.Online }
        val connection = hub.connection(macId)
        val requiredCapability = if (mode == CaptureMode.SCREEN) "screen_rx" else "audio_rx"
        if (available == null || connection == null || requiredCapability !in connection.capabilities) {
            projection.stop()
            current.value = current.value.copy(error = "The selected Mac is offline or cannot receive this stream")
            ended()
            return
        }

        stopCapture()
        val active = Capture(projection, mode, available.mac, connection, initial,
            control && mode == CaptureMode.SCREEN && OrbitControlService.available && "screen_control_rx" in connection.capabilities, ended)
        active.callback = object : MediaProjection.Callback() {
            override fun onStop() {
                if (capture === active) stopCapture("Android ended the capture")
            }
            override fun onCapturedContentResize(width: Int, height: Int) {
                if (width > 0 && height > 0) active.size.set(initial.copy(width = width, height = height))
            }
        }
        projection.registerCallback(active.callback, Handler(Looper.getMainLooper()))
        capture = active
        current.value = current.value.copy(capture = mode, captureMac = available.mac.name, error = null)
        active.job = scope.launch(Dispatchers.Main) {
            try {
                withContext(Dispatchers.IO) {
                    when (mode) {
                        CaptureMode.AUDIO -> {
                            val exchange = MediaExchange(mode, connection)
                            active.exchange.set(exchange)
                            try { sendCapturedAudio(projection, exchange) }
                            finally {
                                if (active.notifyRemote) exchange.notifyStop()
                                active.exchange.compareAndSet(exchange, null)
                            }
                        }
                        CaptureMode.SCREEN -> sendProjectedScreen(projection, identity, active.peer, connection, active.size, active.exchange, active.control) { active.notifyRemote }
                    }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                if (capture === active) stopCapture(e.message ?: "Could not share with the Mac")
            } finally {
                if (capture === active) stopCapture()
            }
        }
    }

    fun stopCapture(error: String? = null, notifyRemote: Boolean = true) {
        val active = capture ?: return
        capture = null
        active.notifyRemote = notifyRemote
        active.job?.cancel()
        active.exchange.get()?.let { exchange -> scope.launch(Dispatchers.IO) { exchange.closeTransport() } }
        active.projection.unregisterCallback(active.callback)
        runCatching { active.projection.stop() }
        current.value = current.value.copy(capture = null, captureMac = null, error = error)
        active.ended()
    }

    fun controlUnavailable() {
        capture?.exchange?.get()?.let {
            if (it.controlReady.getAndSet(false)) it.connection.send(Message.ScreenControl(it.sid, false))
        }
    }

    fun displayChanged(size: CaptureSize) { capture?.size?.set(size) }

    fun reportError(error: String) { current.value = current.value.copy(error = error) }

    fun stopPlayback() { endPlayback(notify = true) }

    private fun endPlayback(notify: Boolean, error: String? = null) {
        val active = playback ?: return
        playback = null
        if (notify) active.connection.send(Message.AudioStop(active.sid))
        active.job?.cancel()
        current.value = current.value.copy(playingMac = null, error = error)
    }

    fun stopAll() {
        stopCapture()
        stopPlayback()
    }

    fun connectionClosed(connection: PeerConnection) {
        scope.launch(Dispatchers.Main) {
            if (capture?.connection === connection) stopCapture("The Mac disconnected", notifyRemote = false)
            if (playback?.connection === connection) endPlayback(notify = false, error = "The Mac disconnected")
        }
    }

    fun onMessage(mac: PairedMac, connection: PeerConnection, message: Message) {
        when (message) {
            is Message.AudioOffer, is Message.AudioAccept, is Message.AudioStop,
            is Message.ScreenOffer, is Message.ScreenAccept, is Message.ScreenStop, is Message.KeyframeReq, is Message.ScreenInput, is Message.ScreenClock -> Unit
            else -> return
        }

        scope.launch(Dispatchers.Main) {
            if (hub.connection(mac.id) !== connection) return@launch
            val exchange = capture?.takeIf { it.connection === connection }?.exchange?.get()
            when (message) {
                is Message.AudioOffer -> acceptAudio(mac, connection, message)
                is Message.AudioAccept -> if (exchange?.mode == CaptureMode.AUDIO && message.sid == exchange.sid) exchange.accept.complete(message)
                is Message.AudioStop -> {
                    if (exchange?.mode == CaptureMode.AUDIO && message.sid == exchange.sid) {
                        stopCapture("The Mac stopped audio sharing", notifyRemote = false)
                    }
                    if (playback?.let { it.connection === connection && it.sid == message.sid } == true) endPlayback(notify = false)
                }
                is Message.ScreenOffer -> connection.send(Message.ScreenStop(message.sid))
                is Message.ScreenAccept -> if (exchange?.mode == CaptureMode.SCREEN && message.sid == exchange.sid) exchange.accept.complete(message)
                is Message.ScreenStop -> if (exchange?.mode == CaptureMode.SCREEN && message.sid == exchange.sid) {
                    stopCapture("The Mac stopped screen sharing", notifyRemote = false)
                }
                is Message.ScreenClock -> if (exchange?.mode == CaptureMode.SCREEN && message.sid == exchange.sid && message.phoneUs == null) {
                    connection.send(message.copy(phoneUs = System.nanoTime() / 1000))
                }
                is Message.ScreenInput -> if (exchange?.sid == message.sid && exchange.controlReady.get() && capture?.control == true) {
                    OrbitControlService.deliver(message, capture?.size?.get())
                }
                is Message.KeyframeReq -> if (exchange?.mode == CaptureMode.SCREEN && message.sid == exchange.sid) exchange.requestKeyframe.set(true)
            }
        }
    }

    private fun acceptAudio(mac: PairedMac, connection: PeerConnection, offer: Message.AudioOffer) {
        if (!validAudioOffer(offer)) {
            connection.send(Message.AudioStop(offer.sid))
            return
        }
        if (playback?.let { it.connection === connection && it.sid == offer.sid } == true) return
        endPlayback(notify = true)
        val active = Playback(offer.sid, connection)
        playback = active
        current.value = current.value.copy(playingMac = mac.name, error = null)
        val probe = debugPlayback?.takeIf { it.first == mac.id }?.second
        if (probe != null) debugPlayback = null
        active.job = scope.launch(Dispatchers.Main) {
            try {
                withContext(Dispatchers.IO) { receiveMacAudio(context, connection, offer.sid, probe) }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                Log.w("OrbitMedia", "Mac audio ended: ${e.message}")
                if (playback === active) endPlayback(notify = true, error = e.message ?: "Could not play Mac audio")
            } finally {
                if (playback === active) endPlayback(notify = true)
            }
        }
    }
}
