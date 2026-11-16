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
activeTunFd int = -1
)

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

inbounds, ok := configMap["inbounds"].([]interface{})
if !ok {
inbounds = []interface{}{}
}

inbounds = append(inbounds, map[string]interface{}{
"tag":      "tun-driver",
"protocol": "tun",
"settings": map[string]interface{}{
"fd":        dupFd,
"mtu":       1500,
"stack":     "gvisor",
"autoRoute": false,
},
"sniffing": map[string]interface{}{
"enabled":      true,
"destOverride": []string{"http", "tls", "quic"},
},
})
configMap["inbounds"] = inbounds

modifiedConfig, err := json.Marshal(configMap)
if err != nil {
return fmt.Errorf("failed to marshal modified config: %w", err)
}

pbConfig, err := core.LoadConfig("json", bytes.NewReader(modifiedConfig))
if err != nil {
return fmt.Errorf("failed to load xray config: %w", err)
}

instance, err := core.New(pbConfig)
if err != nil {
return fmt.Errorf("failed to create xray instance: %w", err)
}

if err := instance.Start(); err != nil {
return fmt.Errorf("failed to start xray: %w", err)
}
xrayServer = instance
log.Println("Xray core started successfully (Build v3)")

cleanKey := strings.TrimSpace(tsAuthKey)
hasState := hasTailscaleState(tsStateDir)
log.Printf("Tailscale check: keyProvided=%v, hasState=%v, dir=%s", cleanKey != "", hasState, tsStateDir)

if cleanKey != "" || hasState {
_ = os.Setenv("TS_NO_NETMON", "1")
ts := &tsnet.Server{
Dir:       tsStateDir,
AuthKey:   cleanKey,
Hostname:  "tailhapp-android",
Logf:      log.Printf,
Ephemeral: false,
}
tsServer = ts

go func() {
log.Println("Starting Tailscale tsnet...")
if err := ts.Start(); err != nil {
log.Printf("Tailscale tsnet start error: %v", err)
return
}

// Включаем приём анонсированных subnet routes (например, 192.168.1.0/24)
if lc, err := ts.LocalClient(); err == nil {
ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
_, err = lc.EditPrefs(ctx, &ipn.MaskedPrefs{
Prefs: ipn.Prefs{
RouteAll: true,
},
RouteAllSet: true,
})
cancel()
if err != nil {
log.Printf("Tailscale EditPrefs(RouteAll=true) warning: %v", err)
} else {
log.Println("Tailscale subnet routing (RouteAll=true) enabled")
}
}

ln, err := net.Listen("tcp", "127.0.0.1:1055")
if err != nil {
log.Printf("Tailscale SOCKS5 listen error: %v", err)
return
}
mu.Lock()
socksLn = ln
mu.Unlock()

log.Printf("Tailscale SOCKS5 listening on %s", ln.Addr())
srv := &socks5.Server{
Dialer: ts.Dial,
Logf:   log.Printf,
}
_ = srv.Serve(ln)
}()
} else {
log.Println("Tailscale skipped: empty AuthKey and no saved state in dir")
}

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
oldTs := tsServer
tsServer = nil
go func() { _ = oldTs.Close() }()
}
}

func StopEngine() {
mu.Lock()
defer mu.Unlock()
stopLocked()
log.Println("Engine stopped (Build v3)")
}
