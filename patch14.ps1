# patch14.ps1 - notification STOP action, background persistence, permissions. ASCII only.
$ErrorActionPreference = "Stop"
$root = "C:\Users\Gogik\Nextcloud\MyProjects\Rust\tailhapp"
$ktDir = "$root\src-tauri\gen\android\app\src\main\java\com\gogik\tailhapp"

function Write-Code($p, $code) {
    if ((Test-Path $p) -and -not (Test-Path "$p.bak14")) { Copy-Item $p "$p.bak14" }
    [IO.File]::WriteAllText($p, ($code -replace "`r`n", "`n"))
    Write-Host "WROTE   $p" -ForegroundColor Green
}

# ============ 1. VPN service: actionable notification + persistence ============
$vpnService = @'
package com.gogik.tailhapp

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.VpnService
import android.os.Build
import android.os.Handler
import android.os.Looper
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
        const val NOTIF_ID = 1
        @Volatile var isRunning = false
            private set
    }

    private var tunPfd: ParcelFileDescriptor? = null
    private val handler = Handler(Looper.getMainLooper())
    private var rebindRunnable: Runnable? = null
    private var netCallback: ConnectivityManager.NetworkCallback? = null
    private var statusRunnable: Runnable? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent != null && intent.action == ACTION_STOP) {
            stopEverything(); return START_NOT_STICKY
        }
        val prefs = getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        // null intent = system restart (START_STICKY / Always-on VPN)
        val config = intent?.getStringExtra(EXTRA_CONFIG)
            ?: prefs.getString(PREF_LAST_CONFIG, null)
        if (config == null) { stopEverything(); return START_NOT_STICKY }
        val tsKey = intent?.getStringExtra(EXTRA_TS_KEY)
            ?: prefs.getString(PREF_LAST_KEY, "") ?: ""

        prefs.edit()
            .putString(PREF_LAST_CONFIG, config)
            .putString(PREF_LAST_KEY, tsKey)
            .apply()

        startForeground(NOTIF_ID, buildNotification("VPN active"))
        try {
            val builder = Builder()
                .setSession("GOG // NET-01")
                .setMtu(1500)
                .setBlocking(true)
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
            registerNetCallback()
            startNotifUpdater()
        } catch (e: Exception) {
            Log.e("TailHappVpn", "start failed", e)
            stopEverything()
        }
        return START_STICKY
    }

    // ---- notification with STOP action; tap opens the app ----
    private fun buildNotification(text: String): Notification {
        val channelId = "vpn_status"
        if (Build.VERSION.SDK_INT >= 26) {
            val nm = getSystemService(NotificationManager::class.java)
            nm.createNotificationChannel(
                NotificationChannel(channelId, "VPN", NotificationManager.IMPORTANCE_LOW)
            )
        }

        val openIntent = PendingIntent.getActivity(
            this, 0,
            Intent(this, MainActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val stopIntent = PendingIntent.getService(
            this, 1,
            Intent(this, TailHappVpnService::class.java).apply { action = ACTION_STOP },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        val b = if (Build.VERSION.SDK_INT >= 26) Notification.Builder(this, channelId)
                else @Suppress("DEPRECATION") Notification.Builder(this)
        return b.setContentTitle("GOG // NET-01")
            .setContentText(text)
            .setSmallIcon(android.R.drawable.ic_lock_lock)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setContentIntent(openIntent)
            .addAction(
                android.R.drawable.ic_menu_close_clear_cancel,
                "DISCONNECT",
                stopIntent
            )
            .build()
    }

    // Refresh notification text with TS status every 5s (no UI needed)
    private fun startNotifUpdater() {
        if (statusRunnable != null) return
        val r = object : Runnable {
            override fun run() {
                if (!isRunning) return
                try {
                    val raw = Netcore.getStatus()
                    val obj = org.json.JSONObject(raw)
                    val state = obj.optString("state", "off")
                    val ip = obj.optString("ip", "")
                    val text = when {
                        state == "running" && ip.isNotEmpty() -> "ONLINE // TS $ip"
                        state == "running" -> "ONLINE // TS warming up"
                        state == "starting" -> "STARTING..."
                        state == "error" -> "TS ERROR // VPN via proxy only"
                        else -> "VPN active // TS off"
                    }
                    val nm = getSystemService(NotificationManager::class.java)
                    nm.notify(NOTIF_ID, buildNotification(text))
                } catch (_: Throwable) {}
                handler.postDelayed(this, 5000)
            }
        }
        statusRunnable = r
        handler.postDelayed(r, 5000)
    }

    // ---- reconnect on network change ----
    private fun registerNetCallback() {
        if (netCallback != null) return
        val cm = getSystemService(ConnectivityManager::class.java) ?: return
        val cb = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) { scheduleRebind() }
            override fun onLost(network: Network) { scheduleRebind() }
            override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) {
                scheduleRebind()
            }
        }
        try {
            cm.registerNetworkCallback(
                NetworkRequest.Builder()
                    .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                    .build(),
                cb
            )
            netCallback = cb
        } catch (e: Exception) {
            Log.w("TailHappVpn", "registerNetworkCallback failed", e)
        }
    }

    private fun scheduleRebind() {
        rebindRunnable?.let { handler.removeCallbacks(it) }
        val r = Runnable {
            if (isRunning) {
                // reflection: works with old AARs lacking notifyNetworkChange too
                try {
                    Netcore::class.java.getMethod("notifyNetworkChange").invoke(null)
                } catch (t: Throwable) {
                    Log.w("TailHappVpn", "notifyNetworkChange unavailable", t)
                }
            }
        }
        rebindRunnable = r
        handler.postDelayed(r, 1500)
    }

    private fun stopEverything() {
        isRunning = false
        rebindRunnable?.let { handler.removeCallbacks(it) }
        statusRunnable?.let { handler.removeCallbacks(it) }
        statusRunnable = null
        netCallback?.let {
            try { getSystemService(ConnectivityManager::class.java)?.unregisterNetworkCallback(it) }
            catch (_: Exception) {}
        }
        netCallback = null
        try { Netcore.stopEngine() } catch (e: Throwable) { Log.w("TailHappVpn", "stopEngine", e) }
        try { tunPfd?.close() } catch (_: Exception) {}
        tunPfd = null
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    override fun onRevoke() { stopEverything() }
    override fun onDestroy() { stopEverything() }

    // Swiping the app from recents must NOT kill the VPN
    override fun onTaskRemoved(rootIntent: Intent?) {
        Log.i("TailHappVpn", "task removed - service keeps running")
        // do not call super's default stop behavior; just keep going
    }
}
'@
Write-Code "$ktDir\TailHappVpnService.kt" $vpnService

