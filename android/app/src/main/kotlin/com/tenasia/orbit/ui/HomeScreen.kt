package com.tenasia.orbit.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.PlainTooltip
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TooltipBox
import androidx.compose.material3.TooltipDefaults
import androidx.compose.material3.rememberTooltipState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.tenasia.orbit.R
import dev.chrisbanes.haze.HazeStyle
import dev.chrisbanes.haze.HazeTint
import dev.chrisbanes.haze.hazeEffect
import dev.chrisbanes.haze.hazeSource
import dev.chrisbanes.haze.rememberHazeState
import com.tenasia.orbit.files.TState
import com.tenasia.orbit.files.Transfers
import com.tenasia.orbit.media.CaptureMode
import com.tenasia.orbit.media.DeskControl
import com.tenasia.orbit.media.OrbitControlService
import androidx.compose.ui.platform.LocalContext
import android.content.Intent
import android.provider.Settings
import com.tenasia.orbit.media.MediaStreams
import com.tenasia.orbit.net.Hub
import com.tenasia.orbit.net.Link
import com.tenasia.orbit.net.PairResult
import com.tenasia.orbit.net.Peer
import kotlinx.coroutines.launch
import orbit.protocol.DeviceKind
import orbit.protocol.PairingUri

/** What the "Pair" button on a discovered Mac opened. */
private sealed interface Dialog {
    data class Choose(val peer: Peer) : Dialog
    data class Code(val peer: Peer) : Dialog
    data class Result(val text: String) : Dialog
}

