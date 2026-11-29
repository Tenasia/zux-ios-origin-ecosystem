package com.tenasia.orbit.debug

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.util.Log
import com.tenasia.orbit.net.PairedMac
import com.tenasia.orbit.orbit
import kotlinx.coroutines.launch
import orbit.protocol.PairingUri
import java.net.InetAddress

/**
 * adb hooks, debug builds only.
 *   am broadcast -n com.tenasia.orbit/.debug.DebugReceiver --es cmd pair --es host H --ei port P --es code 123456   (A2.1 spike, no discovery)
 *   ... --es cmd tamper    flips the stored fingerprint of the first paired Mac
 *   ... --es cmd start     starts the hub (the service does this normally)
 *   ... --es cmd status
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
            "start" -> o.hub.start()
            "status" -> Log.i("Orbit", "debug status: ${o.hub.status.value.values} peers=${o.hub.peers.value}")
        }
    }
}
