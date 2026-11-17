# patch.ps1 — запускать ОДИН раз (повторный запуск упадёт на "pattern not found" — это защита)
$ErrorActionPreference = "Stop"
$root = "C:\Users\Gogik\Nextcloud\MyProjects\Rust\tailhapp"

function Backup($path) {
    if ((Test-Path $path) -and -not (Test-Path "$path.bak")) { Copy-Item $path "$path.bak" }
}
function Write-Code($path, $code) {
    Backup $path
    New-Item -ItemType Directory -Force -Path (Split-Path $path) | Out-Null
    [IO.File]::WriteAllText($path, ($code -replace "`r`n", "`n"))
    Write-Host "WROTE   $path" -ForegroundColor Green
}
function Patch-File($path, $pattern, $newCode) {
    $c = [IO.File]::ReadAllText($path) -replace "`r`n", "`n"
    $m = [regex]::Match($c, $pattern)
    if (-not $m.Success) { throw "PATTERN NOT FOUND in $path : $pattern (файл уже пропатчен или изменён?)" }
    Backup $path
    $c = $c.Substring(0, $m.Index) + ($newCode -replace "`r`n", "`n") + $c.Substring($m.Index + $m.Length)
    [IO.File]::WriteAllText($path, $c)
    Write-Host "PATCHED $path" -ForegroundColor Yellow
}

# ============================================================
# 1. GO-CORE: полная замена main.go
# ============================================================
$goMain = @'
//go:build !windows

package netcore

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"log"
	"net"
	"os"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/xtls/xray-core/core"
	_ "github.com/xtls/xray-core/main/distro/all"
	"tailscale.com/ipn"
	"tailscale.com/net/socks5"
	"tailscale.com/tsnet"
)

var (
	mu          sync.Mutex
	xrayServer  *core.Instance
	tsServer    *tsnet.Server
	socksLn     net.Listener
	activeTunFd = -1
	tsState     = "off"
	tsIP        = ""
	tsLastError = ""
)

func setStatus(state, ip, errMsg string) {
	mu.Lock()
	tsState, tsIP, tsLastError = state, ip, errMsg
	mu.Unlock()
}

// GetStatus вызывается из Kotlin для UI: JSON {state, ip, error}
func GetStatus() string {
	mu.Lock()
	defer mu.Unlock()
	b, _ := json.Marshal(map[string]string{
		"state": tsState, "ip": tsIP, "error": tsLastError,
	})
	return string(b)
}

func wantsBootstrapProxy(cfg map[string]interface{}) bool {
	routing, _ := cfg["routing"].(map[string]interface{})
	rules, _ := routing["rules"].([]interface{})
	for _, r := range rules {
		rule, _ := r.(map[string]interface{})
		tags, _ := rule["inboundTag"].([]interface{})
		for _, t := range tags {
			if t == "ts-bootstrap-in" {
				out, _ := rule["outboundTag"].(string)
				return out != "" && out != "direct-out"
			}
		}
	}
	return false
}