# ============ 2. MainActivity: notification + battery permissions ============
$mainActivity = @'
package com.gogik.tailhapp

import android.Manifest
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.net.VpnService
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import android.provider.Settings
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.content.ContextCompat
import netcore.Netcore

class MainActivity : TauriActivity() {
    private var pendingConfig: String? = null
    private var pendingKey: String? = null

    private val vpnPermission =
        registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
            if (result.resultCode == RESULT_OK) launchVpnService()
            else { pendingConfig = null; pendingKey = null }
        }

    override fun onCreate(savedInstanceState: Bundle?) {
        enableEdgeToEdge()
        super.onCreate(savedInstanceState)
        instance = this
        handlePendingIntent(intent)
        ensurePermissions()
    }

    private fun ensurePermissions() {
        // Android 13+: notifications (otherwise the foreground notif is hidden)
        if (Build.VERSION.SDK_INT >= 33 &&
            ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS)
                != PackageManager.PERMISSION_GRANTED
        ) {
            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1001)
        }
        // Battery optimization exemption: keep the process alive in background
        try {
            val pm = getSystemService(PowerManager::class.java)
            if (pm != null && !pm.isIgnoringBatteryOptimizations(packageName)) {
                val i = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS).apply {
                    data = Uri.parse("package:$packageName")
                }
                startActivity(i)
            }
        } catch (_: Exception) {}
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handlePendingIntent(intent)
    }

    override fun onDestroy() {
        if (instance === this) instance = null
        super.onDestroy()
    }

    private fun handlePendingIntent(i: Intent?) {
        val cfg = i?.getStringExtra(EXTRA_PENDING_CONFIG) ?: return
        val key = i.getStringExtra(EXTRA_PENDING_KEY) ?: ""
        i.removeExtra(EXTRA_PENDING_CONFIG)
        i.removeExtra(EXTRA_PENDING_KEY)
        startVpnFlow(cfg, key)
    }

    private fun startVpnFlow(config: String, key: String) {
        pendingConfig = config; pendingKey = key
        val prep = VpnService.prepare(this)
        if (prep != null) vpnPermission.launch(prep) else launchVpnService()
    }

    private fun launchVpnService() {
        val i = Intent(this, TailHappVpnService::class.java).apply {
            action = TailHappVpnService.ACTION_START
            putExtra(TailHappVpnService.EXTRA_CONFIG, pendingConfig)
            putExtra(TailHappVpnService.EXTRA_TS_KEY, pendingKey)
        }
        ContextCompat.startForegroundService(this, i)
    }

    companion object {
        private const val EXTRA_PENDING_CONFIG = "pending_config"
        private const val EXTRA_PENDING_KEY = "pending_key"

        @Volatile private var instance: MainActivity? = null

        @JvmStatic
        fun startVpnFromRust(context: Context, configJson: String, tsKey: String) {
            val act = instance
            if (act != null) {
                act.runOnUiThread { act.startVpnFlow(configJson, tsKey) }
            } else {
                val i = Intent(context, MainActivity::class.java).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    putExtra(EXTRA_PENDING_CONFIG, configJson)
                    putExtra(EXTRA_PENDING_KEY, tsKey)
                }
                context.startActivity(i)
            }
        }

        @JvmStatic
        fun stopVpnFromRust(context: Context) {
            val i = Intent(context, TailHappVpnService::class.java).apply {
                action = TailHappVpnService.ACTION_STOP
            }
            context.startService(i)
        }

        @JvmStatic
        fun openLockdownSettingsFromRust(context: Context) {
            try {
                val i = Intent("android.net.vpn.SETTINGS").apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                context.startActivity(i)
            } catch (e: Exception) {
                val i = Intent(Settings.ACTION_SETTINGS).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                context.startActivity(i)
            }
        }

        @JvmStatic
        fun isVpnRunningFromRust(): Boolean = TailHappVpnService.isRunning

        @JvmStatic
        fun getTsStatusFromRust(): String =
            try { Netcore.getStatus() } catch (e: Throwable) { "{\"state\":\"off\"}" }
    }
}
'@
Write-Code "$ktDir\MainActivity.kt" $mainActivity

