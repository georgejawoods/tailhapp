package com.gogik.tailhapp

import android.content.Context
import android.content.Intent
import android.os.Handler
import android.os.Looper
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService
import androidx.core.content.ContextCompat

class TailHappTileService : TileService() {

    override fun onStartListening() {
        super.onStartListening()
        updateTile()
    }

    override fun onClick() {
        super.onClick()
        if (TailHappVpnService.isRunning) {
            val i = Intent(this, TailHappVpnService::class.java).apply {
                action = TailHappVpnService.ACTION_STOP
            }
            startService(i)
        } else {
            val prefs = getSharedPreferences(TailHappVpnService.PREFS, Context.MODE_PRIVATE)
            val cfg = prefs.getString(TailHappVpnService.PREF_LAST_CONFIG, null)
            if (cfg != null) {
                val i = Intent(this, TailHappVpnService::class.java).apply {
                    action = TailHappVpnService.ACTION_START
                    putExtra(TailHappVpnService.EXTRA_CONFIG, cfg)
                    putExtra(TailHappVpnService.EXTRA_TS_KEY,
                        prefs.getString(TailHappVpnService.PREF_LAST_KEY, "") ?: "")
                }
                ContextCompat.startForegroundService(this, i)
            }
        }
        // state settles asynchronously; refresh shortly after
        Handler(Looper.getMainLooper()).postDelayed({ updateTile() }, 1200)
    }

    private fun updateTile() {
        val tile = qsTile ?: return
        tile.state = if (TailHappVpnService.isRunning) Tile.STATE_ACTIVE else Tile.STATE_INACTIVE
        tile.label = "GOG NET-01"
        tile.updateTile()
    }
}