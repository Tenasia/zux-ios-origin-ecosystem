package com.tenasia.orbit.service

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.content.res.Configuration
import android.media.projection.MediaProjectionManager
import android.os.Build
import androidx.core.content.IntentCompat
import android.net.ConnectivityManager
import android.net.Network
import android.os.IBinder
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import com.tenasia.orbit.MainActivity
import com.tenasia.orbit.R
import com.tenasia.orbit.orbit
import com.tenasia.orbit.media.CaptureMode
import com.tenasia.orbit.media.CaptureSize
import com.tenasia.orbit.media.MediaState
import com.tenasia.orbit.net.Link
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch

/** Keeps the process alive and the Hub running. The notification mirrors the connection state. */
class OrbitService : Service() {
    private var projecting = false
    private var watcher: Job? = null
    private var netCallback: ConnectivityManager.NetworkCallback? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        val nm = getSystemService(NotificationManager::class.java)
        nm.createNotificationChannel(NotificationChannel(CHANNEL, "Connection", NotificationManager.IMPORTANCE_LOW))
        // connectedDevice: see the manifest comment for why this type.
        ServiceCompat.startForeground(this, ID, notification("Starting"), ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE)
        val orbit = orbit
        orbit.hub.start()
        watcher = orbit.scope.launch {
            combine(orbit.hub.status, orbit.media.state) { status, media ->
                val audioMac = status.values.singleOrNull {
                    it.link == Link.Online && orbit.hub.connection(it.mac.id)?.capabilities?.contains("audio_rx") == true
                }?.mac?.id
                notification(orbit.hub.summary(status.values), media, audioMac)
            }.collect { postNotification(nm, it) }
        }
        val cm = getSystemService(ConnectivityManager::class.java)
        netCallback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) = orbit.hub.networkChanged()
        }.also { cm.registerDefaultNetworkCallback(it) }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            START_PROJECTION -> beginProjection(intent)
            STOP_PROJECTION -> orbit.media.stopCapture()
            STOP_PLAYBACK -> orbit.media.stopPlayback()
        }
        return START_STICKY
    }

    private fun beginProjection(intent: Intent) {
        val consent = IntentCompat.getParcelableExtra(intent, "consent", Intent::class.java) ?: return
        val mode = intent.getStringExtra("mode")?.let { runCatching { CaptureMode.valueOf(it) }.getOrNull() } ?: return
        val mac = intent.getStringExtra("mac") ?: return
        orbit.media.stopCapture()
        try {
            val current = orbit.media.state.value
            ServiceCompat.startForeground(this, ID, notification("Starting capture", current),
                ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE or ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION)
            projecting = true
            val manager = getSystemService(MediaProjectionManager::class.java)
            val projection = manager.getMediaProjection(android.app.Activity.RESULT_OK, consent)
                ?: error("Android did not grant capture")
            val size = CaptureSize(
                intent.getIntExtra("width", resources.displayMetrics.widthPixels),
                intent.getIntExtra("height", resources.displayMetrics.heightPixels),
                resources.displayMetrics.densityDpi,
            )
            try {
                orbit.media.startCapture(projection, mode, mac, size, intent.getBooleanExtra("control", false), ::projectionEnded)
            } catch (e: Exception) {
                projection.stop()
                throw e
            }
        } catch (e: Exception) {
            projectionEnded()
            orbit.media.reportError(e.message ?: "Could not start Android capture")
        }
    }

    private fun projectionEnded() {
        if (!projecting) return
        projecting = false
        val current = orbit.media.state.value
        ServiceCompat.startForeground(this, ID, notification(orbit.hub.summary(), current), ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE)
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        if (Build.VERSION.SDK_INT < 34) {
            val metrics = resources.displayMetrics
            orbit.media.displayChanged(CaptureSize(metrics.widthPixels, metrics.heightPixels, metrics.densityDpi))
        }
    }

    private fun postNotification(manager: NotificationManager, notification: Notification) {
        try { manager.notify(ID, notification) } catch (_: SecurityException) { }
    }

    override fun onDestroy() {
        watcher?.cancel()
        netCallback?.let { getSystemService(ConnectivityManager::class.java).unregisterNetworkCallback(it) }
        projecting = false
        orbit.media.stopAll()
        orbit.hub.stop()
        super.onDestroy()
    }

    private fun notification(text: String, media: MediaState = MediaState(), singleMac: String? = null): Notification {
        val status = when {
            media.capture == CaptureMode.AUDIO -> "Playing this phone’s audio on ${media.captureMac}"
            media.capture == CaptureMode.SCREEN -> "Sharing this phone’s screen with ${media.captureMac}"
            media.playingMac != null -> "Playing audio from ${media.playingMac}"
            else -> text
        }
        val builder = NotificationCompat.Builder(this, CHANNEL)
            .setSmallIcon(R.drawable.ic_orbit)
            .setContentTitle("Orbit").setContentText(status)
            .setOngoing(true).setOnlyAlertOnce(true).setSilent(true)
            .setContentIntent(PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE))
        if (media.capture != null) {
            builder.addAction(0, "Stop sharing", action(1, STOP_PROJECTION))
        } else if (singleMac != null) {
            val open = Intent(this, MainActivity::class.java).setAction(OPEN_AUDIO_CONSENT)
                .putExtra("mac", singleMac).addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            builder.addAction(0, "Play on Mac", PendingIntent.getActivity(this, 2, open, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT))
        }
        if (media.playingMac != null) builder.addAction(0, "Stop Mac audio", action(3, STOP_PLAYBACK))
        return builder.build()
    }

    private fun action(request: Int, name: String): PendingIntent =
        PendingIntent.getService(this, request, Intent(this, OrbitService::class.java).setAction(name), PendingIntent.FLAG_IMMUTABLE)

    companion object {
        const val OPEN_AUDIO_CONSENT = "com.tenasia.orbit.OPEN_AUDIO_CONSENT"
        private const val START_PROJECTION = "com.tenasia.orbit.START_PROJECTION"
        private const val STOP_PROJECTION = "com.tenasia.orbit.STOP_PROJECTION"
        private const val STOP_PLAYBACK = "com.tenasia.orbit.STOP_PLAYBACK"
        private const val CHANNEL = "orbit_status"
        private const val ID = 1
        fun start(context: Context) = context.startForegroundService(Intent(context, OrbitService::class.java))

        fun project(context: Context, consent: Intent, mode: CaptureMode, mac: String, width: Int, height: Int, control: Boolean) {
            context.startForegroundService(Intent(context, OrbitService::class.java).setAction(START_PROJECTION)
                .putExtra("consent", consent).putExtra("mode", mode.name).putExtra("mac", mac)
                .putExtra("width", width).putExtra("height", height).putExtra("control", control))
        }
    }
}
