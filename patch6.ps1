# patch6.ps1 - rewrite VPN service + QS tile consistently, ASCII only
$ErrorActionPreference = "Stop"
$root = "C:\Users\Gogik\Nextcloud\MyProjects\Rust\tailhapp"
$ktDir = "$root\src-tauri\gen\android\app\src\main\java\com\gogik\tailhapp"

function Write-Code($path, $code) {
    if ((Test-Path $path) -and -not (Test-Path "$path.bak6")) { Copy-Item $path "$path.bak6" }
    [IO.File]::WriteAllText($path, ($code -replace "`r`n", "`n"))
    Write-Host "WROTE   $path" -ForegroundColor Green
}

# ---------- 1. VPN service: persist last profile ----------
$vpnService = @'
package com.gogik.tailhapp

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.net.VpnService
import android.os.Build
import android.os.ParcelFileDescriptor
import android.util.Log
import netcore.Netcore
import java.io.File

class TailHappVpnService : VpnService() {
    companion object {
        const val ACTION_START = "com.gogik.tailhapp.START"
        const val ACTION_STOP = "com.gogik.tailhapp.STOP"
        const val EXTRA_CONFIG = "config"
        const val EXTRA_TS_KEY = "ts_key"
        const val PREFS = "tailhapp"
        const val PREF_LAST_CONFIG = "last_config"
        const val PREF_LAST_KEY = "last_key"
        @Volatile var isRunning = false
            private set
    }

    private var tunPfd: ParcelFileDescriptor? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent == null || intent.action == ACTION_STOP) {
            stopEverything(); return START_NOT_STICKY
        }
        val config = intent.getStringExtra(EXTRA_CONFIG)
        if (config == null) { stopEverything(); return START_NOT_STICKY }
        val tsKey = intent.getStringExtra(EXTRA_TS_KEY) ?: ""

        // remember last profile for the QS tile
        getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
            .putString(PREF_LAST_CONFIG, config)
            .putString(PREF_LAST_KEY, tsKey)
            .apply()

        startForeground(1, buildNotification())
        try {
            val builder = Builder()
                .setSession("GOG // NET-01")
                .setMtu(1500)
                .addAddress("172.19.0.1", 30)
                .addRoute("0.0.0.0", 0)
                .addRoute("::", 0)
                .addDnsServer("1.1.1.1")
                .addDnsServer("100.100.100.100")
                .addDisallowedApplication(packageName)
            if (Build.VERSION.SDK_INT >= 29) builder.setMetered(false)

            tunPfd = builder.establish()
                ?: throw IllegalStateException("establish() == null (VPN permission?)")

            val stateDir = File(filesDir, "tsnet-state").apply { mkdirs() }.absolutePath
            Netcore.startEngine(tunPfd!!.fd.toLong(), config, stateDir, tsKey)
            isRunning = true
        } catch (e: Exception) {
            Log.e("TailHappVpn", "start failed", e)
            stopEverything()
        }
        return START_STICKY
    }

    private fun stopEverything() {
        isRunning = false
        try { Netcore.stopEngine() } catch (e: Exception) { Log.w("TailHappVpn", "stopEngine", e) }
        try { tunPfd?.close() } catch (_: Exception) {}
        tunPfd = null
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    override fun onRevoke() { stopEverything() }
    override fun onDestroy() { stopEverything() }

    private fun buildNotification(): Notification {
        val channelId = "vpn_status"
        if (Build.VERSION.SDK_INT >= 26) {
            val nm = getSystemService(NotificationManager::class.java)
            nm.createNotificationChannel(
                NotificationChannel(channelId, "VPN", NotificationManager.IMPORTANCE_LOW)
            )
        }
        val b = if (Build.VERSION.SDK_INT >= 26) Notification.Builder(this, channelId)
                else @Suppress("DEPRECATION") Notification.Builder(this)
        return b.setContentTitle("GOG // NET-01")
            .setContentText("VPN active")
            .setSmallIcon(android.R.drawable.ic_lock_lock)
            .setOngoing(true)
            .build()
    }
}
'@
Write-Code "$ktDir\TailHappVpnService.kt" $vpnService

# ---------- 2. QS tile: start/stop via intents ----------
$tileService = @'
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
'@
Write-Code "$ktDir\TailHappTileService.kt" $tileService

# ---------- 3. Manifest: ensure tile service declared ----------
$manifest = "$root\src-tauri\gen\android\app\src\main\AndroidManifest.xml"
$mc = [IO.File]::ReadAllText($manifest)
if ($mc.Contains("TailHappTileService")) {
    Write-Host "SKIP    manifest (tile already declared)" -ForegroundColor DarkGray
} else {
    if (-not (Test-Path "$manifest.bak6")) { Copy-Item $manifest "$manifest.bak6" }
    $tileDecl = @'
<service
            android:name=".TailHappTileService"
            android:exported="true"
            android:icon="@mipmap/ic_launcher"
            android:label="GOG NET-01"
            android:permission="android.permission.BIND_QUICK_SETTINGS_TILE">
            <intent-filter>
                <action android:name="android.service.quicksettings.action.QS_TILE" />
            </intent-filter>
        </service>
    </application>
'@
    $tileDecl = $tileDecl -replace "`r`n", "`n"
    $mc = $mc.Replace("    </application>", $tileDecl)
    [IO.File]::WriteAllText($manifest, $mc)
    Write-Host "PATCHED manifest (tile service added)" -ForegroundColor Yellow
}

Write-Host "`nDONE." -ForegroundColor Cyan