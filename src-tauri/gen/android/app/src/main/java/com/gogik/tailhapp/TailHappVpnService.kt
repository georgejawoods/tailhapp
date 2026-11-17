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