package com.gogik.tailhapp

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.net.VpnService
import android.os.Build
import android.os.IBinder
import android.os.ParcelFileDescriptor
import android.service.quicksettings.TileService
import android.util.Log
import androidx.core.app.NotificationCompat
import com.gogik.tailhapp.core.netcore.Netcore

class TailHappVpnService : VpnService() {
    companion object {
        private const val TAG = "TailHappVpnService"
        private const val CHANNEL_ID = "tailhapp_vpn_channel"
        private const val NOTIFICATION_ID = 1
        private const val REQUEST_CODE_OPEN = 100
        private const val REQUEST_CODE_STOP = 101

        const val ACTION_START = "com.gogik.tailhapp.ACTION_START"
        const val ACTION_STOP = "com.gogik.tailhapp.ACTION_STOP"
        const val EXTRA_XRAY_CONFIG = "xray_config"
        const val EXTRA_TS_DIR = "ts_dir"
        const val EXTRA_TS_KEY = "ts_key"

        private const val PREFS_NAME = "tailhapp_vpn_prefs"
        private const val KEY_LAST_CONFIG = "last_xray_config"
        private const val KEY_LAST_TS_DIR = "last_ts_dir"
        private const val KEY_LAST_TS_KEY = "last_ts_key"

        @Volatile
        var isRunning: Boolean = false
            private set

        @Volatile
        private var activeInstance: TailHappVpnService? = null

        @Volatile
        private var sharedPfd: ParcelFileDescriptor? = null

        fun stopNow(context: Context) {
            Log.i(TAG, "stopNow() invoked, activeInstance=${activeInstance != null}")
            val inst = activeInstance
            if (inst != null) {
                inst.shutdownVpn()
            } else {
                // Фоллбэк: если ссылка на сервис потеряна, закрываем PFD и ядро принудительно
                try { Netcore.stopEngine() } catch (e: Exception) { Log.e(TAG, "Fallback stopEngine err", e) }
                try { sharedPfd?.close() } catch (e: Exception) { Log.e(TAG, "Fallback pfd close err", e) }
                sharedPfd = null
                isRunning = false
                context.stopService(Intent(context, TailHappVpnService::class.java))
            }
        }

        fun startLastProfile(context: Context): Boolean {
            val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            val cfg = prefs.getString(KEY_LAST_CONFIG, null) ?: return false
            val tsDir = prefs.getString(KEY_LAST_TS_DIR, "") ?: ""
            val tsKey = prefs.getString(KEY_LAST_TS_KEY, "") ?: ""

            val intent = Intent(context, TailHappVpnService::class.java).apply {
                action = ACTION_START
                putExtra(EXTRA_XRAY_CONFIG, cfg)
                putExtra(EXTRA_TS_DIR, tsDir)
                putExtra(EXTRA_TS_KEY, tsKey)
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
            return true
        }
    }

    override fun onCreate() {
        super.onCreate()
        activeInstance = this
        createNotificationChannel()
        Log.i(TAG, "Service onCreate")
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        Log.i(TAG, "onStartCommand action=${intent?.action}")
        when (intent?.action) {
            ACTION_START -> {
                val cfg = intent.getStringExtra(EXTRA_XRAY_CONFIG) ?: ""
                val tsDir = intent.getStringExtra(EXTRA_TS_DIR) ?: ""
                val tsKey = intent.getStringExtra(EXTRA_TS_KEY) ?: ""
                if (cfg.isNotEmpty()) {
                    getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE).edit()
                        .putString(KEY_LAST_CONFIG, cfg)
                        .putString(KEY_LAST_TS_DIR, tsDir)
                        .putString(KEY_LAST_TS_KEY, tsKey)
                        .apply()
                    startVpn(cfg, tsDir, tsKey)
                }
            }
            ACTION_STOP -> {
                shutdownVpn()
            }
        }
        return START_NOT_STICKY
    }

