package com.tenasia.orbit.update

import android.app.Activity
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInstaller
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.util.Log
import androidx.compose.runtime.mutableStateOf
import com.tenasia.orbit.BuildConfig
import java.io.File
import java.io.FileInputStream
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest
import kotlin.concurrent.thread

const val TAG = "Orbit"
private const val FEED_URL = "https://tenasia.github.io/zux-ios-origin-ecosystem/android.json"
private const val DAY_MS = 24L * 60 * 60 * 1000

class Updater(private val ctx: Context) {
    val status = mutableStateOf("")
    val available = mutableStateOf<Feed?>(null)
    private val prefs = ctx.getSharedPreferences("updater", Context.MODE_PRIVATE)

    /** App start: at most one automatic check per 24 h. */
    fun checkIfDue() {
        if (System.currentTimeMillis() - prefs.getLong("lastCheck", 0) >= DAY_MS) check()
    }

    fun check() {
        status.value = "Checking for updates..."
        thread {
            status.value = try {
                val c = URL(FEED_URL).openConnection() as HttpURLConnection
                c.connectTimeout = 10_000; c.readTimeout = 10_000
                when (c.responseCode) {
                    404 -> { Log.i(TAG, "update: no feed (404), up to date"); "Up to date (no feed)" }
                    200 -> {
                        val feed = parseFeed(c.inputStream.bufferedReader().readText())
                        when {
                            feed == null -> { Log.w(TAG, "update: bad feed"); "Update feed invalid" }
                            isNewer(feed, BuildConfig.VERSION_CODE, Build.VERSION.SDK_INT) -> {
                                available.value = feed; "Update available: ${feed.versionName}"
                            }
                            else -> { Log.i(TAG, "update: up to date"); "Up to date" }
                        }
                    }
                    else -> { Log.w(TAG, "update: HTTP ${c.responseCode}"); "Update check failed (HTTP ${c.responseCode})" }
                }.also { prefs.edit().putLong("lastCheck", System.currentTimeMillis()).apply() }
            } catch (e: Exception) {
                Log.w(TAG, "update: check failed", e); "Update check failed (offline?)"
            }
        }
    }

    fun install(activity: Activity, feed: Feed) {
        if (!ctx.packageManager.canRequestPackageInstalls()) {
            status.value = "Allow \"Install unknown apps\" for Orbit, then tap Update again"
            activity.startActivity(
                Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:${ctx.packageName}")),
            )
            return
        }
        status.value = "Downloading ${feed.versionName}..."
        thread {
            try {
                val apk = File(ctx.cacheDir, "update.apk")
                val c = URL(feed.url).openConnection() as HttpURLConnection
                c.connectTimeout = 15_000; c.readTimeout = 30_000
                c.inputStream.use { i -> apk.outputStream().use { o -> i.copyTo(o) } }
                val md = MessageDigest.getInstance("SHA-256")
                FileInputStream(apk).use { i -> val b = ByteArray(65536); while (true) { val n = i.read(b); if (n < 0) break; md.update(b, 0, n) } }
                val actual = md.digest().joinToString("") { "%02x".format(it) }
                if (!hashMatches(actual, feed.sha256)) {
                    apk.delete(); Log.w(TAG, "update: hash mismatch"); status.value = "Update rejected (hash mismatch)"; return@thread
                }
                val pi = ctx.packageManager.packageInstaller
                val id = pi.createSession(PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL))
                pi.openSession(id).use { s ->
                    apk.inputStream().use { i -> s.openWrite("orbit", 0, apk.length()).use { o -> i.copyTo(o); s.fsync(o) } }
                    val pending = PendingIntent.getBroadcast(
                        ctx, id, Intent(ctx, InstallResultReceiver::class.java).setPackage(ctx.packageName),
                        PendingIntent.FLAG_MUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
                    )
                    s.commit(pending.intentSender)
                }
                status.value = "Installing ${feed.versionName}..."
            } catch (e: Exception) {
                Log.w(TAG, "update: install failed", e); status.value = "Update failed"
            }
        }
    }
}

/** Receives the PackageInstaller result; relays the system confirmation prompt to the user. */
class InstallResultReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val st = intent.getIntExtra(PackageInstaller.EXTRA_STATUS, -1)
        if (st == PackageInstaller.STATUS_PENDING_USER_ACTION) {
            @Suppress("DEPRECATION")
            val confirm = intent.getParcelableExtra<Intent>(Intent.EXTRA_INTENT)
            confirm?.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            context.startActivity(confirm)
        } else {
            Log.i(TAG, "install status=$st ${intent.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE)}")
        }
    }
}