# ============ 3. Manifest: stopWithTask=false + battery permission ============
$manifest = "$root\src-tauri\gen\android\app\src\main\AndroidManifest.xml"
$mc = [IO.File]::ReadAllText($manifest)
$changed = $false
if ($mc -notmatch "stopWithTask") {
    $mc = $mc.Replace('android:name=".TailHappVpnService"', "android:name=`".TailHappVpnService`"`n            android:stopWithTask=`"false`"")
    $changed = $true
}
if ($mc -notmatch "REQUEST_IGNORE_BATTERY_OPTIMIZATIONS") {
    $mc = $mc.Replace('<uses-permission android:name="android.permission.INTERNET" />', "<uses-permission android:name=`"android.permission.INTERNET`" />`n    <uses-permission android:name=`"android.permission.REQUEST_IGNORE_BATTERY_OPTIMIZATIONS`" />")
    $changed = $true
}
if ($changed) {
    if (-not (Test-Path "$manifest.bak14")) { Copy-Item $manifest "$manifest.bak14" }
    [IO.File]::WriteAllText($manifest, $mc)
    Write-Host "PATCHED AndroidManifest.xml" -ForegroundColor Yellow
} else { Write-Host "SKIP    manifest (already applied)" -ForegroundColor DarkGray }

Write-Host "`nDONE." -ForegroundColor Cyan