# patch2.ps1 - ASCII only, idempotent, continues on mismatch
$ErrorActionPreference = "Stop"
$root = "C:\Users\Gogik\Nextcloud\MyProjects\Rust\tailhapp"
$failures = @()

function Backup($path) {
    if ((Test-Path $path) -and -not (Test-Path "$path.bak")) { Copy-Item $path "$path.bak" }
}
function Write-Code($path, $code) {
    Backup $path
    New-Item -ItemType Directory -Force -Path (Split-Path $path) | Out-Null
    [IO.File]::WriteAllText($path, ($code -replace "`r`n", "`n"))
    Write-Host "WROTE   $path" -ForegroundColor Green
}
function Patch-File($path, $pattern, $newCode, $marker, $optional = $false) {
    $c = [IO.File]::ReadAllText($path) -replace "`r`n", "`n"
    if ($marker -and $c.Contains($marker)) {
        Write-Host "SKIP    $path (already applied)" -ForegroundColor DarkGray
        return
    }
    $m = [regex]::Match($c, $pattern)
    if (-not $m.Success) {
        if ($optional) {
            Write-Host "SKIP    $path (optional pattern not found)" -ForegroundColor DarkGray
        } else {
            Write-Host "MISS    $path : $pattern" -ForegroundColor Red
            $script:failures += "$path :: $pattern"
        }
        return
    }
    Backup $path
    $c = $c.Substring(0, $m.Index) + ($newCode -replace "`r`n", "`n") + $c.Substring($m.Index + $m.Length)
    [IO.File]::WriteAllText($path, $c)
    Write-Host "PATCHED $path" -ForegroundColor Yellow
}

# ============================================================
# 1. RUST lib.rs
# ============================================================
$libRs = "$root\src-tauri\src\lib.rs"

# 1a. remove duplicated cfg attribute (optional - may be already fixed)
Patch-File $libRs '#\[cfg\(target_os = "android"\)\]\n#\[cfg\(target_os = "android"\)\]' '#[cfg(target_os = "android")]' $null $true