@Composable
fun HomeScreen(hub: Hub, transfers: Transfers, media: MediaStreams, desk: DeskControl, onCapture: (CaptureMode, String, Boolean) -> Unit, onScan: () -> Unit, onSetup: () -> Unit, onSendFiles: () -> Unit) {
    val status by hub.status.collectAsState()
    val peers by hub.peers.collectAsState()
    val moves by transfers.list.collectAsState()
    val stream by media.state.collectAsState()
    val deskMac by desk.enabledMac.collectAsState()
    val context = LocalContext.current
    var nearbyPairing by remember { mutableStateOf(false) }
    var dialog by remember { mutableStateOf<Dialog?>(null) }
    val pairedIds = status.keys
    val nearby = peers.filter { it.kind == DeviceKind.MAC && it.id !in pairedIds }
    val scope = rememberCoroutineScope()

    val colors = MaterialTheme.colorScheme
    val macOnline = status.values.any { it.link == Link.Online }
    val pairingAvailable = status.values.none { it.link != Link.Stopped } && !hub.hasPairedMac()
    val haze = rememberHazeState()
    Box(Modifier.fillMaxSize(), contentAlignment = Alignment.TopCenter) {
        Column(
            Modifier.fillMaxSize().hazeSource(haze).verticalScroll(rememberScrollState()),
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            Column(
                Modifier.widthIn(max = 620.dp).fillMaxWidth()
                    .padding(start = 20.dp, end = 20.dp, top = 24.dp, bottom = 104.dp),
                verticalArrangement = Arrangement.spacedBy(16.dp),
            ) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Box(
                        Modifier.size(48.dp).background(Color(0xFF142F4E), RoundedCornerShape(15.dp)),
                        contentAlignment = Alignment.Center,
                    ) {
                        Image(painterResource(R.drawable.ic_orbit_launcher_foreground), null, Modifier.size(45.dp))
                    }
                    Box(Modifier.weight(1f).padding(start = 12.dp)) {
                        OrbitTitle("Orbit")
                    }
                    SettingsButton(onSetup)
                }
                stream.error?.let { Text(it, color = colors.error) }
                for (s in status.values) {
                    OrbitCard {
                        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(10.dp),
                            verticalAlignment = Alignment.CenterVertically) {
                            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                                Text(s.mac.name, style = MaterialTheme.typography.headlineSmall.copy(letterSpacing = (-.6).sp),
                                    fontWeight = FontWeight.SemiBold, maxLines = 2, overflow = TextOverflow.Ellipsis)
                                Text(macModelName(s.mac.model), style = MaterialTheme.typography.bodyMedium,
                                    color = colors.onSurfaceVariant)
                                val online = s.link == Link.Online
                                Text(label(s.link, s.detail), style = MaterialTheme.typography.labelMedium,
                                    color = if (online) colors.primary else colors.onSurfaceVariant)
                            }
                            Column(horizontalAlignment = Alignment.End) {
                                MacOptions(s.mac.name) { hub.unpair(s.mac.id) }
                                MacIllustration()
                            }
                        }
                        if (s.link == Link.Online && android.os.Build.VERSION.SDK_INT >= 34 &&
                            hub.connection(s.mac.id)?.capabilities?.contains("desk_control") == true) {
                            val sharing = deskMac == s.mac.id
                            OutlinedButton(
                                onClick = {
                                    if (sharing) desk.disable()
                                    else if (OrbitControlService.available) desk.enable(s.mac.id)
                                    else context.startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
                                },
                                modifier = Modifier.fillMaxWidth(),
                                shape = RoundedCornerShape(12.dp),
                            ) {
                                Icon(painterResource(R.drawable.ic_orbit_keyboard), null,
                                    Modifier.padding(end = 8.dp).size(18.dp))
                                Text(if (sharing) "Stop keyboard & mouse sharing" else "Set up keyboard & mouse")
                            }
                            if (sharing) {
                                Text("Choose a screen edge in Orbit on your Mac.",
                                    style = MaterialTheme.typography.bodySmall, color = colors.onSurfaceVariant)
                            }
                        }
                        if (s.link == Link.Online && stream.capture == null) {
                            val caps = hub.connection(s.mac.id)?.capabilities.orEmpty()
                            val audio = "audio_rx" in caps
                            val mirror = "screen_rx" in caps
                            val control = "screen_control_rx" in caps && android.os.Build.VERSION.SDK_INT >= 34
                            if (audio) {
                                FilledTonalButton(
                                    onClick = { onCapture(CaptureMode.AUDIO, s.mac.id, false) },
                                    modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp),
                                    shape = RoundedCornerShape(12.dp),
                                ) {
                                    Icon(painterResource(R.drawable.ic_orbit_audio), null,
                                        Modifier.padding(end = 8.dp).size(20.dp))
                                    Text("Send Audio to Mac", fontWeight = FontWeight.SemiBold)
                                }
                            }
                            if (mirror || control) {
                                HorizontalDivider(color = colors.outlineVariant.copy(alpha = .65f))
                                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                    if (mirror) MacAction("Mirror", R.drawable.ic_orbit_display, Modifier.weight(1f)) {
                                        onCapture(CaptureMode.SCREEN, s.mac.id, false)
                                    }
                                    if (control) MacAction("Control", R.drawable.ic_orbit_control, Modifier.weight(1f)) {
                                        onCapture(CaptureMode.SCREEN, s.mac.id, true)
                                    }
                                }
                            }
                        }
                    }
                }

                stream.capture?.let { mode ->
                    OrbitCard {
                        OrbitSection(if (mode == CaptureMode.AUDIO) "Sending audio to ${stream.captureMac}" else "Mirroring to ${stream.captureMac}")
                        OutlinedButton(onClick = { media.stopCapture() }) {
                            Text(if (mode == CaptureMode.AUDIO) "Stop sending audio" else "Stop sharing")
                        }
                    }
                }
                stream.playingMac?.let { mac ->
                    OrbitCard {
                            OrbitSection("Playing audio from $mac")
                            OutlinedButton(onClick = { media.stopPlayback() }) { Text("Stop Mac audio") }
                    }
                }
                if (moves.isNotEmpty()) OrbitSection("Transfers")
                for (t in moves) {
                    OrbitCard {
                        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                            Column(Modifier.weight(1f)) {
                                Text(t.title, style = MaterialTheme.typography.titleSmall)
                                Text("${if (t.outgoing) "To" else "From"} ${t.peer}",
                                    style = MaterialTheme.typography.bodySmall, color = colors.onSurfaceVariant)
                                val pct = if (t.total > 0) " ${t.done * 100 / t.total}%" else ""
                                Text(t.state.name + (if (t.state == TState.Running) pct else "") + t.detail.takeIf { it.isNotEmpty() }?.let { " ($it)" }.orEmpty(),
                                    style = MaterialTheme.typography.labelMedium, color = colors.onSurfaceVariant)
                            }
                            if (t.active) TextButton(onClick = { transfers.cancel(t.id) }) { Text("Cancel") }
                        }
                        if (t.state == TState.Running && t.total > 0) {
                            LinearProgressIndicator(progress = { (t.done.toFloat() / t.total).coerceIn(0f, 1f) },
                                modifier = Modifier.fillMaxWidth())
                        }
                    }
                }
                if (pairingAvailable) OrbitCard {
                    OrbitSection("Pair your Mac")
                    if (nearby.isEmpty()) Text("Open Orbit on your Mac and choose Pair a Device to make it discoverable.",
                        style = MaterialTheme.typography.bodyMedium, color = colors.onSurfaceVariant)
                    for (p in nearby) {
                        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween,
                            verticalAlignment = Alignment.CenterVertically) {
                            Column(Modifier.weight(1f)) {
                                Text(p.name, style = MaterialTheme.typography.titleSmall)
                                Text(p.id.take(8), style = MaterialTheme.typography.labelSmall, color = colors.onSurfaceVariant)
                            }
                            Button(onClick = { dialog = Dialog.Choose(p) }) { Text("Pair") }
                        }
                    }
                    if (android.os.Build.VERSION.SDK_INT >= 31) {
                        OutlinedButton(onClick = { nearbyPairing = true }) { Text("Pair with Bluetooth") }
                    }
                }
            }
        }

        val outer = RoundedCornerShape(32.dp)
        val inner = RoundedCornerShape(22.dp)
        val glass = remember(colors.surface) {
            HazeStyle(
                blurRadius = 30.dp,
                backgroundColor = colors.background,
                tint = HazeTint(colors.surface.copy(alpha = .58f)),
                fallbackTint = HazeTint(colors.surface.copy(alpha = .95f)),
            )
        }
        Row(
            Modifier.align(Alignment.BottomCenter).padding(horizontal = 16.dp, vertical = 12.dp)
                .widthIn(max = 580.dp).fillMaxWidth()
                .shadow(6.dp, outer).clip(outer)
                .hazeEffect(state = haze, style = glass)
                .border(1.dp, colors.outlineVariant, outer).padding(10.dp),
            horizontalArrangement = Arrangement.spacedBy(8.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Button(onClick = onSendFiles, enabled = macOnline, shape = inner,
                modifier = Modifier.weight(1f).heightIn(min = 48.dp)) {
                Icon(painterResource(R.drawable.ic_orbit_send), null,
                    Modifier.padding(end = 7.dp).offset(x = .75.dp, y = (-.5).dp).size(19.dp))
                Text("Send Files", fontWeight = FontWeight.SemiBold)
            }
            if (pairingAvailable) {
                FilledTonalButton(onClick = onScan, shape = inner, modifier = Modifier.heightIn(min = 48.dp)) {
                    Icon(painterResource(R.drawable.ic_orbit_scan), null, Modifier.padding(end = 6.dp).size(18.dp))
                    Text("Scan QR", fontWeight = FontWeight.SemiBold)
                }
            }
        }
    }

    if (nearbyPairing) NearbyPairing(hub) { nearbyPairing = false }

    when (val d = dialog) {
        is Dialog.Choose -> AlertDialog(
            onDismissRequest = { dialog = null }, title = { Text("Pair with ${d.peer.name}") },
            text = { Text("Scan the QR code on the Mac, or type the 6-digit code it shows.") },
            confirmButton = { Button(onClick = { dialog = null; onScan() }) { Text("Scan QR") } },
            dismissButton = { OutlinedButton(onClick = { dialog = Dialog.Code(d.peer) }) { Text("Enter code") } },
        )
        is Dialog.Code -> CodeDialog(d.peer, onCancel = { dialog = null }) { code ->
            scope.launch { dialog = Dialog.Result(result(hub.pair(d.peer, code))) }
        }
        is Dialog.Result -> AlertDialog(onDismissRequest = { dialog = null }, text = { Text(d.text) }, confirmButton = { TextButton(onClick = { dialog = null }) { Text("OK") } })
        null -> {}
    }
}

