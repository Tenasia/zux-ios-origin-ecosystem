package com.tenasia.orbit.service

import android.annotation.SuppressLint
import android.app.PendingIntent
import android.content.Intent
import android.os.Build
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService
import com.tenasia.orbit.ui.QuickDropActivity

/** Quick Settings tile "Drop to Mac": opens [QuickDropActivity] (screenshot or text). Adding the tile to the panel is the user's step. */
class DropTile : TileService() {
    override fun onStartListening() { qsTile?.apply { state = Tile.STATE_INACTIVE; updateTile() } }

    @SuppressLint("StartActivityAndCollapseDeprecated") // Only used below API 34.
    @Suppress("DEPRECATION")
    override fun onClick() {
        val i = Intent(this, QuickDropActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        if (Build.VERSION.SDK_INT >= 34) startActivityAndCollapse(PendingIntent.getActivity(this, 0, i, PendingIntent.FLAG_IMMUTABLE)) else startActivityAndCollapse(i)
    }
}
