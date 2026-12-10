package com.tenasia.orbit.media

import android.annotation.SuppressLint
import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioPlaybackCaptureConfiguration
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.projection.MediaProjection
import android.os.SystemClock
import com.tenasia.orbit.net.PeerConnection
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import orbit.protocol.AudioPacket
import orbit.protocol.AudioPacketException
import orbit.protocol.JitterBuffer
import orbit.protocol.Message
import java.io.File
import java.io.IOException
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.SocketTimeoutException
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.SecureRandom
import java.util.Base64

private const val RATE = 48_000
private const val CHANNELS = 2
private const val INTERVAL_MS = 10
private const val FORMAT = "s16le"

internal fun validAudioOffer(offer: Message.AudioOffer) =
    offer.rate == RATE && offer.ch == CHANNELS && offer.fmt == FORMAT && offer.frameMs == INTERVAL_MS

internal data class AudioEndpoint(val port: Int, val key: ByteArray, val salt: ByteArray) {
    companion object {
        fun from(message: Message.AudioAccept): AudioEndpoint {
            val decoder = Base64.getDecoder()
            val key = decoder.decode(message.key)
            val salt = decoder.decode(message.salt)
            require(message.udpPort in 1..65535 && key.size == 32 && salt.size == 4) { "Invalid audio endpoint from the Mac" }
            return AudioEndpoint(message.udpPort, key, salt)
        }
    }
}

@SuppressLint("MissingPermission") // The capture entry point requests RECORD_AUDIO before projection consent.
internal suspend fun sendCapturedAudio(projection: MediaProjection, exchange: MediaExchange) = coroutineScope {
    exchange.offer(Message.AudioOffer(exchange.sid, RATE, CHANNELS, FORMAT, INTERVAL_MS))
    val answer = exchange.answer() as Message.AudioAccept
    val endpoint = AudioEndpoint.from(answer)
    val config = AudioPlaybackCaptureConfiguration.Builder(projection)
        .addMatchingUsage(AudioAttributes.USAGE_MEDIA)
        .addMatchingUsage(AudioAttributes.USAGE_GAME)
        .addMatchingUsage(AudioAttributes.USAGE_UNKNOWN)
        .build()
    val format = AudioFormat.Builder().setSampleRate(RATE).setEncoding(AudioFormat.ENCODING_PCM_16BIT)
        .setChannelMask(AudioFormat.CHANNEL_IN_STEREO).build()
    val minimum = AudioRecord.getMinBufferSize(RATE, AudioFormat.CHANNEL_IN_STEREO, AudioFormat.ENCODING_PCM_16BIT)
    val requested = maxOf(minimum, 4 * AudioPacket.PAYLOAD_LENGTH)
    DatagramSocket().use { socket ->
        socket.connect(exchange.connection.remoteHost, endpoint.port)
        val recorder = AudioRecord.Builder().setAudioPlaybackCaptureConfig(config).setAudioFormat(format)
            .setBufferSizeInBytes(requested).build()
        try {
            check(recorder.state == AudioRecord.STATE_INITIALIZED) { "Android could not initialize playback capture" }
            recorder.startRecording()
            check(recorder.recordingState == AudioRecord.RECORDSTATE_RECORDING) { "Android could not start playback capture" }
            val samples = ShortArray(JitterBuffer.SAMPLES_PER_FRAME)
            val payload = ByteBuffer.allocate(AudioPacket.PAYLOAD_LENGTH).order(ByteOrder.LITTLE_ENDIAN)
            var seq = 0
            var filled = 0
            while (isActive) {
                val n = recorder.read(samples, filled, samples.size - filled, AudioRecord.READ_BLOCKING)
                if (n < 0) throw IOException("Android playback capture stopped ($n)")
                filled += n
                if (filled != samples.size) continue
                payload.clear()
                samples.forEach { payload.putShort(it) }
                val packet = AudioPacket(seq = seq, ts = seq * AudioPacket.FRAMES_PER_PACKET, payload = payload.array())
                    .seal(endpoint.key, endpoint.salt)
                socket.send(DatagramPacket(packet, packet.size))
                ++seq
                filled = 0
            }
        } finally {
            runCatching { recorder.stop() }
            recorder.release()
        }
    }
}

