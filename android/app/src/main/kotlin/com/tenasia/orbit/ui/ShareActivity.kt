package com.tenasia.orbit.ui

import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.widget.Toast
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.core.content.IntentCompat
import com.tenasia.orbit.files.DropPayload
import com.tenasia.orbit.files.Share
import com.tenasia.orbit.files.TState
import com.tenasia.orbit.net.PairedMac
import com.tenasia.orbit.orbit
import com.tenasia.orbit.service.OrbitService
import kotlinx.coroutines.delay

/**
 * Share target (ACTION_SEND / SEND_MULTIPLE, any type, text and links) and Direct Share target. One share is one `drop_offer`.
 * The receiver is confirmed in this activity because it can also be launched by other apps.
 * Keep the activity open while files stream so the share's temporary URI grants stay valid.
 */
class ShareActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val payload = runCatching { parse(intent) }.getOrNull()
        if (payload == null) {
            Toast.makeText(this, "No supported files, text or link to share", Toast.LENGTH_SHORT).show()
            finish()
            return
        }
        OrbitService.start(this)
        val transfers = orbit.transfers
        val shortcutId = intent.getStringExtra(Intent.EXTRA_SHORTCUT_ID)
        setContent {
            val status by orbit.hub.status.collectAsState()
            val online = status.values.filter { it.link == com.tenasia.orbit.net.Link.Online }.map { it.mac }
            var started by rememberSaveable { mutableStateOf<String?>(null) }
            val targets = if (shortcutId == null) online else online.filter { it.id == shortcutId }
            val list by transfers.list.collectAsState()

            fun go(mac: PairedMac) {
                val id = transfers.startDrop(mac, payload)
                if (id == null) { Toast.makeText(this, "${mac.name} is offline", Toast.LENGTH_SHORT).show(); return }
                started = id
            }
            val mine = list.firstOrNull { it.id == started }
            LaunchedEffect(mine?.state) { if (mine?.state == TState.Done) { delay(1200); finish() } }

            OrbitTheme {
                Surface(color = MaterialTheme.colorScheme.background) {
                    Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(20.dp),
                        verticalArrangement = Arrangement.spacedBy(12.dp)) {
                        OrbitTitle("Send to Mac")
                        Text(describe(payload), color = MaterialTheme.colorScheme.onSurfaceVariant)
                        when {
                            mine != null -> {
                                val pct = if (mine.total > 0) (mine.done * 100 / mine.total).toInt() else 0
                                Text("${mine.peer}: ${mine.state.name.lowercase()}" + if (mine.state == TState.Running) " $pct%" else mine.detail.takeIf { it.isNotEmpty() }?.let { " ($it)" }.orEmpty())
                                if (mine.active) OutlinedButton(onClick = { transfers.cancel(mine.id) }) { Text("Cancel") }
                                else Button(onClick = { finish() }) { Text("Close") }
                            }
                            targets.isEmpty() -> {
                                Text(if (shortcutId == null) "No Mac is online." else "The selected Mac is offline.")
                                Text("Open Orbit on your Mac and connect both devices to the same Wi-Fi.")
                                OutlinedButton(onClick = { finish() }) { Text("Cancel") }
                            }
                            else -> {
                                for (m in targets) Button(onClick = { go(m) }, modifier = Modifier.fillMaxWidth()) {
                                    val duplicate = targets.count { it.name == m.name } > 1
                                    Text(if (duplicate) "${m.name} (${m.id.take(8)})" else m.name)
                                }
                                OutlinedButton(onClick = { finish() }) { Text("Cancel") }
                            }
                        }
                    }
                }
            }
        }
    }

    private fun describe(p: DropPayload) = buildList {
        if (p.uris.isNotEmpty()) add(if (p.uris.size == 1) "1 file" else "${p.uris.size} files")
        if (p.text != null) add("text"); if (p.url != null) add("link")
    }.joinToString(", ")

    companion object {
        fun parse(i: Intent): DropPayload? {
            val uris = when (i.action) {
                Intent.ACTION_SEND -> listOfNotNull(IntentCompat.getParcelableExtra(i, Intent.EXTRA_STREAM, Uri::class.java))
                Intent.ACTION_SEND_MULTIPLE -> IntentCompat.getParcelableArrayListExtra(i, Intent.EXTRA_STREAM, Uri::class.java).orEmpty()
                else -> return null
            }
            if (uris.any { it.scheme != "content" }) return null
            val (text, url) = Share.classify(i.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString())
            return DropPayload(uris, text, url).takeIf { uris.isNotEmpty() || text != null || url != null }
        }
    }
}
