package com.tenasia.orbit

import android.app.Application
import android.content.Context
import android.os.Build
import android.provider.Settings
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import com.tenasia.orbit.files.Transfers
import com.tenasia.orbit.media.DeskControl
import com.tenasia.orbit.media.MediaStreams
import com.tenasia.orbit.net.DeviceInfo
import com.tenasia.orbit.net.Discovery
import com.tenasia.orbit.net.Hub
import com.tenasia.orbit.net.Identity
import com.tenasia.orbit.net.PairedStore
import orbit.protocol.DeviceKind
import orbit.protocol.Message
import java.io.File
import java.util.UUID

/** Process-wide singletons. The foreground service starts [Orbit.hub]; the UI observes it. */
class OrbitApp : Application() {
    val orbit by lazy { Orbit(this) }
}

class Orbit(context: Context) {
    val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    val identity = Identity.loadOrCreate()
    val store = PairedStore(File(context.filesDir, "paired.json"))
    val kind = if (context.resources.configuration.smallestScreenWidthDp >= 600) DeviceKind.TABLET else DeviceKind.PHONE
    val deviceId: String = File(context.filesDir, "device-id").let { f ->
        runCatching { f.readText().trim() }.getOrNull()?.takeIf { it.isNotEmpty() } ?: UUID.randomUUID().toString().lowercase().also { f.writeText(it) }
    }
    val deviceName: String = Settings.Global.getString(context.contentResolver, "device_name")?.takeIf { it.isNotBlank() } ?: Build.MODEL
    val hub = Hub(
        identity, store,
        Discovery(context, DeviceInfo(deviceId, deviceName, kind, identity.fingerprintHex)),
        Message.Hello(deviceId, deviceName, kind, 1, listOf("file", "audio_tx", "audio_rx", "screen_tx", "desk_control")),
        scope,
    )
    val transfers = Transfers(context, hub, identity, scope)
    val media = MediaStreams(context, hub, identity, scope)
    val desk = DeskControl(context, hub)

    init {
        hub.messageHandler = { mac, connection, message ->
            transfers.onMessage(mac, connection, message)
            media.onMessage(mac, connection, message)
            if (message is Message.ScreenInput) desk.input(connection, message)
        }
        hub.closeHandler = { connection ->
            media.connectionClosed(connection)
            desk.connectionClosed(connection)
        }
    }
}

val Context.orbit: Orbit get() = (applicationContext as OrbitApp).orbit
