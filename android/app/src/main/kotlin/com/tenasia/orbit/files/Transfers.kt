package com.tenasia.orbit.files

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.pm.ShortcutInfoCompat
import androidx.core.content.pm.ShortcutManagerCompat
import androidx.core.graphics.drawable.IconCompat
import com.tenasia.orbit.R
import com.tenasia.orbit.net.Hub
import com.tenasia.orbit.net.Identity
import com.tenasia.orbit.net.Link
import com.tenasia.orbit.net.PairedMac
import com.tenasia.orbit.net.PeerConnection
import com.tenasia.orbit.net.Tls
import com.tenasia.orbit.orbit
import com.tenasia.orbit.ui.ShareActivity
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import orbit.protocol.Message
import orbit.protocol.toHex
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap

enum class TState { Preparing, Waiting, Running, Done, Failed, Declined, Cancelled }

data class TransferInfo(
    val id: String, val outgoing: Boolean, val peer: String, val title: String, val state: TState,
    val done: Long, val total: Long, val detail: String = "",
) { val active get() = state == TState.Preparing || state == TState.Waiting || state == TState.Running }

/** Runs and shows every file transfer: sending drops, receiving them, notifications, the clipboard. */
class Transfers(private val ctx: Context, private val hub: Hub, private val identity: Identity, private val scope: CoroutineScope) {
    private class Entry(val id: String, val outgoing: Boolean, val peer: String, val title: String, val progress: Progress) {
        @Volatile var state = TState.Preparing
        @Volatile var detail = ""
        val createdAt = android.os.SystemClock.elapsedRealtime()
        var finishedAt = 0L
        @Volatile var startedAt = 0L
        @Volatile var job: Job? = null
        fun info() = TransferInfo(id, outgoing, peer, title, state, progress.done.get(), progress.total.get(), detail)
    }

    private val entries = ConcurrentHashMap<String, Entry>()
    private val _list = MutableStateFlow<List<TransferInfo>>(emptyList())
    val list: StateFlow<List<TransferInfo>> = _list
    private val sender = DropSender()
    private val nm = NotificationManagerCompat.from(ctx)
    private var ticker: Job? = null

    private val receiver = DropReceiver(
        scope, peerName = { hub.peerName(it) },
        listen = { peerId ->
            val fp = hub.pinnedFingerprint(peerId) ?: throw TransferException("not paired")
            withContext(Dispatchers.IO) { Tls.listen(identity) { it.toHex() == fp } }
        },
        newSink = { MediaStoreSink(ctx.contentResolver) },
        events = object : ReceiverEvents {
            override fun began(drop: IncomingDrop, progress: Progress) {
                val e = Entry(drop.transferId, false, drop.peerName, drop.title, progress).also { it.state = TState.Running; it.startedAt = now() }
                register(e)
            }
            override fun ended(drop: IncomingDrop, outcome: ReceiveOutcome) = onReceived(drop, outcome)
        },
    )

    init {
        ctx.getSystemService(NotificationManager::class.java).apply {
            createNotificationChannel(NotificationChannel(CH_PROGRESS, "Transfers in progress", NotificationManager.IMPORTANCE_LOW))
            // Silent on purpose: a drop arriving should not make noise unless the person turns sound on for this channel.
            createNotificationChannel(NotificationChannel(CH_RESULT, "Received and sent", NotificationManager.IMPORTANCE_DEFAULT).apply { setSound(null, null); enableVibration(false) })
        }
        scope.launch {
            hub.status.map { s -> s.values.filter { it.link == Link.Online }.map { it.mac } }.distinctUntilChanged().collect(::publishShortcuts)
        }
    }

    fun onlineMacs(): List<PairedMac> = hub.status.value.values.filter { it.link == Link.Online }.map { it.mac }

    fun onMessage(mac: PairedMac, conn: PeerConnection, m: Message) {
        sender.handle(conn, m)
        receiver.handle(m, mac.id) { conn.send(it) }
    }

