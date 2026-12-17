package core

import (
	"context"
	"crypto/sha256"
	"fmt"
	"math/bits"
	"net"
	"net/netip"
	"slices"
	"strings"
	"syscall"
	"unsafe"

	"golang.org/x/sys/windows"
)

// The fingerprint stays in memory. Virtual route churn (including our own TUN)
// must never trigger an extension action.
func physicalRoutes() physicalPath {
	var path physicalPath
	var parts []string
	interfaces, _ := net.Interfaces()
	for _, iface := range interfaces {
		if iface.Flags&net.FlagUp == 0 || iface.Flags&net.FlagLoopback != 0 {
			continue
		}
		row := windows.MibIfRow2{InterfaceIndex: uint32(iface.Index)}
		if windows.GetIfEntry2Ex(windows.MibIfEntryNormalWithoutStatistics, &row) != nil || row.OperStatus != 1 || row.InterfaceAndOperStatusFlags&1 == 0 || (row.Type != 6 && row.Type != 71) {
			continue
		}
		desc := strings.ToLower(iface.Name + " " + windows.UTF16ToString(row.Description[:]))
		if strings.Contains(desc, "virtual") || strings.Contains(desc, "mihomo") || strings.Contains(desc, "tun") || strings.Contains(desc, "vpn") {
			continue
		}
		addrs, err := iface.Addrs()
		if err != nil {
			continue
		}
		parts = append(parts, fmt.Sprint("interface/", row.InterfaceLuid, "/", row.NetworkGuid))
		var v4, v6 bool
		for _, addr := range addrs {
			prefix, err := netip.ParsePrefix(addr.String())
			if err != nil || !prefix.Addr().IsGlobalUnicast() {
				continue
			}
			if prefix.Addr().Is4() {
				v4 = true
			} else if publicEntryIP(prefix.Addr()) {
				v6 = true
			}
			parts = append(parts, fmt.Sprint(row.InterfaceLuid, "/", addr))
		}
		path.consider(row.InterfaceLuid, row.InterfaceIndex, v4, v6, &parts)
	}
	slices.Sort(parts)
	path.signature = sha256.Sum256([]byte(strings.Join(parts, "|")))
	return path
}

func (p *physicalPath) consider(luid uint64, index uint32, v4, v6 bool, parts *[]string) {
	for _, family := range []uint16{windows.AF_INET, windows.AF_INET6} {
		is6 := family == windows.AF_INET6
		if is6 && !v6 || !is6 && !v4 {
			continue
		}
		iface := windows.MibIpInterfaceRow{Family: family, InterfaceLuid: luid}
		if windows.GetIpInterfaceEntry(&iface) != nil || iface.Connected == 0 || iface.DisableDefaultRoutes != 0 {
			continue
		}
		var table *windows.MibIpForwardTable2
		if windows.GetIpForwardTable2(family, &table) != nil {
			continue
		}
		for _, route := range table.Rows() {
			if route.InterfaceLuid != luid || route.DestinationPrefix.PrefixLength != 0 || route.Loopback != 0 || route.ValidLifetime == 0 {
				continue
			}
			score := uint64(iface.Metric) + uint64(route.Metric)
			*parts = append(*parts, fmt.Sprint(family, "/", luid, "/", index, "/", score, "/", route.NextHop))
			slot := &p.v4
			if is6 {
				slot = &p.v6
			}
			if slot.index == 0 || score < slot.metric || score == slot.metric && index < slot.index {
				*slot = physicalRoute{index, score}
			}
		}
		windows.FreeMibTable(unsafe.Pointer(table))
	}
}

func (p physicalPath) dial(ctx context.Context, ip netip.Addr, port string) (net.Conn, error) {
	index, level, network := bits.ReverseBytes32(p.v4.index), windows.IPPROTO_IP, "tcp4"
	if ip.Is6() {
		index, level, network = p.v6.index, windows.IPPROTO_IPV6, "tcp6"
	}
	if index == 0 || !publicEntryIP(ip) {
		return nil, errPhysical
	}
	d := net.Dialer{Control: func(_, _ string, c syscall.RawConn) error {
		var bindErr error
		if err := c.Control(func(fd uintptr) { bindErr = windows.SetsockoptInt(windows.Handle(fd), level, 31, int(index)) }); err != nil || bindErr != nil {
			return errPhysical
		}
		return nil
	}}
	return d.DialContext(ctx, network, net.JoinHostPort(ip.String(), port))
}