func StartEngine(tunFd int, xrayJson string, tsStateDir string, tsAuthKey string) error {
	mu.Lock()
	defer mu.Unlock()
	stopLocked()

	dupFd, err := syscall.Dup(tunFd)
	if err != nil {
		return fmt.Errorf("dup tunFd failed: %w", err)
	}
	activeTunFd = dupFd

	var configMap map[string]interface{}
	if err := json.Unmarshal([]byte(xrayJson), &configMap); err != nil {
		return fmt.Errorf("invalid xray config: %w", err)
	}

	inbounds, _ := configMap["inbounds"].([]interface{})
	inbounds = append(inbounds, map[string]interface{}{
		"tag":      "tun-driver",
		"protocol": "tun",
		"settings": map[string]interface{}{
			"fd":    dupFd,
			"mtu":   1500,
			"stack": "gvisor",
		},
		"sniffing": map[string]interface{}{
			"enabled":      true,
			"destOverride": []string{"http", "tls", "quic"},
			"routeOnly":    true,
		},
	})
	configMap["inbounds"] = inbounds

	modifiedConfig, err := json.Marshal(configMap)
	if err != nil {
		return fmt.Errorf("marshal config: %w", err)
	}
	pbConfig, err := core.LoadConfig("json", bytes.NewReader(modifiedConfig))
	if err != nil {
		return fmt.Errorf("load xray config: %w", err)
	}
	instance, err := core.New(pbConfig)
	if err != nil {
		return fmt.Errorf("create xray: %w", err)
	}
	if err := instance.Start(); err != nil {
		return fmt.Errorf("start xray: %w", err)
	}
	xrayServer = instance
	log.Println("Xray started (tun inbound, routeOnly sniffing)")

	cleanKey := strings.TrimSpace(tsAuthKey)
	if cleanKey == "" && !hasTailscaleState(tsStateDir) {
		setStatus("off", "", "no auth key and no saved state")
		log.Println("Tailscale skipped: no key, no state")
		return nil
	}

	_ = os.Setenv("TS_NO_NETMON", "1")
	if wantsBootstrapProxy(configMap) {
		_ = os.Setenv("HTTP_PROXY", "socks5://127.0.0.1:10808")
		_ = os.Setenv("HTTPS_PROXY", "socks5://127.0.0.1:10808")
		_ = os.Setenv("NO_PROXY", "127.0.0.1,localhost")
		log.Println("tsnet bootstrap via socks5://127.0.0.1:10808")
	}

	ts := &tsnet.Server{
		Dir:       tsStateDir,
		AuthKey:   cleanKey,
		Hostname:  "tailhapp-android",
		Logf:      log.Printf,
		Ephemeral: false,
	}
	tsServer = ts

	ln, err := net.Listen("tcp", "127.0.0.1:1055")
	if err != nil {
		return fmt.Errorf("socks listen: %w", err)
	}
	socksLn = ln
	srv := &socks5.Server{Dialer: ts.Dial, Logf: log.Printf}
	go func() { _ = srv.Serve(ln) }()
	log.Println("Tailscale SOCKS5 on 127.0.0.1:1055")

	setStatus("starting", "", "")
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 90*time.Second)
		defer cancel()
		st, err := ts.Up(ctx)
		if err != nil {
			setStatus("error", "", err.Error())
			log.Printf("tsnet Up error: %v", err)
			return
		}
		ip := ""
		if len(st.TailscaleIPs) > 0 {
			ip = st.TailscaleIPs[0].String()
		}
		if lc, err := ts.LocalClient(); err == nil {
			if _, err := lc.EditPrefs(ctx, &ipn.MaskedPrefs{
				Prefs:       ipn.Prefs{RouteAll: true},
				RouteAllSet: true,
			}); err != nil {
				log.Printf("EditPrefs(RouteAll) warning: %v", err)
			} else {
				log.Println("RouteAll=true (subnet routes accepted)")
			}
		}
		setStatus("running", ip, "")
		log.Printf("tsnet running, ip=%s", ip)
	}()
	return nil
}

func hasTailscaleState(dir string) bool {
	if dir == "" {
		return false
	}
	entries, err := os.ReadDir(dir)
	return err == nil && len(entries) > 0
}

func stopLocked() {
	if xrayServer != nil {
		_ = xrayServer.Close()
		xrayServer = nil
	}
	if activeTunFd >= 0 {
		_ = syscall.Close(activeTunFd)
		activeTunFd = -1
	}
	if socksLn != nil {
		_ = socksLn.Close()
		socksLn = nil
	}
	if tsServer != nil {
		old := tsServer
		tsServer = nil
		go func() { _ = old.Close() }()
	}
	_ = os.Unsetenv("HTTP_PROXY")
	_ = os.Unsetenv("HTTPS_PROXY")
	_ = os.Unsetenv("NO_PROXY")
	setStatus("off", "", "")
}

func StopEngine() {
	mu.Lock()
	defer mu.Unlock()
	stopLocked()
	log.Println("Engine stopped")
}
'@
Write-Code "$root\src-tauri\go-core\main.go" $goMain

# ============================================================
# 2. RUST lib.rs: 5 точечных патчей
# ============================================================
$libRs = "$root\src-tauri\src\lib.rs"