# 1b. new build_combined_config
$rustBuildConfig = @'
#[tauri::command]
fn build_combined_config(
    node: ServerNode,
    tailscale_over_vpn: bool,
    ru_direct: bool,
    ts_subnets: Option<Vec<String>>,
) -> Value {
    let mut config = if let Some(raw_json) = node.raw_xray_json {
        raw_json
    } else if let Some(uri) = node.raw_uri {
        json!({
            "log": { "loglevel": "warning" },
            "inbounds": [],
            "outbounds": [vless_uri_to_outbound(&uri)],
            "routing": { "domainStrategy": "IPIfNonMatch", "rules": [] }
        })
    } else {
        json!({
            "log": { "loglevel": "warning" },
            "inbounds": [],
            "outbounds": [{ "tag": "proxy", "protocol": "freedom" }],
            "routing": { "domainStrategy": "IPIfNonMatch", "rules": [] }
        })
    };

    let primary_proxy_tag = config["outbounds"]
        .as_array()
        .and_then(|a| a.first())
        .and_then(|o| o.get("tag"))
        .and_then(|t| t.as_str())
        .unwrap_or("proxy")
        .to_string();

    // DNS fix: UDP cannot pass SOCKS. Intercept UDP:53 into dns-out,
    // query MagicDNS over TCP, everything else via 1.1.1.1.
    config["dns"] = json!({
        "servers": [
            { "address": "tcp://100.100.100.100", "domains": ["domain:ts.net"], "skipFallback": true },
            "1.1.1.1"
        ],
        "queryStrategy": "UseIPv4"
    });

    if config.get("inbounds").and_then(|v| v.as_array()).is_none() {
        config["inbounds"] = json!([]);
    }
    config["inbounds"].as_array_mut().unwrap().push(json!({
        "tag": "ts-bootstrap-in",
        "listen": "127.0.0.1",
        "port": 10808,
        "protocol": "socks",
        "settings": { "udp": true }
    }));

    if let Some(outbounds) = config["outbounds"].as_array_mut() {
        outbounds.push(json!({ "tag": "dns-out", "protocol": "dns" }));
        outbounds.push(json!({
            "tag": "tailscale-net",
            "protocol": "socks",
            "settings": { "servers": [{ "address": "127.0.0.1", "port": 1055 }] }
        }));
        outbounds.push(json!({
            "tag": "direct-out",
            "protocol": "freedom",
            "settings": { "domainStrategy": "UseIP" }
        }));
    }

    let mut ts_ips = vec!["100.64.0.0/10".to_string(), "fd7a:115c:a1e0::/48".to_string()];
    match ts_subnets {
        Some(list) if !list.is_empty() => ts_ips.extend(list),
        _ => ts_ips.push("192.168.1.0/24".to_string()),
    }

    let mut custom_rules = vec![
        json!({ "type": "field", "inboundTag": ["tun-driver"], "port": 53, "network": "udp", "outboundTag": "dns-out" }),
        json!({ "type": "field", "inboundTag": ["ts-bootstrap-in"],
                "outboundTag": if tailscale_over_vpn { &primary_proxy_tag } else { "direct-out" } }),
        json!({ "type": "field", "ip": ts_ips, "outboundTag": "tailscale-net" }),
        json!({ "type": "field", "domain": ["domain:ts.net"], "outboundTag": "tailscale-net" }),
    ];

    if ru_direct {
        custom_rules.push(json!({
            "type": "field",
            "domain": ["domain:ru", "domain:su", "domain:xn--p1ai", "domain:yandex.net", "domain:yandex.com",
                       "domain:vk.com", "domain:userapi.com", "domain:vk-cdn.net", "domain:mail.ru",
                       "domain:sberbank.ru", "domain:tbank.ru", "domain:gosuslugi.ru", "regexp:.*\\.ru$"],
            "outboundTag": "direct-out"
        }));
        custom_rules.push(json!({
            "type": "field",
            "ip": ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "127.0.0.0/8"],
            "outboundTag": "direct-out"
        }));
    }

    if config.get("routing").is_none() {
        config["routing"] = json!({ "domainStrategy": "IPIfNonMatch", "rules": [] });
    }
    if let Some(rules) = config["routing"]["rules"].as_array_mut() {
        let mut merged = custom_rules;
        merged.append(rules);
        *rules = merged;
    }
    config
}
'@
Patch-File $libRs '#\[tauri::command\]\nfn build_combined_config[\s\S]*?\n\}\n' ($rustBuildConfig + "`n") 'ts_subnets: Option<Vec<String>>'

# 1c. stop_vpn with class fallback
$rustStopVpn = @'
#[tauri::command]
async fn stop_vpn() -> Result<(), String> {
    #[cfg(target_os = "android")]
    {
        let ctx = ndk_context::android_context();
        let vm = unsafe { jni::JavaVM::from_raw(ctx.vm().cast()) }
            .map_err(|e| format!("Failed to get JavaVM: {e}"))?;
        let mut env = vm
            .attach_current_thread()
            .map_err(|e| format!("Failed to attach thread: {e}"))?;
        let context_obj = std::mem::ManuallyDrop::new(unsafe { jni::objects::JObject::from_raw(ctx.context().cast()) });

        let res = if let Some(global_cls) = MAIN_ACTIVITY_CLASS.get() {
            let obj = global_cls.as_obj();
            let class: &jni::objects::JClass = obj.into();
            env.call_static_method(
                class,
                "stopVpnFromRust",
                "(Landroid/content/Context;)V",
                &[jni::objects::JValue::Object(&*context_obj)],
            )
        } else {
            let class = env
                .find_class("com/gogik/tailhapp/MainActivity")
                .map_err(|e| format!("MainActivity not found: {e}"))?;
            env.call_static_method(
                &class,
                "stopVpnFromRust",
                "(Landroid/content/Context;)V",
                &[jni::objects::JValue::Object(&*context_obj)],
            )
        };
        res.map_err(|e| {
            let _ = env.exception_clear();
            format!("stopVpnFromRust failed: {e}")
        })?;
    }
    Ok(())
}
'@
Patch-File $libRs '#\[tauri::command\]\nasync fn stop_vpn[\s\S]*?\n\}\n' ($rustStopVpn + "`n") 'let res = if let Some(global_cls)'

