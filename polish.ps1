# polish.ps1 - safe area, warmup status, reconnect, lockdown hint, release signing
$ErrorActionPreference = "Stop"
$root = "C:\Users\Gogik\Nextcloud\MyProjects\Rust\tailhapp"
function Write-Code($path, $code) {
    if ((Test-Path $path) -and -not (Test-Path "$path.bakP")) { Copy-Item $path "$path.bakP" }
    New-Item -ItemType Directory -Force -Path (Split-Path $path) | Out-Null
    [IO.File]::WriteAllText($path, ($code -replace "`r`n", "`n"))
    Write-Host "WROTE   $path" -ForegroundColor Green
}

# ============================================================
# 1. index.html - safe-area padding
# ============================================================
$indexPath = "$root\index.html"
$html = [IO.File]::ReadAllText($indexPath)
if ($html -notmatch "safe-area-inset-top") {
    if (-not (Test-Path "$indexPath.bakP")) { Copy-Item $indexPath "$indexPath.bakP" }
    $html = $html -replace '(?m)^        padding: 10px;$', "        padding: calc(env(safe-area-inset-top, 0px) + 28px) 10px calc(env(safe-area-inset-bottom, 0px) + 10px);"
    [IO.File]::WriteAllText($indexPath, $html)
    Write-Host "PATCHED index.html (safe area)" -ForegroundColor Yellow
} else { Write-Host "SKIP    index.html safe area" -ForegroundColor DarkGray }

# ============================================================
# 2. main.ts - warmup label + lockdown button
# ============================================================
$mainTs = "$root\src\main.ts"
$ts = [IO.File]::ReadAllText($mainTs) -replace "`r`n", "`n"

if ($ts -notmatch "WARMING") {
    if (-not (Test-Path "$mainTs.bakP")) { Copy-Item $mainTs "$mainTs.bakP" }
    $oldBlock = @'
    const label = document.getElementById("ts-ip-label")!;
    label.textContent = st.state === "running" && st.ip ? st.ip : st.state.toUpperCase();
    label.title = st.error || "";
'@
    $oldBlock = $oldBlock -replace "`r`n", "`n"
    $newBlock = @'
    const label = document.getElementById("ts-ip-label")!;
    let text: string;
    let color = "#ededf0";
    if (st.state === "running" && st.ip) {
      text = st.ip;
      color = "#7ddb8a";
    } else if (st.state === "warmup") {
      text = "WARMING...";
      color = "#e5b93d";
    } else if (st.state === "login") {
      text = "LOGIN...";
      color = "#e5b93d";
    } else if (st.state === "starting") {
      text = "STARTING...";
      color = "#e5b93d";
    } else if (st.state === "error") {
      text = "TS ERROR";
      color = "#e53d3d";
    } else {
      text = st.state.toUpperCase();
    }
    label.textContent = text;
    label.style.color = color;
    label.title = st.error || "";
'@
    $newBlock = $newBlock -replace "`r`n", "`n"
    if ($ts.Contains($oldBlock)) {
        $ts = $ts.Replace($oldBlock, $newBlock)
        Write-Host "PATCHED main.ts (warmup states)" -ForegroundColor Yellow
    } else {
        Write-Host "MISS    main.ts status block - send content of syncNativeVpnStatus" -ForegroundColor Red
    }
    [IO.File]::WriteAllText($mainTs, $ts)
} else { Write-Host "SKIP    main.ts warmup" -ForegroundColor DarkGray }

# ============================================================
# 3. Go main.go - warmup/login states via ipn.State + Health
# ============================================================
$goMain = "$root\src-tauri\go-core\main.go"
$goCode = @'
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
	"strconv"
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

func setStatusLocked(state, ip, errMsg string) {
	tsState, tsIP, tsLastError = state, ip, errMsg
}

