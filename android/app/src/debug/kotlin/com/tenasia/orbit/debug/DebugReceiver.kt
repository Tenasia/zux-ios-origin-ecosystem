package com.tenasia.orbit.debug

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.util.Log
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import com.tenasia.orbit.media.PlaybackProbe
import com.tenasia.orbit.net.PairedMac
import com.tenasia.orbit.orbit
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import orbit.protocol.PairingUri
import java.net.InetAddress

/**
 * adb hooks, debug builds only.
 *   am broadcast -n com.tenasia.orbit/.debug.DebugReceiver --es cmd pair --es host H --ei port P --es code 123456   (A2.1 spike, no discovery)
 *   ... --es cmd tamper    flips the stored fingerprint of the first paired Mac
 *   ... --es cmd start     starts the hub (the service does this normally)
 *   ... --es cmd status
 *   ... --es cmd send --es mac <id> --es paths /a/b,/c/d     one drop of app-readable files (A3 tests); --es text "..." adds text
 */
class DebugReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val o = context.orbit
        when (intent.getStringExtra("cmd")) {
            "pair" -> {
                val pending = goAsync()
                o.scope.launch {
                    val host = intent.getStringExtra("host")!!; val port = intent.getIntExtra("port", 0); val code = intent.getStringExtra("code")!!
                    Log.i("Orbit", "debug pair: my fp ${o.identity.fingerprintHex}")
                    // Pairing mode: accept any certificate. Built through PairingUri so the shared path is exercised.
                    val uri = intent.getStringExtra("fp")?.let { PairingUri(intent.getStringExtra("id") ?: "x", host, port, it, code) }
                    val r = if (uri != null) o.hub.pair(uri) else o.hub.pairAt(InetAddress.getByName(host), port, code, null)
                    Log.i("Orbit", "debug pair result: $r")
                    pending.finish()
                }
            }
            "tamper" -> o.store.all().firstOrNull()?.let {
                val flipped = (if (it.fingerprint[0] == '0') "1" else "0") + it.fingerprint.drop(1)
                o.store.upsert(PairedMac(it.id, it.name, flipped)); Log.i("Orbit", "debug tamper: pin now $flipped")
            }
            "send" -> {
                val mac = o.store.get(intent.getStringExtra("mac")!!)!!
                val uris = intent.getStringExtra("paths")?.split(',')?.filter { it.isNotEmpty() }?.map { android.net.Uri.fromFile(java.io.File(it)) }.orEmpty()
                Log.i("Orbit", "debug send to ${mac.name} (${mac.id}): id=${o.transfers.startDrop(mac, com.tenasia.orbit.files.DropPayload(uris, intent.getStringExtra("text")))}")
            }
            "audio_probe" -> {
                val mac = intent.getStringExtra("mac") ?: return
                val mute = intent.getBooleanExtra("mute", false)
                val record = intent.getBooleanExtra("record", false)
                val drop = intent.getIntExtra("drop_every", 0).coerceAtLeast(0)
                o.media.configureDebugPlayback(mac, PlaybackProbe(mute, record, drop))
            }
            "media_stop" -> o.media.stopCapture()
            "test_tone" -> {
                val mac = intent.getStringExtra("mac") ?: return
                if (o.media.isCapturingAudioTo(mac)) {
                    val pending = goAsync()
                    o.scope.launch(Dispatchers.IO) {
                        try { playGeneratedTone() } finally { pending.finish() }
                    }
                }
            }
            "start" -> o.hub.start()
            "status" -> Log.i("Orbit", "debug status: ${o.hub.status.value.values} peers=${o.hub.peers.value}")
        }
    }
}

/** A generated 1 kHz source validates AudioPlaybackCapture without opening personal media. */
private fun playGeneratedTone() {
    val rate = 48_000
    val sample = ShortArray(960) { i -> (3600 * kotlin.math.sin((i / 2) * Math.PI / 24)).toInt().toShort() }
    val format = AudioFormat.Builder().setSampleRate(rate).setEncoding(AudioFormat.ENCODING_PCM_16BIT)
        .setChannelMask(AudioFormat.CHANNEL_OUT_STEREO).build()
    val attrs = AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
        .setAllowedCapturePolicy(AudioAttributes.ALLOW_CAPTURE_BY_ALL).build()
    val minimum = AudioTrack.getMinBufferSize(rate, AudioFormat.CHANNEL_OUT_STEREO, AudioFormat.ENCODING_PCM_16BIT)
    val track = AudioTrack.Builder().setAudioAttributes(attrs).setAudioFormat(format).setTransferMode(AudioTrack.MODE_STREAM)
        .setBufferSizeInBytes(maxOf(minimum, 3840)).build()
    try {
        track.play()
        repeat(500) {
            var offset = 0
            while (offset < sample.size) {
                val written = track.write(sample, offset, sample.size - offset)
                if (written <= 0) return
                offset += written
            }
        }
    } catch (e: Exception) {
        Log.w("OrbitMedia", "Test tone could not play", e)
    } finally {
        runCatching { track.stop() }
        track.release()
    }
}
