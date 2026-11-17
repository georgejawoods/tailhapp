# patch11.ps1 - pass tun fd via XRAY_TUN_FD env (the only way xray reads it)
$ErrorActionPreference = "Stop"
$goMain = "C:\Users\Gogik\Nextcloud\MyProjects\Rust\tailhapp\src-tauri\go-core\main.go"
if ((Test-Path $goMain) -and -not (Test-Path "$goMain.bak11")) { Copy-Item $goMain "$goMain.bak11" }

$code = @'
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

	// Xray tun inbound reads the fd ONLY from this env var (proxy/tun/tun_android.go).
	// settings.fd does not exist and is silently ignored.
	fdStr := strconv.Itoa(dupFd)
	_ = os.Setenv("XRAY_TUN_FD", fdStr)
	_ = os.Setenv("xray.tun.fd", fdStr)
	log.Printf("XRAY_TUN_FD=%s", fdStr)

	var configMap map[string]interface{}
	if err := json.Unmarshal([]byte(xrayJson), &configMap); err != nil {
		return fmt.Errorf("invalid xray config: %w", err)
	}

	inbounds, _ := configMap["inbounds"].([]interface{})
	inbounds = append(inbounds, map[string]interface{}{
		"tag":      "tun-driver",
		"protocol": "tun",
		"settings": map[string]interface{}{
			"mtu": 1500,
			"MTU": 1500,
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
	log.Println("Xray started (tun inbound via XRAY_TUN_FD, routeOnly sniffing)")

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

	// Android has no HOME/TMPDIR env: logtail panics without a writable dir.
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
[IO.File]::WriteAllText($goMain, ($code -replace "`r`n", "`n"))
Write-Host "WROTE $goMain" -ForegroundColor Green