package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"net"
	"net/netip"
	"strings"
	"sync/atomic"

	"tailscale.com/net/netmon"
)

var androidLink atomic.Pointer[netmon.Interface]

func init() {
	// Android app UIDs cannot query interfaces via netlink. Use the active
	// network's LinkProperties, which the Android wrapper supplies.
	netmon.RegisterInterfaceGetter(func() ([]netmon.Interface, error) {
		if link := androidLink.Load(); link != nil {
			return []netmon.Interface{*link}, nil
		}
		return nil, nil
	})
}

//export ar_tailnet_android_network
func ar_tailnet_android_network(name *C.char, mtu C.int, prefixes *C.char) {
	ifName := C.GoString(name)
	if ifName == "" {
		androidLink.Store(nil)
	} else {
		addrs := []net.Addr{}
		for _, text := range strings.Fields(C.GoString(prefixes)) {
			prefix, err := netip.ParsePrefix(text)
			if err == nil {
				ip := prefix.Addr().AsSlice()
				addrs = append(addrs, &net.IPNet{IP: ip, Mask: net.CIDRMask(prefix.Bits(), 8*len(ip))})
			}
		}
		androidLink.Store(&netmon.Interface{
			Interface: &net.Interface{Name: ifName, MTU: int(mtu), Flags: net.FlagUp | net.FlagRunning},
			AltAddrs:  addrs,
		})
	}
	netmon.UpdateLastKnownDefaultRouteInterface(ifName)
	// Android's polling fallback wakes only every ten minutes. Tell the
	// running node to recheck its routes as soon as the app detects a change.
	if server, _, err := current(); err == nil {
		if monitor, ok := server.Sys().NetMon.GetOK(); ok {
			monitor.InjectEvent()
		}
	}
}
