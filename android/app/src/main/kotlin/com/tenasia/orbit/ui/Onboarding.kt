package com.tenasia.orbit.ui

import android.Manifest
import android.content.pm.PackageManager
import android.os.Build
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner

@Composable
fun Onboarding(onDone: () -> Unit) {
    val context = LocalContext.current
    var tick by remember { mutableIntStateOf(0) } // bumped on resume so the status rows re-read the system state
    val owner = LocalLifecycleOwner.current
    DisposableEffect(owner) {
        val o = LifecycleEventObserver { _, e -> if (e == Lifecycle.Event.ON_RESUME) tick++ }
        owner.lifecycle.addObserver(o); onDispose { owner.lifecycle.removeObserver(o) }
    }
    val notifPermission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { tick++ }
    val notifOk = remember(tick) { Build.VERSION.SDK_INT < 33 || ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED }
    val batteryOk = remember(tick) { Vendor.ignoringBatteryOptimizations(context) }

    Column(Modifier.verticalScroll(rememberScrollState()).padding(24.dp), verticalArrangement = Arrangement.spacedBy(20.dp)) {
        Text("Keep Orbit connected")
        Text("Phone makers stop background apps aggressively. These steps keep Orbit's connection to your Mac alive. Each one opens a system screen where you decide.")
        Step("1. Notifications", if (notifOk) "Allowed" else "Not allowed",
            "Orbit shows a small ongoing notification with the connection state. Without it some ROMs stop the service sooner.") {
            if (!notifOk && Build.VERSION.SDK_INT >= 33) Button(onClick = { notifPermission.launch(Manifest.permission.POST_NOTIFICATIONS) }) { Text("Allow notifications") }
        }
        Step("2. Battery", if (batteryOk) "Unrestricted" else "Optimized", "Exempt Orbit from battery optimization so Doze does not cut the connection.") {
            if (!batteryOk) Button(onClick = { Vendor.requestBatteryExemption(context) }) { Text("Allow background activity") }
        }
        Step("3. Autostart", "Cannot be read", "iQOO/vivo and Lenovo keep a separate autostart list. Opens that screen if this ROM has one, otherwise Orbit's app details.") {
            OutlinedButton(onClick = { Vendor.openAutostart(context) }) { Text("Open autostart settings") }
        }
        Step("4. Lock in Recents", "Manual", "Open Recents, then long-press (or tap the menu on) the Orbit card and choose Lock. Locked apps survive \"clear all\".") {}
        Button(onClick = onDone, modifier = Modifier.fillMaxWidth()) { Text("Done") }
    }
}

@Composable
private fun Step(title: String, state: String, body: String, action: @Composable () -> Unit) {
    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) { Text(title); Text(state) }
        Text(body)
        action()
    }
}
