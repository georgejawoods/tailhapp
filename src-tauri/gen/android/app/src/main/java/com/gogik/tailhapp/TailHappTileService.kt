package com.gogik.tailhapp

import android.content.Intent
import android.net.VpnService
import android.os.Build
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService
import androidx.annotation.RequiresApi

@RequiresApi(Build.VERSION_CODES.N)
class TailHappTileService : TileService() {

    override fun onStartListening() {
        super.onStartListening()
        updateTileState()
    }

    override fun onClick() {
        super.onClick()
        if (TailHappVpnService.isRunning) {
            TailHappVpnService.stopNow(this)
            qsTile?.apply {
                state = Tile.STATE_INACTIVE
                subtitle = "Отключено"
                updateTile()
            }
        } else {
            // Если права VPN ещё не выданы или конфиг не сохранён — открываем приложение
            if (VpnService.prepare(this) != null || !TailHappVpnService.startLastProfile(this)) {
                val launchIntent = Intent(this, MainActivity::class.java).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                startActivityAndCollapse(launchIntent)
                return
            }
            qsTile?.apply {
                state = Tile.STATE_ACTIVE
                subtitle = "Подключено"
                updateTile()
            }
        }
    }

    private fun updateTileState() {
        qsTile?.apply {
            if (TailHappVpnService.isRunning) {
                state = Tile.STATE_ACTIVE
                subtitle = "Подключено"
            } else {
                state = Tile.STATE_INACTIVE
                subtitle = "Отключено"
            }
            updateTile()
        }
    }
}
