package com.tenasia.orbit.media

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.Build
import android.os.Handler
import android.os.Looper
import androidx.core.content.ContextCompat
import com.tenasia.orbit.net.Hub
import com.tenasia.orbit.net.PeerConnection
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import orbit.protocol.Message
import java.util.UUID

/** Local, temporary approval to accept input from one pinned Mac connection without a screen stream. */
class DeskControl(context: Context, private val hub: Hub) {
    private data class Session(val mac: String, val sid: String, val connection: PeerConnection)
    private val main = Handler(Looper.getMainLooper())
    private var active: Session? = null
    private val _enabledMac = MutableStateFlow<String?>(null)
    val enabledMac = _enabledMac.asStateFlow()

    init {
        ContextCompat.registerReceiver(context, object : BroadcastReceiver() {
            override fun onReceive(context: Context, intent: Intent) { disable() }
        }, IntentFilter(Intent.ACTION_SCREEN_OFF), ContextCompat.RECEIVER_NOT_EXPORTED)
    }

    fun enable(mac: String) {
        if (Build.VERSION.SDK_INT < 34 || !OrbitControlService.available) return
        val connection = hub.connection(mac)?.takeIf { "desk_control" in it.capabilities } ?: return
        disable()
        val session = Session(mac, UUID.randomUUID().toString(), connection)
        active = session
        _enabledMac.value = mac
        connection.send(Message.DeskShare(session.sid, true))
    }

    fun disable() {
        val session = active ?: return
        active = null
        _enabledMac.value = null
        OrbitControlService.hideDeskPointer()
        session.connection.send(Message.DeskShare(session.sid, false))
    }

    fun input(connection: PeerConnection, input: Message.ScreenInput) {
        main.post {
            val session = active ?: return@post
            if (session.connection === connection && session.sid == input.sid && hub.connection(session.mac) === connection) {
                OrbitControlService.deliverDesk(input)
            }
        }
    }

    fun connectionClosed(connection: PeerConnection) {
        main.post { if (active?.connection === connection) disable() }
    }
}