func setStatus(state, ip, errMsg string) {
	mu.Lock()
	setStatusLocked(state, ip, errMsg)
	mu.Unlock()
}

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

	log.Println("StartEngine: begin")

	dupFd, err := syscall.Dup(tunFd)
	if err != nil {
		return fmt.Errorf("dup tunFd failed: %w", err)
	}
	activeTunFd = dupFd

	fdStr := strconv.Itoa(dupFd)
	_ = os.Setenv("XRAY_TUN_FD", fdStr)
	_ = os.Setenv("xray.tun.fd", fdStr)

	var configMap map[string]interface{}
	if err := json.Unmarshal([]byte(xrayJson), &configMap); err != nil {
		return fmt.Errorf("invalid xray config: %w", err)
	}

	inbounds, _ := configMap["inbounds"].([]interface{})
	inbounds = append(inbounds, map[string]interface{}{
		"tag":      "tun-driver",
		"protocol": "tun",
		"settings": map[string]interface{}{"mtu": 1500, "MTU": 1500},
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
	log.Println("Xray started (tun via XRAY_TUN_FD)")

	cleanKey := strings.TrimSpace(tsAuthKey)
	if cleanKey == "" && !hasTailscaleState(tsStateDir) {
		setStatusLocked("off", "", "no auth key and no saved state")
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

	_ = os.MkdirAll(tsStateDir, 0700)
	_ = os.Setenv("HOME", tsStateDir)
	_ = os.Setenv("TMPDIR", tsStateDir)
	_ = os.Setenv("XDG_CACHE_HOME", tsStateDir)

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

	setStatusLocked("starting", "", "")
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 120*time.Second)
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
		lc, err := ts.LocalClient()
		if err == nil {
			if _, err := lc.EditPrefs(ctx, &ipn.MaskedPrefs{
				Prefs:       ipn.Prefs{RouteAll: true},
				RouteAllSet: true,
			}); err != nil {
				log.Printf("EditPrefs(RouteAll) warning: %v", err)
			} else {
				log.Println("RouteAll=true")
			}
			if st2, err := lc.Status(ctx); err == nil {
				for _, p := range st2.Peer {
					routes := "none"
					if p.PrimaryRoutes != nil {
						routes = fmt.Sprint(p.PrimaryRoutes.AsSlice())
					}
					log.Printf("peer %q online=%v routes=%s", p.HostName, p.Online, routes)
				}
			}
		}

		// Warmup phase: wait until backend is Running AND health has no
		// transport warnings (DERP connected, handshakes done). Max 90s.
		setStatus("warmup", ip, "")
		deadline := time.Now().Add(90 * time.Second)
		for time.Now().Before(deadline) {
			ready := false
			note := ""
			if lc != nil {
				c2, cancel2 := context.WithTimeout(context.Background(), 3*time.Second)
				st2, err2 := lc.StatusWithoutPeers(c2)
				cancel2()
				if err2 == nil {
					switch st2.BackendState {
					case ipn.Running.String():
						ready = true
						for _, w := range st2.Health {
							if strings.Contains(w, "DERP") || strings.Contains(w, "derp") ||
								strings.Contains(w, "no UDP") || strings.Contains(w, "network") {
								ready = false
								note = w
								break
							}
						}
					case ipn.NeedsLogin.String():
						setStatus("login", ip, "waiting for login")
					}
				}
			}
			mu.Lock()
			gone := tsServer != ts
			mu.Unlock()
			if gone {
				return
			}
			if ready {
				setStatus("running", ip, "")
				log.Printf("tsnet ready, ip=%s", ip)
				return
			}
			setStatus("warmup", ip, note)
			time.Sleep(2 * time.Second)
		}
		// Even if health never clears (wl networks are noisy), the tunnel
		// usually works; mark running with last note.
		setStatus("running", ip, "warmup timeout; tunnel may still be establishing")
		log.Printf("tsnet warmup timeout, marking running ip=%s", ip)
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
	_ = os.Unsetenv("XRAY_TUN_FD")
	_ = os.Unsetenv("xray.tun.fd")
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
	setStatusLocked("off", "", "")
}

func StopEngine() {
	mu.Lock()
	defer mu.Unlock()
	stopLocked()
	log.Println("Engine stopped")
}
'@
Write-Code $goMain $goCode

# ============================================================
# 4. Kotlin: service with network-change auto-restart
# ============================================================
$ktDir = "$root\src-tauri\gen\android\app\src\main\java\com\gogik\tailhapp"
$vpnService = @'
package com.gogik.tailhapp

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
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
        @Volatile var isRunning = false
            private set
    }

    private var tunPfd: ParcelFileDescriptor? = null
    private var lastConfig: String? = null
    private var lastKey: String = ""
    private val handler = Handler(Looper.getMainLooper())
    private var restartPending = false
    private var lastRestartAt = 0L
    private var networkCallback: ConnectivityManager.NetworkCallback? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent == null || intent.action == ACTION_STOP) {
            stopEverything(); return START_NOT_STICKY
        }
        val config = intent.getStringExtra(EXTRA_CONFIG)
        if (config == null) { stopEverything(); return START_NOT_STICKY }
        val tsKey = intent.getStringExtra(EXTRA_TS_KEY) ?: ""

        getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
            .putString(PREF_LAST_CONFIG, config)
            .putString(PREF_LAST_KEY, tsKey)
            .apply()

        startForeground(1, buildNotification())
        startEngineWith(config, tsKey)
        registerNetworkCallback()
        return START_STICKY
    }

    private fun startEngineWith(config: String, tsKey: String) {
        lastConfig = config
        lastKey = tsKey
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
            Log.i("TailHappVpn", "engine started")
        } catch (e: Throwable) {
            Log.e("TailHappVpn", "start failed", e)
            stopEverything()
        }
    }

    private fun registerNetworkCallback() {
        if (networkCallback != null) return
        val cm = getSystemService(ConnectivityManager::class.java) ?: return
        val cb = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                val caps = cm.getNetworkCapabilities(network) ?: return
                // Only react to real underlying networks, not our own VPN
                if (caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) return
                if (!caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)) return
                scheduleEngineRestart()
            }
        }
        networkCallback = cb
        try {
            cm.registerNetworkCallback(
                NetworkRequest.Builder()
                    .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                    .build(),
                cb
            )
        } catch (e: Exception) {
            Log.w("TailHappVpn", "registerNetworkCallback failed", e)
        }
    }

    private fun scheduleEngineRestart() {
        val now = System.currentTimeMillis()
        if (now - lastRestartAt < 15_000) return   // debounce
        if (restartPending) return
        restartPending = true
        handler.postDelayed({
            restartPending = false
            val cfg = lastConfig ?: return@postDelayed
            if (!isRunning) return@postDelayed
            lastRestartAt = System.currentTimeMillis()
            Log.i("TailHappVpn", "network changed -> restarting engine")
            try { Netcore.stopEngine() } catch (_: Throwable) {}
            try { tunPfd?.close() } catch (_: Exception) {}
            tunPfd = null
            startEngineWith(cfg, lastKey)
        }, 3_000)
    }

    private fun stopEverything() {
        isRunning = false
        handler.removeCallbacksAndMessages(null)
        restartPending = false
        networkCallback?.let {
            try {
                getSystemService(ConnectivityManager::class.java)?.unregisterNetworkCallback(it)
            } catch (_: Exception) {}
        }
        networkCallback = null
        try { Netcore.stopEngine() } catch (e: Throwable) { Log.w("TailHappVpn", "stopEngine", e) }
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

# ============================================================
# 5. MainActivity: add openLockdownSettings bridge
# ============================================================
$mainActPath = "$ktDir\MainActivity.kt"
$ma = [IO.File]::ReadAllText($mainActPath) -replace "`r`n", "`n"
if ($ma -notmatch "openLockdownSettingsFromRust") {
    if (-not (Test-Path "$mainActPath.bakP")) { Copy-Item $mainActPath "$mainActPath.bakP" }
    $anchor = "        @JvmStatic`n        fun isVpnRunningFromRust(): Boolean"
    $insert = @'
        @JvmStatic
        fun openLockdownSettingsFromRust(context: Context) {
            try {
                val i = Intent("android.net.vpn.SETTINGS").apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                context.startActivity(i)
            } catch (e: Exception) {
                val i = Intent(android.provider.Settings.ACTION_SETTINGS).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                context.startActivity(i)
            }
        }

        @JvmStatic
        fun isVpnRunningFromRust(): Boolean
'@
    $insert = $insert -replace "`r`n", "`n"
    if ($ma.Contains($anchor)) {
        $ma = $ma.Replace($anchor, $insert)
        [IO.File]::WriteAllText($mainActPath, $ma)
        Write-Host "PATCHED MainActivity (lockdown settings)" -ForegroundColor Yellow
    } else { Write-Host "MISS    MainActivity anchor" -ForegroundColor Red }
} else { Write-Host "SKIP    MainActivity lockdown" -ForegroundColor DarkGray }

# ============================================================
# 6. Rust: open_lockdown_settings command
# ============================================================
$libRs = "$root\src-tauri\src\lib.rs"
$lib = [IO.File]::ReadAllText($libRs) -replace "`r`n", "`n"
if ($lib -notmatch "fn open_lockdown_settings") {
    if (-not (Test-Path "$libRs.bakP")) { Copy-Item $libRs "$libRs.bakP" }
    $cmd = @'

#[tauri::command]
fn open_lockdown_settings() -> Result<(), String> {
    #[cfg(target_os = "android")]
    {
        let ctx = ndk_context::android_context();
        let vm = unsafe { jni::JavaVM::from_raw(ctx.vm().cast()) }.map_err(|e| e.to_string())?;
        let mut env = vm.attach_current_thread().map_err(|e| e.to_string())?;
        let context_obj = std::mem::ManuallyDrop::new(unsafe {
            jni::objects::JObject::from_raw(ctx.context().cast())
        });
        let class = env
            .find_class("com/gogik/tailhapp/MainActivity")
            .map_err(|e| e.to_string())?;
        env.call_static_method(
            &class,
            "openLockdownSettingsFromRust",
            "(Landroid/content/Context;)V",
            &[jni::objects::JValue::Object(&*context_obj)],
        )
        .map_err(|e| {
            let _ = env.exception_clear();
            e.to_string()
        })?;
    }
    Ok(())
}
'@
    $cmd = $cmd -replace "`r`n", "`n"
    $lib = $lib.TrimEnd() + "`n" + $cmd + "`n"
    $lib = $lib.Replace("            get_ts_status`n        ])", "            get_ts_status,`n            open_lockdown_settings`n        ])")
    [IO.File]::WriteAllText($libRs, $lib)
    Write-Host "PATCHED lib.rs (open_lockdown_settings)" -ForegroundColor Yellow
} else { Write-Host "SKIP    lib.rs lockdown" -ForegroundColor DarkGray }

# ============================================================
# 7. index.html + main.ts: LOCKDOWN button in module 02
# ============================================================
$html = [IO.File]::ReadAllText($indexPath)
if ($html -notmatch "btn-lockdown") {
    $old = '<button class="vst-btn active" id="btn-ru-direct">[ GEO // RU-DIRECT ]</button>'
    $new = @'
<button class="vst-btn active" id="btn-ru-direct">[ GEO // RU-DIRECT ]</button>
        <button class="vst-btn" id="btn-lockdown">[ KILL-SWITCH // SYSTEM ]</button>
'@
    $new = $new -replace "`r`n", "`n"
    $html = $html.Replace($old, $new)
    $html = $html.Replace("grid-template-columns: 1fr 1fr;", "grid-template-columns: 1fr 1fr;")
    [IO.File]::WriteAllText($indexPath, $html)
    Write-Host "PATCHED index.html (lockdown btn)" -ForegroundColor Yellow
}
$ts = [IO.File]::ReadAllText($mainTs) -replace "`r`n", "`n"
if ($ts -notmatch "btn-lockdown") {
    $handlerCode = @'

document.getElementById("btn-lockdown")!.onclick = async () => {
  try {
    await invoke("open_lockdown_settings");
    alert(
      "В настройках VPN включи:\n" +
      "1) Always-on VPN (Постоянный VPN) для tailhapp\n" +
      "2) Block connections without VPN (Блокировать подключения без VPN)\n\n" +
      "Это системный kill-switch: при падении приложения трафик никуда не пойдёт."
    );
  } catch (err) {
    alert("Не удалось открыть настройки: " + err);
  }
};
'@
    $handlerCode = $handlerCode -replace "`r`n", "`n"
    $anchor = 'document.getElementById("btn-ping-all")!.onclick'
    $ts = $ts.Replace($anchor, $handlerCode.TrimStart() + "`n`n" + $anchor)
    [IO.File]::WriteAllText($mainTs, $ts)
    Write-Host "PATCHED main.ts (lockdown handler)" -ForegroundColor Yellow
}

# ============================================================
# 8. Release signing: keystore + gradle config
# ============================================================
$ksPath = "$root\src-tauri\gen\android\app\tailhapp.keystore"
$ksProps = "$root\src-tauri\gen\android\keystore.properties"
if (-not (Test-Path $ksPath)) {
    $keytool = "keytool"
    if ($env:JAVA_HOME) { $keytool = Join-Path $env:JAVA_HOME "bin\keytool.exe" }
    $pass = -join ((48..57) + (97..122) | Get-Random -Count 20 | ForEach-Object { [char]$_ })
    & $keytool -genkeypair -v -keystore $ksPath -alias tailhapp -keyalg RSA -keysize 2048 -validity 10000 `
        -storepass $pass -keypass $pass -dname "CN=Gogik, OU=TailHapp, O=GOG, C=RU"
    if ($LASTEXITCODE -ne 0) { throw "keytool failed" }
    $props = @"
storeFile=tailhapp.keystore
storePassword=$pass
keyAlias=tailhapp
keyPassword=$pass
"@
    [IO.File]::WriteAllText($ksProps, $props)
    Write-Host "CREATED keystore + keystore.properties (PASSWORD SAVED THERE - back it up!)" -ForegroundColor Cyan
} else { Write-Host "SKIP    keystore exists" -ForegroundColor DarkGray }

$appGradle = "$root\src-tauri\gen\android\app\build.gradle.kts"
$g = [IO.File]::ReadAllText($appGradle) -replace "`r`n", "`n"
if ($g -notmatch "keystore.properties") {
    if (-not (Test-Path "$appGradle.bakP")) { Copy-Item $appGradle "$appGradle.bakP" }
    $loadBlock = @'
import java.util.Properties
import java.io.FileInputStream

val keystorePropertiesFile = rootProject.file("keystore.properties")
val keystoreProperties = Properties()
if (keystorePropertiesFile.exists()) {
    keystoreProperties.load(FileInputStream(keystorePropertiesFile))
}

'@
    $loadBlock = $loadBlock -replace "`r`n", "`n"
    $g = $loadBlock + $g
    $signBlock = @'
    signingConfigs {
        create("release") {
            if (keystorePropertiesFile.exists()) {
                storeFile = file(keystoreProperties["storeFile"] as String)
                storePassword = keystoreProperties["storePassword"] as String
                keyAlias = keystoreProperties["keyAlias"] as String
                keyPassword = keystoreProperties["keyPassword"] as String
            }
        }
    }
'@
    $signBlock = $signBlock -replace "`r`n", "`n"
    $m = [regex]::Match($g, '(?m)^android \{\n')
    if ($m.Success) {
        $g = $g.Substring(0, $m.Index + $m.Length) + $signBlock + $g.Substring($m.Index + $m.Length)
    } else { Write-Host "MISS    android { block in build.gradle.kts" -ForegroundColor Red }
    # attach signing config to release buildType if present, else create
    if ($g -match '(?m)^\s*buildTypes \{') {
        $g = [regex]::Replace($g, '(?m)(^\s*getByName\("release"\) \{)', "`$1`n            signingConfig = signingConfigs.getByName(`"release`")")
        if ($g -notmatch 'signingConfig = signingConfigs') {
            $g = [regex]::Replace($g, '(?m)(^\s*buildTypes \{)', "`$1`n        getByName(`"release`") {`n            signingConfig = signingConfigs.getByName(`"release`")`n        }")
        }
    } else {
        $bt = @'
    buildTypes {
        getByName("release") {
            signingConfig = signingConfigs.getByName("release")
        }
    }
'@
        $bt = $bt -replace "`r`n", "`n"
        $m2 = [regex]::Match($g, '(?m)^android \{\n')
        $g = $g.Substring(0, $m2.Index + $m2.Length) + $signBlock + $bt + $g.Substring($m2.Index + $m2.Length)
        # remove double signBlock if inserted twice
    }
    [IO.File]::WriteAllText($appGradle, $g)
    Write-Host "PATCHED app/build.gradle.kts (signing)" -ForegroundColor Yellow
} else { Write-Host "SKIP    gradle signing" -ForegroundColor DarkGray }

Write-Host "`nPOLISH APPLIED. Backup files: *.bakP" -ForegroundColor Cyan
Write-Host "NEXT: run build-release.ps1" -ForegroundColor Cyan