# 1d. get_ts_status command before run()
$rustTsStatus = @'
#[tauri::command]
fn get_ts_status() -> Result<String, String> {
    #[cfg(target_os = "android")]
    {
        let ctx = ndk_context::android_context();
        let vm = unsafe { jni::JavaVM::from_raw(ctx.vm().cast()) }.map_err(|e| e.to_string())?;
        let mut env = vm.attach_current_thread().map_err(|e| e.to_string())?;
        let class = env
            .find_class("com/gogik/tailhapp/MainActivity")
            .map_err(|e| e.to_string())?;
        let res = env
            .call_static_method(&class, "getTsStatusFromRust", "()Ljava/lang/String;", &[])
            .map_err(|e| {
                let _ = env.exception_clear();
                e.to_string()
            })?;
        let obj = res.l().map_err(|e| e.to_string())?;
        let jstr = jni::objects::JString::from(obj);
        let s: String = env.get_string(&jstr).map_err(|e| e.to_string())?.into();
        return Ok(s);
    }
    #[cfg(not(target_os = "android"))]
    Ok(r#"{"state":"off","ip":"","error":""}"#.to_string())
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
'@
Patch-File $libRs '#\[cfg_attr\(mobile, tauri::mobile_entry_point\)\]' $rustTsStatus 'getTsStatusFromRust'

# 1e. register get_ts_status in generate_handler
Patch-File $libRs 'get_vpn_status\s*\n\s*\]\)' "get_vpn_status,`n            get_ts_status`n        ])" 'get_vpn_status,'

# ============================================================
# 2. KOTLIN files
# ============================================================
$ktDir = "$root\src-tauri\gen\android\app\src\main\java\com\gogik\tailhapp"

$vpnService = @'
package com.gogik.tailhapp

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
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

$mainActivity = @'
package com.gogik.tailhapp

import android.content.Context
import android.content.Intent
import android.net.VpnService
import android.os.Bundle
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
        @JvmStatic
        fun startVpnFromRust(context: Context, configJson: String, tsKey: String) {
            val act = context as MainActivity
            act.runOnUiThread { act.startVpnFlow(configJson, tsKey) }
        }

        @JvmStatic
        fun stopVpnFromRust(context: Context) {
            val i = Intent(context, TailHappVpnService::class.java).apply {
                action = TailHappVpnService.ACTION_STOP
            }
            context.startService(i)
        }

        @JvmStatic
        fun isVpnRunningFromRust(): Boolean = TailHappVpnService.isRunning

        @JvmStatic
        fun getTsStatusFromRust(): String =
            try { Netcore.getStatus() } catch (e: Exception) { "{\"state\":\"off\"}" }
    }
}
'@
Write-Code "$ktDir\MainActivity.kt" $mainActivity

# ============================================================
# 3. AndroidManifest.xml
# ============================================================
$manifest = "$root\src-tauri\gen\android\app\src\main\AndroidManifest.xml"

$manifestPerms = @'
<uses-permission android:name="android.permission.INTERNET" />
    <uses-permission android:name="android.permission.FOREGROUND_SERVICE" />
    <uses-permission android:name="android.permission.FOREGROUND_SERVICE_SPECIAL_USE" />
    <uses-permission android:name="android.permission.POST_NOTIFICATIONS" />
'@
Patch-File $manifest '<uses-permission android:name="android\.permission\.INTERNET"\s*/>' $manifestPerms 'FOREGROUND_SERVICE'