    /** Starts one drop to [mac]; returns its transfer id, or null when the Mac is not connected. */
    fun startDrop(mac: PairedMac, payload: DropPayload): String? {
        val conn = hub.connection(mac.id) ?: return null
        val id = UUID.randomUUID().toString()
        val title = when { payload.uris.size == 1 -> "file"; payload.uris.size > 1 -> "${payload.uris.size} files"; payload.text != null -> "Text"; else -> "Link" }
        val e = Entry(id, true, mac.name, title, Progress())
        val job = scope.launch(Dispatchers.IO, start = CoroutineStart.LAZY) {
            val outcome = try {
                val sources = payload.uris.map { uri ->
                    Share.source(ctx.contentResolver, uri) {
                        if (e.progress.cancelled) throw CancellationException("cancelled")
                    }
                }
                sender.drop(conn, conn::send, { port ->
                    withContext(Dispatchers.IO) { SocketDuplex(Tls.connect(identity, conn.remoteHost, port, { it.toHex() == mac.fingerprint }).socket) }
                }, sources, payload.text, payload.url, e.progress) { phase ->
                    synchronized(this@Transfers) {
                        if (!e.progress.cancelled) {
                            e.state = when (phase) {
                                "Preparing" -> TState.Preparing
                                "Waiting" -> TState.Waiting
                                else -> TState.Running
                            }
                            if (phase == "Sending") e.startedAt = now()
                        }
                    }
                }
            } catch (c: CancellationException) { SendOutcome(error = "cancelled") } catch (x: Exception) { SendOutcome(error = x.message ?: x.toString()) }
            finish(e, outcome.ok, outcome.declined, outcome.error ?: outcome.files.firstOrNull { !it.ok }?.error)
        }
        e.job = job
        register(e)
        job.start()
        return id
    }

    fun cancel(id: String) {
        val entry = entries[id]?.takeIf { it.info().active } ?: return
        entry.progress.cancel()
        entry.job?.cancel()
        if (entry.outgoing) finish(entry, ok = false, declined = false, error = "cancelled")
    }

    @Synchronized
    private fun finish(e: Entry, ok: Boolean, declined: Boolean, error: String?) {
        if (!e.info().active) return
        val cancelled = e.progress.cancelled || error == "cancelled"
        e.state = when { cancelled -> TState.Cancelled; declined -> TState.Declined; ok -> TState.Done; else -> TState.Failed }
        e.finishedAt = now()
        val ms = if (e.startedAt == 0L) 0L else (now() - e.startedAt).coerceAtLeast(1)
        val mbps = if (ms == 0L) 0.0 else e.progress.done.get() / 1e6 / (ms / 1000.0)
        e.detail = when {
            ok && ms > 0 -> "%.1f MB/s".format(mbps)
            declined -> "Declined on the Mac"
            cancelled -> ""
            else -> error.orEmpty()
        }
        Log.i(TAG, "transfer ${e.id.take(8)} ${if (e.outgoing) "to" else "from"} ${e.peer}: ${e.state} ${e.progress.done.get()} B in $ms ms = %.1f MB/s ${e.detail}".format(mbps))
        publish()
        val text = when (e.state) {
            TState.Done -> if (e.outgoing) "Sent ${e.title} to ${e.peer}" else "Received ${e.title}"
            TState.Declined -> "${e.peer} declined ${e.title}"
            TState.Cancelled -> "Cancelled ${e.title}"
            else -> "Failed: ${e.title}${if (e.detail.isNotEmpty()) " (${e.detail})" else ""}"
        }
        notify(notifId(e.id), NotificationCompat.Builder(ctx, CH_RESULT).setSmallIcon(R.drawable.ic_orbit).setContentTitle("Orbit").setContentText(text)
            .setAutoCancel(true).setTimeoutAfter(15_000).setSilent(true))
    }