private fun macModelName(model: String?) = when (model) {
    "Mac16,12" -> "MacBook Air · 13-inch · M4"
    "Mac16,13" -> "MacBook Air · 15-inch · M4"
    null -> "Mac"
    else -> "Mac · $model"
}

@Composable
private fun MacIllustration() {
    val colors = MaterialTheme.colorScheme
    Box(
        Modifier.size(width = 90.dp, height = 62.dp)
            .background(Brush.linearGradient(listOf(colors.primaryContainer, colors.surfaceVariant)), RoundedCornerShape(12.dp)),
        contentAlignment = Alignment.Center,
    ) {
        Icon(painterResource(R.drawable.ic_orbit_macbook), null, Modifier.size(48.dp), colors.onPrimaryContainer)
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun SettingsButton(onClick: () -> Unit) {
    TooltipBox(
        positionProvider = TooltipDefaults.rememberPlainTooltipPositionProvider(),
        tooltip = { PlainTooltip { Text("Settings") } },
        state = rememberTooltipState(),
    ) {
        FilledTonalIconButton(onClick = onClick, modifier = Modifier.size(48.dp)) {
            Icon(painterResource(R.drawable.ic_orbit_settings), "Settings")
        }
    }
}

@Composable
private fun MacAction(label: String, icon: Int, modifier: Modifier, onClick: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    Surface(
        onClick = onClick,
        modifier = modifier.heightIn(min = 68.dp),
        shape = RoundedCornerShape(12.dp),
        color = colors.surfaceVariant,
        contentColor = colors.onSurface,
    ) {
        Column(
            Modifier.fillMaxWidth().padding(horizontal = 3.dp, vertical = 9.dp),
            verticalArrangement = Arrangement.spacedBy(5.dp, Alignment.CenterVertically),
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            Icon(painterResource(icon), null, Modifier.size(22.dp), tint = colors.primary)
            Text(label, style = MaterialTheme.typography.labelMedium, fontWeight = FontWeight.SemiBold,
                textAlign = TextAlign.Center)
        }
    }
}

@Composable
private fun MacOptions(name: String, onUnpair: () -> Unit) {
    var expanded by remember { mutableStateOf(false) }
    Box {
        IconButton(onClick = { expanded = true }) {
            Icon(painterResource(R.drawable.ic_orbit_more), "Options for $name")
        }
        DropdownMenu(expanded, onDismissRequest = { expanded = false }) {
            DropdownMenuItem(text = { Text("Unpair") }, onClick = {
                expanded = false
                onUnpair()
            })
        }
    }
}

@Composable
private fun CodeDialog(peer: Peer, onCancel: () -> Unit, onSubmit: (String) -> Unit) {
    var code by remember { mutableStateOf("") }
    var busy by remember { mutableStateOf(false) }
    AlertDialog(
        onDismissRequest = onCancel, title = { Text("Code for ${peer.name}") },
        text = {
            OutlinedTextField(code, { if (it.length <= 6 && it.all(Char::isDigit)) code = it }, singleLine = true, enabled = !busy,
                label = { Text("6-digit code") }, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.NumberPassword),
                textStyle = MaterialTheme.typography.headlineSmall.copy(fontWeight = FontWeight.SemiBold, letterSpacing = (-.7).sp))
        },
        confirmButton = { Button(enabled = code.length == 6 && !busy, onClick = { busy = true; onSubmit(code) }) { Text(if (busy) "Pairing" else "Pair") } },
        dismissButton = { TextButton(onClick = onCancel) { Text("Cancel") } },
    )
}

/** Pairing from a scanned QR; shows the outcome in a dialog. */
@Composable
fun QrPairing(hub: Hub, text: String, onDone: () -> Unit) {
    var message by remember(text) { mutableStateOf<String?>(null) }
    val uri = remember(text) { PairingUri.parse(text.trim()) }
    androidx.compose.runtime.LaunchedEffect(text) {
        message = if (uri == null) "That is not an Orbit pairing code." else result(hub.pair(uri))
    }
    AlertDialog(onDismissRequest = {}, text = { Text(message ?: "Pairing") },
        confirmButton = { if (message != null) TextButton(onClick = onDone) { Text("OK") } })
}

internal fun result(r: PairResult) = when (r) {
    is PairResult.Ok -> "Paired with ${r.mac.name}."
    is PairResult.Failed -> "Pairing failed: ${r.reason}"
}

private fun label(l: Link, detail: String) = when (l) {
    Link.Online -> "Online"
    Link.Searching -> "Searching"
    Link.Connecting -> "Connecting"
    Link.Waiting -> "Reconnecting ($detail)"
    Link.Stopped -> "Stopped: $detail"
}
