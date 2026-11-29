package com.tenasia.orbit.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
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
fun HomeScreen(hub: Hub, header: @Composable () -> Unit, onScan: () -> Unit, onSetup: () -> Unit) {
    val status by hub.status.collectAsState()
    val peers by hub.peers.collectAsState()
    var dialog by remember { mutableStateOf<Dialog?>(null) }
    val pairedIds = status.keys
    val nearby = peers.filter { it.kind == DeviceKind.MAC && it.id !in pairedIds }
    val scope = rememberCoroutineScope()

    Column(Modifier.verticalScroll(rememberScrollState()).padding(24.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        header()
        Text(hub.summary(status.values))
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Button(onClick = onScan) { Text("Scan QR") }
            OutlinedButton(onClick = onSetup) { Text("Setup") }
        }
        Text("Paired Macs")
        if (status.isEmpty()) Text("None yet.")
        for (s in status.values) {
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                Column(Modifier.weight(1f)) { Text(s.mac.name); Text(label(s.link, s.detail)) }
                TextButton(onClick = { hub.unpair(s.mac.id) }) { Text("Unpair") }
            }
        }
        Text("Macs nearby")
        if (nearby.isEmpty()) Text("Searching. On the Mac, open Orbit and choose Pair.")
        for (p in nearby) {
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                Column(Modifier.weight(1f)) { Text(p.name); Text("id ${p.id.take(8)}") } // two Macs can share a name
                Button(onClick = { dialog = Dialog.Choose(p) }) { Text("Pair") }
            }
        }
    }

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

@Composable
private fun CodeDialog(peer: Peer, onCancel: () -> Unit, onSubmit: (String) -> Unit) {
    var code by remember { mutableStateOf("") }
    var busy by remember { mutableStateOf(false) }
    AlertDialog(
        onDismissRequest = onCancel, title = { Text("Code for ${peer.name}") },
        text = {
            OutlinedTextField(code, { if (it.length <= 6 && it.all(Char::isDigit)) code = it }, singleLine = true, enabled = !busy,
                label = { Text("6-digit code") }, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.NumberPassword))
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

private fun result(r: PairResult) = when (r) {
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
