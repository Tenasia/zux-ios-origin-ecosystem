package com.tenasia.orbit.media

import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.view.Surface
import android.media.MediaFormat
import android.media.projection.MediaProjection
import android.os.Build
import android.os.Bundle
import android.util.Log
import com.tenasia.orbit.net.Identity
import com.tenasia.orbit.net.PairedMac
import com.tenasia.orbit.net.PeerConnection
import com.tenasia.orbit.net.Tls
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.isActive
import orbit.protocol.AnnexB
import orbit.protocol.Message
import orbit.protocol.ScreenFrame
import orbit.protocol.ScreenFrameType
import orbit.protocol.ScreenFraming
import orbit.protocol.toHex
import java.io.IOException
import java.io.OutputStream
import java.nio.ByteBuffer
import java.util.concurrent.atomic.AtomicReference

internal data class ScreenProfile(val size: CaptureSize, val fps: Int) {
    val bitrate = (size.width * size.height * fps / 18).coerceIn(700_000, 4_800_000)
}

private data class StartedEncoder(val profile: ScreenProfile, val codec: MediaCodec, val surface: Surface)

internal fun screenProfiles(size: CaptureSize): List<ScreenProfile> = listOf(
    ScreenProfile(size.forEncoder(1600), 60),
    ScreenProfile(size.forEncoder(1280), 60),
    ScreenProfile(size.forEncoder(1920), 30),
    ScreenProfile(size.forEncoder(1280), 30),
).distinct()

/** Resizes and reattaches the same virtual display. Android 14+ allows one display creation per projection. */
internal suspend fun sendProjectedScreen(
    projection: MediaProjection,
    identity: Identity,
    peer: PairedMac,
    connection: PeerConnection,
    requestedSize: AtomicReference<CaptureSize>,
    activeExchange: AtomicReference<MediaExchange?>,
    allowControl: Boolean,
    shouldNotify: () -> Boolean,
) = coroutineScope {
    var display: VirtualDisplay? = null
    try {
        while (isActive) {
            val requested = requestedSize.get()
            val exchange = MediaExchange(CaptureMode.SCREEN, connection)
            activeExchange.set(exchange)
            var codec: MediaCodec? = null
            var surface: android.view.Surface? = null
            try {
                val started = startScreenEncoder(requested)
                codec = started.codec
                surface = started.surface
                val profile = started.profile
                val size = profile.size
                exchange.offer(Message.ScreenOffer(exchange.sid, "h264", size.width, size.height, profile.fps))
                val reply = exchange.answer() as Message.ScreenAccept
                require(reply.port in 1..65535) { "Invalid screen port from the Mac" }
                if (requestedSize.get() != requested) continue
                val socket = Tls.connect(identity, connection.remoteHost, reply.port, { it.toHex() == peer.fingerprint }).socket
                exchange.socket.set(socket)
                currentCoroutineContext().ensureActive()
                socket.sendBufferSize = 32 * 1024
                val input = started.surface
                if (display == null) {
                    display = projection.createVirtualDisplay(
                        "Orbit screen", size.width, size.height, size.densityDpi,
                        DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR, input, null, null,
                    ) ?: throw IOException("Android could not create the screen display")
                } else {
                    display.resize(size.width, size.height, size.densityDpi)
                    display.surface = input
                }
                Log.i("OrbitMedia", "Sharing H.264 screen ${size.width}x${size.height} at up to ${profile.fps} fps")
                if (allowControl && OrbitControlService.available) {
                    exchange.controlReady.set(true)
                    exchange.offer(Message.ScreenControl(exchange.sid, true))
                }
                writeLatestVideo(started.codec, socket.getOutputStream(), exchange, profile, requested, requestedSize)
            } finally {
                if (exchange.controlReady.getAndSet(false)) exchange.offer(Message.ScreenControl(exchange.sid, false))
                runCatching { display?.surface = null }
                exchange.closeTransport()
                if (shouldNotify()) exchange.notifyStop()
                activeExchange.compareAndSet(exchange, null)
                if (codec != null) {
                    runCatching { codec.stop() }
                    codec.release()
                }
                surface?.release()
            }
        }
    } finally {
        display?.release()
    }
}