    private fun onReceived(drop: IncomingDrop, o: ReceiveOutcome) {
        entries[drop.transferId]?.let { finish(it, o.error == null && !o.declined && o.files.all(FileResult::ok), o.declined, o.error ?: o.files.firstOrNull { f -> !f.ok }?.error) }
        if (o.declined) return
        val rid = notifId(drop.transferId + "r")
        // Opening a file or link is always the person's tap, never automatic.
        val okFiles = o.files.filter { it.ok }
        if (okFiles.isNotEmpty()) {
            val b = NotificationCompat.Builder(ctx, CH_RESULT).setSmallIcon(R.drawable.ic_orbit).setAutoCancel(true).setSilent(true)
                .setContentTitle("Received from ${drop.peerName}")
                .setContentText(if (okFiles.size == 1) okFiles[0].name else "${okFiles.size} files in Download/Orbit")
            for ((index, file) in okFiles.take(3).withIndex()) {
                val uri = file.location?.let(Uri::parse) ?: continue
                val view = Intent(Intent.ACTION_VIEW).setDataAndType(uri, ctx.contentResolver.getType(uri) ?: "*/*").addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
                val pi = PendingIntent.getActivity(ctx, rid + index, view, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
                if (okFiles.size == 1) b.setContentIntent(pi)
                b.addAction(0, if (okFiles.size == 1) "Open" else file.name, pi)
            }
            notify(rid, b)
        }
        drop.text?.let { text ->
            val copied = runCatching { ctx.getSystemService(ClipboardManager::class.java).setPrimaryClip(ClipData.newPlainText("Orbit", text)) }.isSuccess
            Log.i(TAG, "text from ${drop.peerName}: clipboard ${if (copied) "set" else "refused"} (${text.length} chars)")
            val copy = PendingIntent.getBroadcast(ctx, rid + 1, Intent(ctx, TransferActionReceiver::class.java).setAction(ACTION_COPY).putExtra("text", text),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
            notify(rid + 1, NotificationCompat.Builder(ctx, CH_RESULT).setSmallIcon(R.drawable.ic_orbit).setAutoCancel(true).setSilent(true)
                .setContentTitle(if (copied) "Text copied from ${drop.peerName}" else "Text from ${drop.peerName}")
                .setContentText(text.take(200)).setStyle(NotificationCompat.BigTextStyle().bigText(text.take(1000))).addAction(0, "Copy", copy))
        }
        drop.url?.let { url ->
            val pi = PendingIntent.getActivity(ctx, rid + 2, Intent(Intent.ACTION_VIEW, Uri.parse(url)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK), PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
            notify(rid + 2, NotificationCompat.Builder(ctx, CH_RESULT).setSmallIcon(R.drawable.ic_orbit).setAutoCancel(true).setSilent(true)
                .setContentTitle("Link from ${drop.peerName}").setContentText(url).setContentIntent(pi).addAction(0, "Open", pi))
        }
    }

    @Synchronized
    private fun register(e: Entry) {
        entries[e.id] = e
        publish()
        if (ticker?.isActive != true) ticker = scope.launch {
            while (entries.values.any { it.state.let { s -> s == TState.Preparing || s == TState.Waiting || s == TState.Running } }) { publish(); delay(500) }
            publish()
        }
    }

    @Synchronized
    private fun publish() {
        // Keep the newest five completed transfers and every active one.
        entries.values.filter { !it.info().active }.sortedByDescending { it.finishedAt }.drop(5).forEach { entries.remove(it.id) }
        val all = entries.values.sortedByDescending { it.createdAt }.map { it.info() }
        _list.value = all
        for (i in all.filter { it.active }) {
            val pct = if (i.total > 0) (i.done * 100 / i.total).toInt() else 0
            val cancel = PendingIntent.getBroadcast(ctx, notifId(i.id), Intent(ctx, TransferActionReceiver::class.java).setAction(ACTION_CANCEL).putExtra("id", i.id), PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
            notify(notifId(i.id), NotificationCompat.Builder(ctx, CH_PROGRESS).setSmallIcon(R.drawable.ic_orbit).setOngoing(true).setOnlyAlertOnce(true).setSilent(true)
                .setContentTitle(if (i.outgoing) "Sending to ${i.peer}" else "Receiving from ${i.peer}")
                .setContentText("${i.title}: " + if (i.state == TState.Running) "$pct%" else i.state.name)
                .setProgress(100, pct, i.state != TState.Running).addAction(0, "Cancel", cancel))
        }
    }

    private fun notify(id: Int, b: NotificationCompat.Builder) {
        try {
            nm.notify(id, b.build())
        } catch (_: SecurityException) {
            // Notification permission can be declined or revoked while a transfer runs.
        }
    }

    private fun publishShortcuts(macs: List<PairedMac>) {
        runCatching {
            val list = macs.map { m ->
                ShortcutInfoCompat.Builder(ctx, m.id).setShortLabel(m.name).setLongLived(true)
                    .setIcon(IconCompat.createWithResource(ctx, R.drawable.ic_orbit))
                    .setIntent(Intent(ctx, ShareActivity::class.java).setAction(Intent.ACTION_SEND))
                    .setCategories(setOf(CATEGORY_DROP)).build()
            }
            ShortcutManagerCompat.setDynamicShortcuts(ctx, list)
        }.onFailure { Log.w(TAG, "shortcuts: ${it.message}") }
    }

    private fun now() = android.os.SystemClock.elapsedRealtime()
    private fun notifId(s: String) = 1000 + (s.hashCode() and 0xFFFFF)

    companion object {
        private const val TAG = "OrbitFiles"
        const val CATEGORY_DROP = "com.tenasia.orbit.category.DROP_MAC"
        const val CH_PROGRESS = "orbit_transfers"
        const val CH_RESULT = "orbit_results"
        const val ACTION_CANCEL = "com.tenasia.orbit.CANCEL_TRANSFER"
        const val ACTION_COPY = "com.tenasia.orbit.COPY_TEXT"
    }
}

class TransferActionReceiver : android.content.BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            Transfers.ACTION_CANCEL -> intent.getStringExtra("id")?.let { context.orbit.transfers.cancel(it) }
            Transfers.ACTION_COPY -> runCatching {
                context.getSystemService(ClipboardManager::class.java).setPrimaryClip(ClipData.newPlainText("Orbit", intent.getStringExtra("text").orEmpty()))
            }
        }
    }
}
