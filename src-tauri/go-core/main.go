package netcore

import (
"bytes"
"encoding/json"
"fmt"
"log"
"net"
"os"
"strings"
"sync"

"github.com/xtls/xray-core/core"
_ "github.com/xtls/xray-core/main/distro/all"
"tailscale.com/net/socks5"
"tailscale.com/tsnet"
)

var (
mu         sync.Mutex
xrayServer *core.Instance
tsServer   *tsnet.Server
socksLn    net.Listener
)

// StartEngine запускает Xray с переданным TUN file descriptor и (опционально) Tailscale (tsnet)
func StartEngine(tunFd int, xrayJson string, tsStateDir string, tsAuthKey string) error {
mu.Lock()
defer mu.Unlock()

if xrayServer != nil {
_ = xrayServer.Close()
xrayServer = nil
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

// 1. Модифицируем конфиг Xray, добавляя TUN inbound от Android VpnService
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
"fd":        tunFd,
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

// 2. Загружаем конфиг и запускаем ядро Xray (основной VPN-туннель запускается первым)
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
log.Println("Xray core started successfully")

// 3. Запускаем Tailscale (tsnet) в фоне, если задан ключ или сохранён state
cleanKey := strings.TrimSpace(tsAuthKey)
if cleanKey != "" || hasTailscaleState(tsStateDir) {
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
if err := ts.Start(); err != nil {
log.Printf("Tailscale tsnet start warning (non-fatal): %v", err)
return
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
if err := srv.Serve(ln); err != nil {
log.Printf("TS SOCKS5 serve stopped: %v", err)
}
}()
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

// StopEngine останавливает Xray мгновенно и завершает Tailscale в фоне
func StopEngine() {
mu.Lock()
defer mu.Unlock()

if xrayServer != nil {
_ = xrayServer.Close()
xrayServer = nil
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
log.Println("Engine stopped")
}