package com.tenasia.orbit.ui

import android.content.ActivityNotFoundException
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.PowerManager
import android.provider.Settings

/** Settings screens the ROMs hide behind vendor apps. Best effort: any can be missing or not exported on a given ROM version. */
object Vendor {
    // iQOO/vivo (OriginOS): background start-up manager, then the permission manager, then iManager's whitelist.
    // Lenovo ZUI: Safe Center. Class names come from community reports and are unverified across ROM versions.
    val autostart = listOf(
        ComponentName("com.vivo.permissionmanager", "com.vivo.permissionmanager.activity.BgStartUpManagerActivity"),
        ComponentName("com.iqoo.secure", "com.iqoo.secure.ui.phoneoptimize.BgStartUpManager"),
        ComponentName("com.iqoo.secure", "com.iqoo.secure.ui.phoneoptimize.AddWhiteListActivity"),
        ComponentName("com.vivo.permissionmanager", "com.vivo.permissionmanager.activity.PurviewTabActivity"),
        ComponentName("com.zui.safecenter", "com.lenovo.safecenter.MainTab.LeSafeMainActivity"),
    )

    /** Opens the first vendor autostart screen that exists, else the app's own details page. Returns what it opened. */
    fun openAutostart(context: Context): String {
        for (c in autostart) {
            try {
                context.startActivity(Intent().setComponent(c).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                return c.flattenToShortString()
            } catch (_: ActivityNotFoundException) {
            } catch (_: SecurityException) { }
        }
        context.startActivity(appDetails(context))
        return "app details"
    }

    fun appDetails(context: Context) =
        Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:${context.packageName}")).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)

    fun ignoringBatteryOptimizations(context: Context) =
        context.getSystemService(PowerManager::class.java).isIgnoringBatteryOptimizations(context.packageName)

    /** The system's one-tap exemption request; the plain optimization list if that cannot be opened. */
    fun requestBatteryExemption(context: Context) {
        try {
            context.startActivity(Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, Uri.parse("package:${context.packageName}")))
        } catch (_: ActivityNotFoundException) {
            context.startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
        }
    }
}