# 2a. Убрать задвоенный #[cfg]
Patch-File $libRs '#\[cfg\(target_os = "android"\)\]\n#\[cfg\(target_os = "android"\)\]' '#[cfg(target_os = "android")]'

# 2b. Новый build_combined_config (DNS-фикс + routeOnly + подсети)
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

    // DNS: UDP через SOCKS не ходит — перехватываем UDP:53 в dns-out,
    // MagicDNS спрашиваем по TCP, остальное через 1.1.1.1.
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
Patch-File $libRs '#\[tauri::command\]\nfn build_combined_config[\s\S]*?\n\}\n' ($rustBuildConfig + "`n")

# 2c. stop_vpn с fallback (работает после перезапуска приложения)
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
Patch-File $libRs '#\[tauri::command\]\nasync fn stop_vpn[\s\S]*?\n\}\n' ($rustStopVpn + "`n")

# 2d. Новая команда get_ts_status перед run()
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
Patch-File $libRs '#\[cfg_attr\(mobile, tauri::mobile_entry_point\)\]' $rustTsStatus

# 2e. Регистрация get_ts_status в generate_handler
Patch-File $libRs 'get_vpn_status\n        \]\)' "get_vpn_status,`n            get_ts_status`n        ])"

# ============================================================
# 3. KOTLIN: сервис + MainActivity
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
# 4. AndroidManifest.xml: permissions + service
# ============================================================
$manifest = "$root\src-tauri\gen\android\app\src\main\AndroidManifest.xml"

$manifestPerms = @'
<uses-permission android:name="android.permission.INTERNET" />
    <uses-permission android:name="android.permission.FOREGROUND_SERVICE" />
    <uses-permission android:name="android.permission.FOREGROUND_SERVICE_SPECIAL_USE" />
    <uses-permission android:name="android.permission.POST_NOTIFICATIONS" />
'@
Patch-File $manifest '<uses-permission android:name="android\.permission\.INTERNET" />' $manifestPerms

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
Patch-File $manifest '</application>' $manifestService

# ============================================================
# 5. index.html: панель ввода TS-ключа (вместо prompt)
# ============================================================
$indexHtml = "$root\index.html"
$htmlDrawer = @'
<button class="import-submit" id="import-submit-btn">[ ADD ]</button>
      </div>

      <div class="import-drawer" id="tskey-drawer">
        <input type="password" class="import-input" id="tskey-input" placeholder="tskey-auth-..." />
        <button class="import-submit" id="tskey-save-btn">[ SAVE ]</button>
      </div>
'@
Patch-File $indexHtml '<button class="import-submit" id="import-submit-btn">\[ ADD \]</button>\n      </div>' $htmlDrawer

# ============================================================
# 6. src/main.ts: 4 патча
# ============================================================
$mainTs = "$root\src\main.ts"

# 6a. Объявления элементов панели ключа + обработчик SAVE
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
Patch-File $mainTs 'const importSubmitBtn = document\.getElementById\("import-submit-btn"\)!;' $tsConsts

# 6b. Кнопка TS-KEY открывает панель вместо prompt()
$tsBtnHandler = @'
  tsKeyBtn.onclick = () => {
    tsKeyDrawer.classList.toggle("open");
    if (tsKeyDrawer.classList.contains("open")) {
      tsKeyInput.value = getSavedTsKey();
      tsKeyInput.focus();
    }
  };
'@
Patch-File $mainTs '  tsKeyBtn\.onclick = \(\) => \{[\s\S]*?\n  \};' $tsBtnHandler

# 6c. Передача подсетей в build_combined_config
Patch-File $mainTs 'tailscaleOverVpn: tsOverVpn,\n      ruDirect,\n    \}\);' "tailscaleOverVpn: tsOverVpn,`n      ruDirect,`n      tsSubnets: [`"192.168.1.0/24`"],`n    });"

# 6d. Статус Tailscale в шапке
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
Patch-File $mainTs 'async function syncNativeVpnStatus\(\) \{[\s\S]*?\n\}' $syncFn

Write-Host "`nALL PATCHES APPLIED. Бэкапы: *.bak рядом с файлами." -ForegroundColor Cyan