package com.gogik.tailhapp

import android.content.Context
import android.content.Intent
import android.net.VpnService
import android.os.Build
import android.os.Bundle
import java.io.File

class MainActivity : TauriActivity() {
    companion object {
        private const val VPN_REQUEST_CODE = 1001
        private var instance: MainActivity? = null
        private var pendingConfig: String? = null
        private var pendingTsKey: String? = null

        @JvmStatic
        fun startVpnFromRust(context: Context, xrayConfig: String, tsAuthKey: String) {
            pendingConfig = xrayConfig
            pendingTsKey = tsAuthKey

            val act = instance
            if (act != null) {
                act.runOnUiThread {
                    act.prepareAndStartVpn(xrayConfig, tsAuthKey)
                }
            } else {
                launchService(context, xrayConfig, tsAuthKey)
            }
        }

        @JvmStatic
        fun stopVpnFromRust(context: Context) {
            android.util.Log.i("TailHappVpnService", "stopVpnFromRust called!")
            pendingConfig = null
            TailHappVpnService.stopNow(context)
        }

        @JvmStatic
        fun isVpnRunningFromRust(): Boolean {
            return TailHappVpnService.isRunning
        }

        private fun launchService(context: Context, xrayConfig: String, tsAuthKey: String) {
            val tsDir = File(context.filesDir, "tailscale").apply { mkdirs() }.absolutePath
            val intent = Intent(context, TailHappVpnService::class.java).apply {
                action = TailHappVpnService.ACTION_START
                putExtra(TailHappVpnService.EXTRA_XRAY_CONFIG, xrayConfig)
                putExtra(TailHappVpnService.EXTRA_TS_DIR, tsDir)
                putExtra(TailHappVpnService.EXTRA_TS_KEY, tsAuthKey)
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        instance = this
    }

    override fun onDestroy() {
        if (instance === this) {
            instance = null
        }
        super.onDestroy()
    }

    private fun prepareAndStartVpn(xrayConfig: String, tsAuthKey: String) {
        val intent = VpnService.prepare(this)
        if (intent != null) {
            @Suppress("DEPRECATION")
            startActivityForResult(intent, VPN_REQUEST_CODE)
        } else {
            launchService(this, xrayConfig, tsAuthKey)
        }
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == VPN_REQUEST_CODE && resultCode == RESULT_OK) {
            val cfg = pendingConfig
            if (cfg != null) {
                launchService(this, cfg, pendingTsKey ?: "")
            }
        }
    }
}
