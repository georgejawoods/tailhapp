# patch9.ps1 - Android-safe interface getter for tsnet (getifaddrs via cgo)
$ErrorActionPreference = "Stop"
$root = "C:\Users\Gogik\Nextcloud\MyProjects\Rust\tailhapp"
$path = "$root\src-tauri\go-core\ifaddrs_android.go"

$code = @'
//go:build android && cgo

package netcore

/*
#include <stdlib.h>
#include <string.h>
#include <ifaddrs.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <net/if.h>
#include <sys/ioctl.h>
#include <unistd.h>

static int if_mtu(const char *name) {
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) return 0;
    struct ifreq ifr;
    memset(&ifr, 0, sizeof(ifr));
    strncpy(ifr.ifr_name, name, IFNAMSIZ - 1);
    int mtu = 0;
    if (ioctl(fd, SIOCGIFMTU, &ifr) == 0) mtu = ifr.ifr_mtu;
    close(fd);
    return mtu;
}
*/
import "C"

import (
	"fmt"
	"log"
	"net"
	"unsafe"

	"tailscale.com/net/netmon"
)

// Android denies NETLINK_ROUTE to app UIDs, so net.Interfaces() always fails
// with "netlinkrib: permission denied" and tsnet.Start() dies (tailscale#17311).
// getifaddrs(3) on bionic uses ioctl(SIOCGIFCONF), which is permitted.
func init() {
	netmon.RegisterInterfaceGetter(androidInterfaces)
	log.Println("netmon: Android getifaddrs interface getter registered")
}

func androidInterfaces() ([]netmon.Interface, error) {
	// Prefer stdlib when it works (e.g. rooted shell / future Go fix).
	if ifs, err := net.Interfaces(); err == nil && len(ifs) > 0 {
		out := make([]netmon.Interface, len(ifs))
		for i := range ifs {
			out[i].Interface = &ifs[i]
		}
		return out, nil
	}
	return getifaddrsInterfaces()
}

type ifInfo struct {
	name  string
	index int
	flags net.Flags
	mtu   int
	addrs []net.Addr
}

func getifaddrsInterfaces() ([]netmon.Interface, error) {
	var ifap *C.struct_ifaddrs
	if rc := C.getifaddrs(&ifap); rc != 0 {
		return nil, fmt.Errorf("getifaddrs failed: rc=%d", int(rc))
	}
	defer C.freeifaddrs(ifap)

	byName := map[string]*ifInfo{}
	var order []string

	for ifa := ifap; ifa != nil; ifa = ifa.ifa_next {
		if ifa.ifa_name == nil {
			continue
		}
		name := C.GoString(ifa.ifa_name)
		info, ok := byName[name]
		if !ok {
			info = &ifInfo{
				name:  name,
				index: int(C.if_nametoindex(ifa.ifa_name)),
				mtu:   int(C.if_mtu(ifa.ifa_name)),
			}
			if info.mtu == 0 {
				info.mtu = 1500
			}
			f := ifa.ifa_flags
			if f&C.IFF_UP != 0 {
				info.flags |= net.FlagUp
			}
			if f&C.IFF_LOOPBACK != 0 {
				info.flags |= net.FlagLoopback
			}
			if f&C.IFF_BROADCAST != 0 {
				info.flags |= net.FlagBroadcast
			}
			if f&C.IFF_MULTICAST != 0 {
				info.flags |= net.FlagMulticast
			}
			if f&C.IFF_POINTOPOINT != 0 {
				info.flags |= net.FlagPointToPoint
			}
			byName[name] = info
			order = append(order, name)
		}
		if addr := sockaddrToIPNet(ifa.ifa_addr, ifa.ifa_netmask); addr != nil {
			info.addrs = append(info.addrs, addr)
		}
	}

	out := make([]netmon.Interface, 0, len(order))
	for _, name := range order {
		info := byName[name]
		ni := &net.Interface{
			Index: info.index,
			MTU:   info.mtu,
			Name:  info.name,
			Flags: info.flags,
			// HardwareAddr intentionally nil: Android hides MACs from apps.
		}
		out = append(out, netmon.Interface{
			Interface: ni,
			AltAddrs:  info.addrs, // avoids net.Interface.Addrs() -> netlink
		})
	}
	if len(out) == 0 {
		return nil, fmt.Errorf("getifaddrs returned no interfaces")
	}
	return out, nil
}

func sockaddrToIPNet(sa, mask *C.struct_sockaddr) net.Addr {
	if sa == nil {
		return nil
	}
	switch sa.sa_family {
	case C.AF_INET:
		s := (*C.struct_sockaddr_in)(unsafe.Pointer(sa))
		ip := make(net.IP, net.IPv4len)
		copy(ip, (*[4]byte)(unsafe.Pointer(&s.sin_addr))[:])
		m := net.IPMask(net.CIDRMask(32, 32))
		if mask != nil && mask.sa_family == C.AF_INET {
			mm := (*C.struct_sockaddr_in)(unsafe.Pointer(mask))
			m = net.IPMask((*[4]byte)(unsafe.Pointer(&mm.sin_addr))[:])
		}
		return &net.IPNet{IP: ip, Mask: m}
	case C.AF_INET6:
		s := (*C.struct_sockaddr_in6)(unsafe.Pointer(sa))
		ip := make(net.IP, net.IPv6len)
		copy(ip, (*[16]byte)(unsafe.Pointer(&s.sin6_addr))[:])
		m := net.IPMask(net.CIDRMask(128, 128))
		if mask != nil && mask.sa_family == C.AF_INET6 {
			mm := (*C.struct_sockaddr_in6)(unsafe.Pointer(mask))
			m = net.IPMask((*[16]byte)(unsafe.Pointer(&mm.sin6_addr))[:])
		}
		return &net.IPNet{IP: ip, Mask: m}
	}
	return nil
}
'@
[IO.File]::WriteAllText($path, ($code -replace "`r`n", "`n"))
Write-Host "WROTE $path" -ForegroundColor Green