    private fun startVpn(xrayConfig: String, tsStateDir: String, tsAuthKey: String) {
        cleanupTunnelOnly()
        try {
            val builder = Builder()
                .setSession("TailHapp VPN")
                .setMtu(1500)
                .addAddress("100.64.0.1", 10)
                .addDnsServer("1.1.1.1")
                .addDnsServer("100.100.100.100")
                .addRoute("0.0.0.0", 0)
                .addRoute("::", 0)

            builder.addDisallowedApplication(packageName)
            val pfd = builder.establish() ?: run {
                Log.e(TAG, "Builder.establish() returned null")
                shutdownVpn()
                return
            }

            val rawFd = pfd.fd; sharedPfd = pfd
            Log.i(TAG, "TUN established, fd=$rawFd")

            startForeground(NOTIFICATION_ID, buildNotification())
            isRunning = true
            requestTileUpdate()

            Thread {
                try {
                    Netcore.startEngine(rawFd.toLong(), xrayConfig, tsStateDir, tsAuthKey)
                } catch (e: Exception) {
                    Log.e(TAG, "Go StartEngine failed", e)
                    shutdownVpn()
                }
            }.start()
        } catch (e: Exception) {
            Log.e(TAG, "VPN setup failed", e)
            shutdownVpn()
        }
    }

    private fun cleanupTunnelOnly() {
        Log.i(TAG, "cleanupTunnelOnly() starting...")
        // 1. Сначала закрываем ParcelFileDescriptor — это мгновенно закрывает tun0 в ядре Linux и убирает ключ из статус-бара
        try {
            sharedPfd?.close()
            Log.i(TAG, "sharedPfd closed successfully")
        } catch (e: Exception) {
            Log.e(TAG, "Failed to close sharedPfd", e)
        } finally {
            sharedPfd = null
        }

        // 2. Останавливаем Xray и Tailscale
        try {
            Netcore.stopEngine()
        } catch (e: Exception) {
            Log.e(TAG, "Go StopEngine failed", e)
        }

        isRunning = false
        requestTileUpdate()
    }

    fun shutdownVpn() {
        Log.i(TAG, "shutdownVpn() called")
        cleanupTunnelOnly()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } else {
            @Suppress("DEPRECATION")
            stopForeground(true)
        }
        stopSelf()
    }

    private fun requestTileUpdate() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            try {
                TileService.requestListeningState(
                    this,
                    ComponentName(this, TailHappTileService::class.java)
                )
            } catch (_: Exception) {}
        }
    }

    override fun onRevoke() {
        Log.i(TAG, "VPN revoked by system")
        shutdownVpn()
        super.onRevoke()
    }

    override fun onDestroy() {
        Log.i(TAG, "Service onDestroy")
        cleanupTunnelOnly()
        if (activeInstance === this) {
            activeInstance = null
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } else {
            @Suppress("DEPRECATION")
            stopForeground(true)
        }
        super.onDestroy()
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                CHANNEL_ID,
                "TailHapp VPN Channel",
                NotificationManager.IMPORTANCE_LOW
            ).apply {
                description = "Active tunnel status for TailHapp"
                setShowBadge(false)
            }
            getSystemService(NotificationManager::class.java).createNotificationChannel(channel)
        }
    }

    private fun buildNotification(): Notification {
        val openIntent = Intent(this, MainActivity::class.java)
        val openPendingIntent = PendingIntent.getActivity(
            this,
            REQUEST_CODE_OPEN,
            openIntent,
            PendingIntent.FLAG_IMMUTABLE
        )

        val stopIntent = Intent(this, TailHappVpnService::class.java).apply {
            action = ACTION_STOP
        }
        val stopPendingIntent = PendingIntent.getService(
            this,
            REQUEST_CODE_STOP,
            stopIntent,
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )

        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setContentTitle("TailHapp VPN активен")
            .setContentText("Xray + Tailscale туннель работает")
            .setSmallIcon(R.drawable.ic_launcher_foreground)
            .setContentIntent(openPendingIntent)
            .setOngoing(true)
            .addAction(
                android.R.drawable.ic_menu_close_clear_cancel,
                "Отключить",
                stopPendingIntent
            )
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .build()
    }

    override fun onBind(intent: Intent?): IBinder? = null
}