/** Debug-only callers can request a bounded PCM recording or mute playback for bench tests. */
internal data class PlaybackProbe(val mute: Boolean, val record: Boolean, val dropEvery: Int = 0)

internal suspend fun receiveMacAudio(context: Context, connection: PeerConnection, sid: String, probe: PlaybackProbe?) = coroutineScope {
    val random = SecureRandom()
    val key = ByteArray(32).also(random::nextBytes)
    val salt = ByteArray(4).also(random::nextBytes)
    val encoder = Base64.getEncoder()
    val buffer = JitterBuffer()
    DatagramSocket(0).use { socket ->
        socket.soTimeout = 250
        val format = AudioFormat.Builder().setSampleRate(RATE).setEncoding(AudioFormat.ENCODING_PCM_16BIT)
            .setChannelMask(AudioFormat.CHANNEL_OUT_STEREO).build()
        val attributes = AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
            .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
            .setAllowedCapturePolicy(AudioAttributes.ALLOW_CAPTURE_BY_NONE).build()
        val minimum = AudioTrack.getMinBufferSize(RATE, AudioFormat.CHANNEL_OUT_STEREO, AudioFormat.ENCODING_PCM_16BIT)
        val track = AudioTrack.Builder().setAudioAttributes(attributes).setAudioFormat(format)
            .setBufferSizeInBytes(maxOf(minimum, 4 * AudioPacket.PAYLOAD_LENGTH))
            .setTransferMode(AudioTrack.MODE_STREAM).setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY).build()
        try {
            check(track.state == AudioTrack.STATE_INITIALIZED) { "Android could not initialize Mac audio playback" }
            if (probe?.mute == true) track.setVolume(0f)
            val capture = if (probe?.record == true) File(context.filesDir, "orbit-debug-playback.pcm").outputStream().buffered() else null
            try {
                val network = launch(Dispatchers.IO) {
                    val bytes = ByteArray(AudioPacket.DATAGRAM_LENGTH + 1)
                    val packet = DatagramPacket(bytes, bytes.size)
                    var last = SystemClock.elapsedRealtime()
                    var packets = 0
                    val ip = connection.remoteHost
                    while (isActive) {
                        if (SystemClock.elapsedRealtime() - last >= 5_000) throw IOException("No valid Mac audio for 5 seconds")
                        try {
                            packet.length = bytes.size
                            socket.receive(packet)
                        } catch (_: SocketTimeoutException) {
                            continue
                        }
                        if (packet.address != ip || packet.length != AudioPacket.DATAGRAM_LENGTH) continue
                        val audio = try {
                            AudioPacket.open(bytes.copyOf(packet.length), key, salt)
                        } catch (_: AudioPacketException) {
                            continue
                        }
                        val ts = Integer.toUnsignedLong(audio.ts)
                        if (ts % AudioPacket.FRAMES_PER_PACKET != 0L) continue
                        last = SystemClock.elapsedRealtime()
                        ++packets
                        val drop = probe?.dropEvery ?: 0
                        if (drop == 0 || packets % drop != 0) buffer.push(ts / AudioPacket.FRAMES_PER_PACKET, audio.payload)
                    }
                }
                try {
                    track.play()
                    connection.send(Message.AudioAccept(sid, socket.localPort, encoder.encodeToString(key), encoder.encodeToString(salt)))
                    val out = ShortArray(JitterBuffer.SAMPLES_PER_FRAME)
                    val pcm = ByteBuffer.allocate(AudioPacket.PAYLOAD_LENGTH).order(ByteOrder.LITTLE_ENDIAN)
                    var recorded = 0
                    while (isActive) {
                        buffer.popFrame(out)
                        var offset = 0
                        while (isActive && offset < out.size) {
                            val n = track.write(out, offset, out.size - offset, AudioTrack.WRITE_BLOCKING)
                            if (n <= 0) throw IOException("Android audio output stopped ($n)")
                            offset += n
                        }
                        if (capture != null && recorded < 1_000) {
                            pcm.clear()
                            out.forEach { pcm.putShort(it) }
                            capture.write(pcm.array())
                            ++recorded
                        }
                    }
                } finally {
                    network.cancel()
                    socket.close()
                }
            } finally {
                capture?.close()
            }
        } finally {
            runCatching { track.stop() }
            track.release()
        }
    }
}
