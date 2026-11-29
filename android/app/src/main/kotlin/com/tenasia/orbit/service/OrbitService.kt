package com.tenasia.orbit.service

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.ConnectivityManager
import android.net.Network
import android.os.IBinder
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import com.tenasia.orbit.MainActivity
import com.tenasia.orbit.R
import com.tenasia.orbit.orbit
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch

/** Keeps the process alive and the Hub running. The notification mirrors the connection state. */
class OrbitService : Service() {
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
            orbit.hub.status.collect { nm.notify(ID, notification(orbit.hub.summary(it.values))) }
        }
        val cm = getSystemService(ConnectivityManager::class.java)
        netCallback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) = orbit.hub.networkChanged()
        }.also { cm.registerDefaultNetworkCallback(it) }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int) = START_STICKY

    override fun onDestroy() {
        watcher?.cancel()
        netCallback?.let { getSystemService(ConnectivityManager::class.java).unregisterNetworkCallback(it) }
        orbit.hub.stop()
        super.onDestroy()
    }

    private fun notification(text: String): Notification =
        NotificationCompat.Builder(this, CHANNEL)
            .setSmallIcon(R.drawable.ic_orbit)
            .setContentTitle("Orbit").setContentText(text)
            .setOngoing(true).setOnlyAlertOnce(true).setSilent(true)
            .setContentIntent(PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE))
            .build()

    companion object {
        private const val CHANNEL = "orbit_status"
        private const val ID = 1
        fun start(context: Context) = context.startForegroundService(Intent(context, OrbitService::class.java))
    }
}
