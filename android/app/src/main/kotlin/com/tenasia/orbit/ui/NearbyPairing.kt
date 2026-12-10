package com.tenasia.orbit.ui

import android.Manifest
import android.content.pm.PackageManager
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.input.KeyboardType
import com.tenasia.orbit.net.BluetoothMac
import com.tenasia.orbit.net.Hub
import com.tenasia.orbit.net.readBluetoothEndpoint
import com.tenasia.orbit.net.scanForBluetoothMacs
import kotlinx.coroutines.flow.catch
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import orbit.protocol.PairingUri

@Composable
internal fun NearbyPairing(hub: Hub, close: () -> Unit) {
    val context = LocalContext.current
    val permissions = remember { arrayOf(Manifest.permission.BLUETOOTH_SCAN, Manifest.permission.BLUETOOTH_CONNECT) }
    var scanning by remember { mutableStateOf(false) }
    var results by remember { mutableStateOf(emptyMap<android.bluetooth.BluetoothDevice, BluetoothMac>()) }
    var selected by remember { mutableStateOf<BluetoothMac?>(null) }
    var endpoint by remember { mutableStateOf<PairingUri?>(null) }
    var message by remember { mutableStateOf("Opening Bluetooth…") }
    var code by remember { mutableStateOf("") }
    var busy by remember { mutableStateOf(false) }
    var finished by remember { mutableStateOf(false) }
    val scope = rememberCoroutineScope()
    val permissionRequest = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { grants ->
        scanning = permissions.all { grants[it] == true }
        if (!scanning) message = "Allow Nearby devices to pair by Bluetooth. QR pairing is also available."
    }

    LaunchedEffect(Unit) {
        if (permissions.all { context.checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED }) scanning = true
        else permissionRequest.launch(permissions)
    }
    LaunchedEffect(scanning, selected) {
        if (scanning && selected == null) {
            message = "On the Mac, open Orbit’s pairing panel and choose Show on Bluetooth."
            withTimeoutOrNull(25_000) {
                scanForBluetoothMacs(context).catch { message = it.message ?: "Bluetooth search failed." }.collect {
                    results = results + (it.device to it)
                }
            }
            scanning = false
            if (results.isEmpty() && message.startsWith("On the Mac")) message = "No Mac found. Open pairing on the Mac and try again."
        }
    }
    LaunchedEffect(selected) {
        val mac = selected ?: return@LaunchedEffect
        message = "Reading the Mac’s Wi-Fi address…"
        endpoint = try {
            readBluetoothEndpoint(context, mac.device)
        } catch (_: SecurityException) {
            null
        }
        if (endpoint == null) message = "Couldn’t read the Mac’s address. Keep its pairing panel open and try again."
    }

    val hint = endpoint
    AlertDialog(
        onDismissRequest = { if (!busy) close() },
        title = { Text("Pair nearby") },
        text = {
            Column {
                when {
                    finished -> Text(message)
                    hint != null -> {
                        Text("Check that this Mac ID matches the one Orbit shows on the Mac, then enter its code.")
                        Text(hint.fp.take(16).uppercase())
                        OutlinedTextField(code, { if (it.length <= 6 && it.all { digit -> digit in '0'..'9' }) code = it },
                            enabled = !busy, label = { Text("6-digit code") }, singleLine = true,
                            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.NumberPassword))
                    }
                    else -> {
                        Text(message)
                        if (selected == null) for (mac in results.values) {
                            TextButton(onClick = { selected = mac; scanning = false }) { Text(mac.name) }
                        }
                    }
                }
            }
        },
        confirmButton = {
            when {
                finished -> TextButton(onClick = close) { Text("Done") }
                hint != null -> Button(enabled = code.length == 6 && !busy, onClick = {
                    busy = true
                    scope.launch {
                        message = result(hub.pairNearby(hint.copy(code = code)))
                        busy = false
                        finished = true
                    }
                }) { Text(if (busy) "Pairing…" else "ID matches • Pair") }
                !scanning && selected == null -> TextButton(onClick = {
                    results = emptyMap()
                    if (permissions.all { context.checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED }) scanning = true
                    else permissionRequest.launch(permissions)
                }) { Text("Search again") }
                selected != null && message.startsWith("Couldn’t") -> TextButton(onClick = { selected = null; scanning = true }) {
                    Text("Search again")
                }
            }
        },
        dismissButton = { if (!finished) TextButton(onClick = close, enabled = !busy) { Text("Cancel") } },
    )
}
