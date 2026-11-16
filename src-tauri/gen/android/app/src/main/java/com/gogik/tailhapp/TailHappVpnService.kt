package com.gogik.tailhapp

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Intent
import android.net.VpnService
import android.os.Build
import android.os.IBinder
import android.os.ParcelFileDescriptor
import android.util.Log
import androidx.core.app.NotificationCompat
import com.gogik.tailhapp.core.netcore.Netcore

class TailHappVpnService : VpnService() {
    companion object {
        private const val TAG = "TailHappVpnService"
        private const val CHANNEL_ID = "tailhapp_vpn_channel"
        private const val NOTIFICATION_ID = 1
        private const val REQUEST_CODE = 100

        const val ACTION_START = "start"
        const val ACTION_STOP = "stop"
        const val EXTRA_XRAY_CONFIG = "xray_config"
        const val EXTRA_TS_DIR = "ts_dir"
        const val EXTRA_TS_KEY = "ts_key"

        @Volatile
        var isStopping = false
    }

    private var adoptedPfd: ParcelFileDescriptor? = null

    override fun onCreate() {
        super.onCreate()
        createNotificationChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_START -> {
                if (!isStopping) {
                    startVpn(
                        intent.getStringExtra(EXTRA_XRAY_CONFIG) ?: "",
                        intent.getStringExtra(EXTRA_TS_DIR) ?: "",
                        intent.getStringExtra(EXTRA_TS_KEY) ?: ""
                    )
                }
            }
            ACTION_STOP -> stopSelf()
        }
        return START_NOT_STICKY
    }

    private fun startVpn(xrayConfig: String, tsStateDir: String, tsAuthKey: String) {
        cleanupTunnel()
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
            val pfd = builder.establish() ?: return
            val rawFd = pfd.detachFd()
            adoptedPfd = ParcelFileDescriptor.adoptFd(rawFd)

            startForeground(NOTIFICATION_ID, buildNotification())

            Thread {
                try {
                    Netcore.startEngine(rawFd.toLong(), xrayConfig, tsStateDir, tsAuthKey)
                } catch (e: Exception) {
                    Log.e(TAG, "Go StartEngine failed", e)
                    stopSelf()
                }
            }.start()
        } catch (e: Exception) {
            Log.e(TAG, "VPN setup failed", e)
            stopSelf()
        }
    }

    private fun cleanupTunnel() {
        isStopping = true
        // 1. В первую очередь закрываем дескриптор TUN — Android сразу убирает значок ключа
        try {
            adoptedPfd?.close()
        } catch (_: Exception) {}
        adoptedPfd = null

        // 2. Останавливаем Go-движок
        try {
            Netcore.stopEngine()
        } catch (e: Exception) {
            Log.e(TAG, "Go StopEngine failed", e)
        }
        isStopping = false
    }

    override fun onRevoke() {
        stopSelf()
        super.onRevoke()
    }

    override fun onDestroy() {
        cleanupTunnel()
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
                description = "Channel for TailHapp VPN service"
            }
            getSystemService(NotificationManager::class.java).createNotificationChannel(channel)
        }
    }

    private fun buildNotification(): Notification {
        val intent = Intent(this, MainActivity::class.java)
        val pendingIntent = PendingIntent.getActivity(
            this,
            REQUEST_CODE,
            intent,
            PendingIntent.FLAG_IMMUTABLE
        )

        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setContentTitle("TailHapp VPN")
            .setContentText("Securing your connection")
            .setSmallIcon(R.drawable.ic_launcher_foreground)
            .setContentIntent(pendingIntent)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .build()
    }

    override fun onBind(intent: Intent?): IBinder? = null
}