$manifestService = @'
<service
            android:name=".TailHappVpnService"
            android:exported="false"
            android:permission="android.permission.BIND_VPN_SERVICE"
            android:foregroundServiceType="specialUse">
            <intent-filter>
                <action android:name="android.net.VpnService" />
            </intent-filter>
            <property
                android:name="android.app.PROPERTY_SPECIAL_USE_FGS_SUBTYPE"
                android:value="vpn" />
        </service>
    </application>
'@
Patch-File $manifest '</application>' $manifestService '.TailHappVpnService'

# ============================================================
# 4. index.html - TS key drawer
# ============================================================
$htmlDrawer = @'
<button class="import-submit" id="import-submit-btn">[ ADD ]</button>
      </div>

      <div class="import-drawer" id="tskey-drawer">
        <input type="password" class="import-input" id="tskey-input" placeholder="tskey-auth-..." />
        <button class="import-submit" id="tskey-save-btn">[ SAVE ]</button>
      </div>
'@
Patch-File "$root\index.html" '<button class="import-submit" id="import-submit-btn">\[ ADD \]</button>\s*\n\s*</div>' $htmlDrawer 'tskey-drawer'

# ============================================================
# 5. src/main.ts
# ============================================================
$mainTs = "$root\src\main.ts"

$tsConsts = @'
const importSubmitBtn = document.getElementById("import-submit-btn")!;
const tsKeyDrawer = document.getElementById("tskey-drawer")!;
const tsKeyInput = document.getElementById("tskey-input") as HTMLInputElement;

document.getElementById("tskey-save-btn")!.onclick = () => {
  saveTsKey(tsKeyInput.value);
  tsKeyDrawer.classList.remove("open");
  renderAll();
};
'@
Patch-File $mainTs 'const importSubmitBtn = document\.getElementById\("import-submit-btn"\)!;' $tsConsts 'const tsKeyDrawer'

$tsBtnHandler = @'
  tsKeyBtn.onclick = () => {
    tsKeyDrawer.classList.toggle("open");
    if (tsKeyDrawer.classList.contains("open")) {
      tsKeyInput.value = getSavedTsKey();
      tsKeyInput.focus();
    }
  };
'@
Patch-File $mainTs '  tsKeyBtn\.onclick = \(\) => \{[\s\S]*?\n  \};' $tsBtnHandler 'tsKeyInput.focus'

Patch-File $mainTs 'tailscaleOverVpn: tsOverVpn,\s*\n\s*ruDirect,\s*\n\s*\}\);' "tailscaleOverVpn: tsOverVpn,`n      ruDirect,`n      tsSubnets: [`"192.168.1.0/24`"],`n    });" 'tsSubnets:'

$syncFn = @'
async function syncNativeVpnStatus() {
  try {
    const running = await invoke<boolean>("get_vpn_status");
    if (running !== isConnected) {
      applyConnectionUiState(running);
    }
  } catch {
    // ignore on desktop
  }
  try {
    const raw = await invoke<string>("get_ts_status");
    const st = JSON.parse(raw) as { state: string; ip: string; error: string };
    const label = document.getElementById("ts-ip-label")!;
    label.textContent = st.state === "running" && st.ip ? st.ip : st.state.toUpperCase();
    label.title = st.error || "";
  } catch {
    // ignore on desktop
  }
}
'@
Patch-File $mainTs 'async function syncNativeVpnStatus\(\) \{[\s\S]*?\n\}' $syncFn 'get_ts_status'

# ============================================================
# Summary
# ============================================================
if ($failures.Count -gt 0) {
    Write-Host "`nDONE WITH MISSES:" -ForegroundColor Red
    $failures | ForEach-Object { Write-Host "  $_" -ForegroundColor Red }
    Write-Host "Send this output back for pattern adjustment." -ForegroundColor Red
} else {
    Write-Host "`nALL PATCHES APPLIED OR ALREADY PRESENT." -ForegroundColor Cyan
}