private fun startScreenEncoder(size: CaptureSize): StartedEncoder {
    val mime = MediaFormat.MIMETYPE_VIDEO_AVC
    val encoders = MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos.filter { info ->
        info.isEncoder && !info.isAlias && info.supportedTypes.any { it.equals(mime, ignoreCase = true) }
    }.sortedByDescending { it.isHardwareAccelerated }
    var failure: Exception? = null
    for (info in encoders) {
        val capability = info.getCapabilitiesForType(mime)
        val video = capability.videoCapabilities
        for (candidate in screenProfiles(size)) {
            val w = candidate.size.width / video.widthAlignment * video.widthAlignment
            val h = candidate.size.height / video.heightAlignment * video.heightAlignment
            val profile = candidate.copy(size = candidate.size.copy(width = w, height = h))
            if (!video.areSizeAndRateSupported(w, h, profile.fps.toDouble()) ||
                MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface !in capability.colorFormats) continue
            val format = MediaFormat.createVideoFormat(mime, w, h).apply {
                setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
                setInteger(MediaFormat.KEY_BIT_RATE, video.bitrateRange.clamp(profile.bitrate))
                setInteger(MediaFormat.KEY_FRAME_RATE, profile.fps)
                setFloat(MediaFormat.KEY_OPERATING_RATE, profile.fps.toFloat())
                setInteger(MediaFormat.KEY_PRIORITY, 0)
                setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1)
                setInteger(MediaFormat.KEY_MAX_B_FRAMES, 0)
                setLong(MediaFormat.KEY_REPEAT_PREVIOUS_FRAME_AFTER, 1_000_000L / profile.fps)
                setFloat(MediaFormat.KEY_MAX_FPS_TO_ENCODER, profile.fps.toFloat())
                if (capability.encoderCapabilities.isBitrateModeSupported(MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_CBR)) {
                    setInteger(MediaFormat.KEY_BITRATE_MODE, MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_CBR)
                }
                if (Build.VERSION.SDK_INT >= 30) setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
            }
            var codec: MediaCodec? = null
            var surface: Surface? = null
            try {
                codec = MediaCodec.createByCodecName(info.name)
                codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
                surface = codec.createInputSurface()
                codec.start()
                return StartedEncoder(profile, codec, surface)
            } catch (e: Exception) {
                failure = e
                runCatching { codec?.release() }
                surface?.release()
            }
        }
    }
    throw IOException("Android could not start a compatible H.264 encoder", failure)
}

/** Reduce bitrate after sustained queue pressure, then recover slowly after a clean interval. */
internal class ScreenBitrate(private val ceiling: Int) {
    var current = ceiling
        private set
    private var lastPressure = 0L
    private var lastUpdate = 0L
    private var pressure = 0

    fun update(now: Long, crowded: Boolean): Int? {
        if (crowded) {
            if (now - lastPressure > 1_500) pressure = 0
            lastPressure = now
            ++pressure
            if (pressure >= 2 && now - lastUpdate >= 1000) {
                pressure = 0
                return change(now, maxOf(ceiling / 4, current * 3 / 4))
            }
        } else if (now - maxOf(lastPressure, lastUpdate) >= 7000 && current < ceiling) {
            return change(now, minOf(ceiling, current + ceiling / 10))
        }
        return null
    }

    private fun change(now: Long, next: Int): Int? {
        if (next == current) return null
        current = next
        lastUpdate = now
        return next
    }
}

private suspend fun writeLatestVideo(
    encoder: MediaCodec,
    output: OutputStream,
    exchange: MediaExchange,
    profile: ScreenProfile,
    requested: CaptureSize,
    requestedSize: AtomicReference<CaptureSize>,
) = coroutineScope {
    val pending = Channel<List<ScreenFrame>>(2)
    val writer = launch(Dispatchers.IO) {
        for (accessUnit in pending) {
            for (frame in accessUnit) writeScreen(output, frame)
        }
    }
    try {
        var awaitingKeyframe = true
        val bitrate = ScreenBitrate(profile.bitrate)
        drainScreenEncoder(encoder, exchange, requested, requestedSize) { accessUnit ->
            var crowded = false
            val isKeyframe = accessUnit.last().type == ScreenFrameType.KEYFRAME
            if (!awaitingKeyframe || isKeyframe) {
                if (pending.trySend(accessUnit).isSuccess) {
                    if (isKeyframe) awaitingKeyframe = false
                } else {
                    crowded = true
                    while (pending.tryReceive().isSuccess) { /* discard queued units */ }
                    awaitingKeyframe = !isKeyframe || !pending.trySend(accessUnit).isSuccess
                    if (awaitingKeyframe) exchange.requestKeyframe.set(true)
                }
                bitrate.update(android.os.SystemClock.elapsedRealtime(), crowded)?.let { target ->
                    runCatching {
                        encoder.setParameters(Bundle().apply { putInt(MediaCodec.PARAMETER_KEY_VIDEO_BITRATE, target) })
                    }.onSuccess { Log.i("OrbitMedia", "Video bitrate adjusted to $target bit/s") }
                }
            }
        }
    } finally {
        pending.cancel()
        exchange.closeTransport()
        writer.cancel()
    }
}

