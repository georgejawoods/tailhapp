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