private suspend fun drainScreenEncoder(
    encoder: MediaCodec,
    exchange: MediaExchange,
    size: CaptureSize,
    requestedSize: AtomicReference<CaptureSize>,
    enqueue: (List<ScreenFrame>) -> Unit,
) {
    val headers = mutableMapOf<Int, ByteArray>()
    val info = MediaCodec.BufferInfo()
    var frames = 0
    val started = android.os.SystemClock.elapsedRealtime()
    try {
        while (currentCoroutineContext().isActive && requestedSize.get() == size) {
            if (exchange.requestKeyframe.getAndSet(false)) {
                runCatching { encoder.setParameters(Bundle().apply { putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0) }) }
            }
            when (val index = encoder.dequeueOutputBuffer(info, 10_000)) {
                MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                    for (key in listOf("csd-0", "csd-1")) {
                        encoder.outputFormat.getByteBuffer(key)?.let { readParameterSets(it.toBytes(), headers) }
                    }
                }
                MediaCodec.INFO_TRY_AGAIN_LATER -> Unit
                else -> if (index >= 0) {
                    val data = try {
                        encoder.getOutputBuffer(index)?.duplicate()?.apply {
                            position(info.offset)
                            limit(info.offset + info.size)
                        }?.toBytes()
                    } finally {
                        encoder.releaseOutputBuffer(index, false)
                    }
                    if (data == null || data.isEmpty()) continue
                    val nals = codecNals(data)
                    if (nals.isEmpty()) continue
                    for (nal in nals) {
                        val type = AnnexB.nalType(nal)
                        if (type == AnnexB.SPS || type == AnnexB.PPS) headers[type] = nal
                    }
                    if (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0) continue
                    val keyframe = info.flags and MediaCodec.BUFFER_FLAG_KEY_FRAME != 0
                    val pts = info.presentationTimeUs.coerceAtLeast(0L)
                    val accessUnit = buildList {
                        if (keyframe && headers.containsKey(AnnexB.SPS) && headers.containsKey(AnnexB.PPS)) {
                            add(ScreenFrame(ScreenFrameType.CONFIG, pts, AnnexB.annexB(listOf(headers.getValue(AnnexB.SPS), headers.getValue(AnnexB.PPS)))))
                        }
                        add(ScreenFrame(if (keyframe) ScreenFrameType.KEYFRAME else ScreenFrameType.FRAME, pts, AnnexB.annexB(nals)))
                    }
                    enqueue(accessUnit)
                    ++frames
                }
            }
        }
    } finally {
        val ms = (android.os.SystemClock.elapsedRealtime() - started).coerceAtLeast(1L)
        Log.i("OrbitMedia", "Screen stream ended: $frames video frames in ${ms}ms")
    }
}

internal fun codecNals(bytes: ByteArray): List<ByteArray> {
    if (bytes.isEmpty()) return emptyList()
    // Accept a well-formed AVCC sequence first. A 3-byte start code can also occur in a 4-byte AVCC length.
    val avcc = AnnexB.annexB(bytes)
    if (avcc.size == bytes.size && avcc.isNotEmpty()) return AnnexB.nalUnits(avcc)
    val annex = AnnexB.nalUnits(bytes)
    return if (annex.isNotEmpty()) annex else listOf(bytes)
}

private fun readParameterSets(bytes: ByteArray, headers: MutableMap<Int, ByteArray>) {
    for (nal in codecNals(bytes)) {
        val type = AnnexB.nalType(nal)
        if (type == AnnexB.SPS || type == AnnexB.PPS) headers[type] = nal
    }
}

private fun ByteBuffer.toBytes(): ByteArray = ByteArray(remaining()).also { duplicate().get(it) }

private fun writeScreen(output: OutputStream, frame: ScreenFrame) {
    require(frame.payload.size <= ScreenFraming.MAX_LENGTH - ScreenFraming.HEADER_LENGTH) { "Encoded screen frame is too large" }
    output.write(ScreenFraming.encode(frame))
}
