package core

import (
	"bufio"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"errors"
	"io"
	"math/big"
	"net"
	"net/netip"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/adapter/outbound"
	"github.com/metacubex/mihomo/adapter/outboundgroup"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	P "github.com/metacubex/mihomo/constant/provider"
	"github.com/miekg/dns"
)

type stubOutboundProxy struct {
	*outbound.Base
	dials     atomic.Int64
	onDial    func(ctx context.Context, meta *C.Metadata) (C.Conn, error)
	reenterOn *adapter.Proxy
}

func newStubOutbound(name, pdName string) *stubOutboundProxy {
	return &stubOutboundProxy{
		Base: outbound.NewBase(outbound.BaseOption{
			Name:         name,
			Type:         C.Trojan,
			ProviderName: pdName,
			UDP:          true,
		}),
	}
}

func (p *stubOutboundProxy) DialContext(ctx context.Context, metadata *C.Metadata) (C.Conn, error) {
	p.dials.Add(1)
	if p.reenterOn != nil {
		// Verify runtime depth guard prevents reentering directFallback.
		if _, _, handled := directFallback.current.dial(ctx, p.reenterOn, metadata); handled {
			return nil, errors.New("unexpected_reentry")
		}
	}
	if p.onDial != nil {
		return p.onDial(ctx, metadata)
	}
	a, b := net.Pipe()
	go func() {
		_, _ = io.Copy(io.Discard, b)
		_ = b.Close()
	}()
	return outbound.NewConn(a, p), nil
}

func makeSelfSignedTLS(t *testing.T, dnsName string) (tls.Certificate, *x509.CertPool) {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(1),
		Subject:      pkix.Name{CommonName: dnsName},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     time.Now().Add(time.Hour),
		KeyUsage:     x509.KeyUsageKeyEncipherment | x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		DNSNames:     []string{dnsName},
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	cert, err := x509.ParseCertificate(der)
	if err != nil {
		t.Fatal(err)
	}
	pool := x509.NewCertPool()
	pool.AddCert(cert)
	return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key}, pool
}

type directTestProvider struct {
	extensionTestProvider
}

func (*directTestProvider) Touch() {}

func directFixture(t *testing.T) (*config.Config, *adapter.Proxy, *stubOutboundProxy, directFallbackRequest) {
	t.Helper()
	directProxy := adapter.NewProxy(outbound.NewDirect())
	fbNode := newStubOutbound("backup-leaf", "backup-src")
	fbProxy := adapter.NewProxy(fbNode)

	fbSel, err := outboundgroup.NewSelector(outboundgroup.GroupCommonOption{Name: "BackupGroup"}, outboundgroup.SelectorOption{}, nil, []P.ProxyProvider{
		&directTestProvider{extensionTestProvider{version: 1, nodes: []C.Proxy{fbProxy}}},
	})
	if err != nil {
		t.Fatal(err)
	}
	fbGroup := adapter.NewProxy(fbSel)

	targetSel, err := outboundgroup.NewSelector(outboundgroup.GroupCommonOption{Name: "Domestic"}, outboundgroup.SelectorOption{}, nil, []P.ProxyProvider{
		&directTestProvider{extensionTestProvider{version: 1, nodes: []C.Proxy{directProxy, fbGroup}}},
	})
	if err != nil {
		t.Fatal(err)
	}
	targetGroup := adapter.NewProxy(targetSel)

	cfg := &config.Config{
		LedgerProfile: 11,
		DNS: &config.DNS{
			FakeIPRange:  netip.MustParsePrefix("198.18.0.0/16"),
			FakeIPRange6: netip.MustParsePrefix("2001:2::/48"),
		},
		Proxies: map[string]C.Proxy{
			"DIRECT":      directProxy,
			"Domestic":    targetGroup,
			"BackupGroup": fbGroup,
		},
	}
	req := directFallbackRequest{
		Op:                 "apply",
		ProfileID:          11,
		Serial:             100,
		TargetGroup:        "Domestic",
		FallbackGroup:      "BackupGroup",
		Mode:               "auto",
		Schedule:           directSchedule{Weekdays: []int{1, 2, 3, 4, 5}, StartSec: 3600, EndSec: 6*3600 + 30*60 + 20},
		RestrictedPorts:    []int{80, 443, 8080},
		SelectionTimeoutMs: 1200,
		StaggerMs:          50,
		PositiveTtlSec:     300,
		NegativeTtlSec:     20,
		FallbackTimeoutMs:  2000,
	}
	return cfg, targetGroup, fbNode, req
}

func TestDirectFallbackOffAndGraphValidation(t *testing.T) {
	stopDirectFallback()
	if adapter.DirectFallbackLookup.Load() != nil {
		t.Fatal("hook must be nil by default")
	}
	cfg, targetGroup, _, req := directFixture(t)
	path := physicalPath{v4: physicalRoute{index: 1}}

	// Reserved names rejected.
	for _, pair := range [][2]string{
		{"DIRECT", "BackupGroup"},
		{"GLOBAL", "BackupGroup"},
		{"Domestic", "DIRECT"},
		{"Domestic", "REJECT"},
		{"Domestic", "Domestic"},
	} {
		bad := req
		bad.TargetGroup, bad.FallbackGroup = pair[0], pair[1]
		if buildDirectFallback(cfg, bad, 1, path) != nil {
			t.Fatalf("expected reject for %v", pair)
		}
	}

	// Transitive cycle fallback -> mid -> target rejected.
	midSel, err := outboundgroup.NewSelector(outboundgroup.GroupCommonOption{Name: "Mid"}, outboundgroup.SelectorOption{}, nil, []P.ProxyProvider{
		&extensionTestProvider{version: 1, nodes: []C.Proxy{targetGroup}},
	})
	if err != nil {
		t.Fatal(err)
	}
	midGroup := adapter.NewProxy(midSel)
	cycSel, err := outboundgroup.NewSelector(outboundgroup.GroupCommonOption{Name: "CycleBackup"}, outboundgroup.SelectorOption{}, nil, []P.ProxyProvider{
		&extensionTestProvider{version: 1, nodes: []C.Proxy{midGroup}},
	})
	if err != nil {
		t.Fatal(err)
	}
	cfg.Proxies["Mid"] = midGroup
	cfg.Proxies["CycleBackup"] = adapter.NewProxy(cycSel)
	cycReq := req
	cycReq.FallbackGroup = "CycleBackup"
	if buildDirectFallback(cfg, cycReq, 1, path) != nil {
		t.Fatal("expected cycle rejection")
	}

	// Wrong profile rejected.
	wrongProfile := req
	wrongProfile.ProfileID = 99
	if buildDirectFallback(cfg, wrongProfile, 1, path) != nil {
		t.Fatal("expected profile mismatch rejection")
	}
}

func TestDirectFallbackScheduleAndCrossMidnight(t *testing.T) {
	loc := time.Local
	// Standard weekday 01:00:00 .. 06:30:20
	weekdaySched := directSchedule{Weekdays: []int{1, 2, 3, 4, 5}, StartSec: 3600, EndSec: 6*3600 + 30*60 + 20}
	mon0059 := time.Date(2026, 12, 14, 0, 59, 59, 0, loc) // Monday
	mon0100 := time.Date(2026, 12, 14, 1, 0, 0, 0, loc)
	mon063019 := time.Date(2026, 12, 14, 6, 30, 19, 0, loc)
	mon063020 := time.Date(2026, 12, 14, 6, 30, 20, 0, loc)
	sat0200 := time.Date(2026, 12, 19, 2, 0, 0, 0, loc) // Saturday
	if effectiveDirectMode("auto", weekdaySched, mon0059) != "day" ||
		effectiveDirectMode("auto", weekdaySched, mon0100) != "night" ||
		effectiveDirectMode("auto", weekdaySched, mon063019) != "night" ||
		effectiveDirectMode("auto", weekdaySched, mon063020) != "day" ||
		effectiveDirectMode("auto", weekdaySched, sat0200) != "day" {
		t.Fatal("standard weekday schedule failed")
	}
	if effectiveDirectMode("day", weekdaySched, mon0100) != "day" ||
		effectiveDirectMode("night", weekdaySched, mon063020) != "night" {
		t.Fatal("explicit override failed")
	}

	// Cross-midnight window: Fri 23:00 -> Sat 06:30 (weekday list: Mon-Fri)
	cross := directSchedule{Weekdays: []int{1, 2, 3, 4, 5}, StartSec: 23 * 3600, EndSec: 6*3600 + 30*60}
	fri2330 := time.Date(2026, 12, 18, 23, 30, 0, 0, loc)    // Friday
	sat0100 := time.Date(2026, 12, 19, 1, 0, 0, 0, loc)      // Saturday early morning belongs to Friday window
	sat2330 := time.Date(2026, 12, 19, 23, 30, 0, 0, loc)    // Saturday night NOT in Mon-Fri
	mon0100Cross := time.Date(2026, 12, 21, 1, 0, 0, 0, loc) // Monday early morning belongs to Sunday -> NOT in Mon-Fri
	if effectiveDirectMode("auto", cross, fri2330) != "night" ||
		effectiveDirectMode("auto", cross, sat0100) != "night" ||
		effectiveDirectMode("auto", cross, sat2330) != "day" ||
		effectiveDirectMode("auto", cross, mon0100Cross) != "day" {
		t.Fatal("cross-midnight schedule failed")
	}
}

func TestDirectFallbackUnsafeTargetsNeverFallback(t *testing.T) {
	cfg, targetGroup, fbNode, req := directFixture(t)
	path := physicalPath{v4: physicalRoute{index: 1}, v6: physicalRoute{index: 2}}
	s := buildDirectFallback(cfg, req, 1, path)
	defer s.cancel()
	s.detectRoute = nil

	unsafeMetas := []*C.Metadata{
		{NetWork: C.TCP, Host: "localhost", DstPort: 443},
		{NetWork: C.TCP, Host: "localhost..", DstPort: 443},
		{NetWork: C.TCP, Host: "sub.localhost", DstPort: 443},
		{NetWork: C.TCP, Host: "sub.localhost..", DstPort: 443},
		{NetWork: C.TCP, Host: "printer.local", DstPort: 80},
		{NetWork: C.TCP, Host: "printer.local..", DstPort: 80},
		{NetWork: C.TCP, Host: "127.0.0.1", DstPort: 443},
		{NetWork: C.TCP, Host: "127.0.0.1..", DstPort: 443},
		{NetWork: C.TCP, Host: "127.1", DstPort: 443},
		{NetWork: C.TCP, Host: "0177.0.0.1", DstPort: 443},
		{NetWork: C.TCP, Host: "0x7f.0.0.1", DstPort: 443},
		{NetWork: C.TCP, Host: "10.0.0.1", DstPort: 443},
		{NetWork: C.TCP, Host: "192.168.1.1", DstPort: 80},
		{NetWork: C.TCP, Host: "169.254.169.254", DstPort: 80},
		{NetWork: C.TCP, Host: "198.18.0.22", DstPort: 443},
		{NetWork: C.TCP, Host: "fe80::1", DstPort: 443},
		{NetWork: C.TCP, Host: "fc00::1", DstPort: 443},
		{NetWork: C.TCP, Host: "2001:2::1", DstPort: 443},
		{NetWork: C.TCP, DstIP: netip.MustParseAddr("127.0.0.1"), DstPort: 443},
		{NetWork: C.TCP, Host: "corp.example", DstIP: netip.MustParseAddr("10.0.0.5"), DstPort: 443},
		{NetWork: C.TCP, Host: "example.com", DstPort: 0},
	}
	for _, meta := range unsafeMetas {
		_, err, handled := s.dial(t.Context(), targetGroup, meta)
		if !handled || !errors.Is(err, errUnsafeTarget) {
			t.Fatalf("expected unsafe rejection for %+v, got handled=%v err=%v", meta, handled, err)
		}
	}

	// DNS rebinding returning 127.0.0.1 must also fail closed without touching fallbackProxy.
	s.resolveDNS = func(_ context.Context, _ physicalPath, host string, qtype uint16) (directDNSAnswer, error) {
		q := entryQuery(host, qtype, "")
		r := new(dns.Msg).SetReply(q)
		if qtype == dns.TypeA {
			r.Answer = []dns.RR{&dns.A{Hdr: dns.RR_Header{Name: q.Question[0].Name, Rrtype: dns.TypeA, Class: dns.ClassINET, Ttl: 60}, A: net.ParseIP("127.0.0.1")}}
		}
		return directAnswer(q, r, s.fake)
	}
	_, err, handled := s.dial(t.Context(), targetGroup, &C.Metadata{NetWork: C.TCP, Host: "rebind.example", DstPort: 443})
	if !handled || !errors.Is(err, errUnsafeTarget) {
		t.Fatalf("expected DNS rebinding fail-closed, got handled=%v err=%v", handled, err)
	}

	// Night mode skipping IPv4 direct must STILL check A records before fallbackProxy.
	nightReq := req
	nightReq.Mode = "night"
	sn := buildDirectFallback(cfg, nightReq, 1, physicalPath{v4: physicalRoute{index: 1}})
	defer sn.cancel()
	sn.detectRoute = nil
	sn.resolveDNS = s.resolveDNS
	_, err, handled = sn.dial(t.Context(), targetGroup, &C.Metadata{NetWork: C.TCP, Host: "night-rebind.example", DstPort: 443})
	if !handled || !errors.Is(err, errUnsafeTarget) {
		t.Fatalf("expected night-mode A rebinding fail-closed, got handled=%v err=%v", handled, err)
	}

	// IPv4-only NIC must STILL catch AAAA ::1 before fallbackProxy.
	sn.resolveDNS = func(_ context.Context, _ physicalPath, host string, qtype uint16) (directDNSAnswer, error) {
		q := entryQuery(host, qtype, "")
		r := new(dns.Msg).SetReply(q)
		if qtype == dns.TypeAAAA {
			r.Answer = []dns.RR{&dns.AAAA{Hdr: dns.RR_Header{Name: q.Question[0].Name, Rrtype: dns.TypeAAAA, Class: dns.ClassINET, Ttl: 60}, AAAA: net.ParseIP("::1")}}
		}
		return directAnswer(q, r, sn.fake)
	}
	_, err, handled = sn.dial(t.Context(), targetGroup, &C.Metadata{NetWork: C.TCP, Host: "v6-rebind.example", DstPort: 443})
	if !handled || !errors.Is(err, errUnsafeTarget) {
		t.Fatalf("expected IPv4-only AAAA rebinding fail-closed, got handled=%v err=%v", handled, err)
	}

	// Conflicting CNAME + A mix must be unsafe, never falling back.
	sn.resolveDNS = func(_ context.Context, _ physicalPath, host string, qtype uint16) (directDNSAnswer, error) {
		q := entryQuery(host, qtype, "")
		r := new(dns.Msg).SetReply(q)
		if qtype == dns.TypeA {
			r.Answer = []dns.RR{
				&dns.CNAME{Hdr: dns.RR_Header{Name: q.Question[0].Name, Rrtype: dns.TypeCNAME, Class: dns.ClassINET}, Target: "other.example."},
				&dns.A{Hdr: dns.RR_Header{Name: q.Question[0].Name, Rrtype: dns.TypeA, Class: dns.ClassINET}, A: net.ParseIP("1.1.1.1")},
			}
		}
		return directAnswer(q, r, sn.fake)
	}
	_, err, handled = sn.dial(t.Context(), targetGroup, &C.Metadata{NetWork: C.TCP, Host: "mixed.example", DstPort: 443})
	if !handled || !errors.Is(err, errUnsafeTarget) {
		t.Fatalf("expected conflicting CNAME+A fail-closed, got handled=%v err=%v", handled, err)
	}

	// Single-family DNS error (e.g. AAAA returns public IP but A fails with errUpstream)
	// must fail closed instead of bypassing dual-stack safety verification.
	sn.resolveDNS = func(_ context.Context, _ physicalPath, host string, qtype uint16) (directDNSAnswer, error) {
		if qtype == dns.TypeAAAA {
			return directDNSAnswer{ips: []netip.Addr{netip.MustParseAddr("2606:4700:4700::1111")}, minTTL: 60 * time.Second}, nil
		}
		return directDNSAnswer{}, errUpstream
	}
	_, err, handled = sn.dial(t.Context(), targetGroup, &C.Metadata{NetWork: C.TCP, Host: "partial-err.example", DstPort: 443})
	if !handled || !errors.Is(err, errUnsafeTarget) {
		t.Fatalf("expected single-family DNS error fail-closed, got handled=%v err=%v", handled, err)
	}

	if fbNode.dials.Load() != 0 {
		t.Fatalf("unsafe targets must never reach fallbackProxy, got %d dials", fbNode.dials.Load())
	}
	if s.rejectedUnsafe.Load() != int64(len(unsafeMetas)+1) {
		t.Fatalf("unexpected rejectedUnsafe count %d", s.rejectedUnsafe.Load())
	}
}

func TestDirectFallbackL7ProbesAndSeparation(t *testing.T) {
	cfg, targetGroup, fbNode, req := directFixture(t)
	req.Mode = "day"
	path := physicalPath{v4: physicalRoute{index: 1}}
	s := buildDirectFallback(cfg, req, 1, path)
	defer s.cancel()
	s.detectRoute = nil

	// 1. Isolated TLS server on 127.0.0.1:0 with valid cert for tls.example.
	cert, pool := makeSelfSignedTLS(t, "tls.example")
	s.roots = pool
	tlsLn, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer tlsLn.Close()
	var tlsAccepts atomic.Int64
	go func() {
		for {
			c, err := tlsLn.Accept()
			if err != nil {
				return
			}
			n := tlsAccepts.Add(1)
			go func(conn net.Conn, idx int64) {
				defer conn.Close()
				if idx == 1 {
					// First connection is the L7 TLS verification probe.
					tc := tls.Server(conn, &tls.Config{Certificates: []tls.Certificate{cert}})
					_ = tc.Handshake()
					return
				}
				// Second connection is the fresh business connection (no probe bytes replayed).
				_, _ = conn.Write([]byte("BUSINESS_OK"))
			}(c, n)
		}
	}()

	// 2. Isolated HTTP server on 127.0.0.1:0 for port 80 HEAD probe.
	httpLn, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer httpLn.Close()
	var httpAccepts atomic.Int64
	go func() {
		for {
			c, err := httpLn.Accept()
			if err != nil {
				return
			}
			n := httpAccepts.Add(1)
			go func(conn net.Conn, idx int64) {
				defer conn.Close()
				if idx == 1 {
					line, _ := bufio.NewReader(conn).ReadString('\n')
					if strings.HasPrefix(line, "HEAD / HTTP/1.1") {
						_, _ = conn.Write([]byte("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"))
					}
					return
				}
				_, _ = conn.Write([]byte("HTTP_BUSINESS"))
			}(c, n)
		}
	}()

	s.resolveDNS = func(_ context.Context, _ physicalPath, _ string, qtype uint16) (directDNSAnswer, error) {
		if qtype == dns.TypeA {
			return directDNSAnswer{ips: []netip.Addr{netip.MustParseAddr("1.1.1.1")}, minTTL: 60 * time.Second}, nil
		}
		return directDNSAnswer{}, nil
	}
	s.dialPhysical = func(ctx context.Context, _ physicalPath, _ netip.Addr, port string) (net.Conn, error) {
		target := tlsLn.Addr().String()
		if port == "80" {
			target = httpLn.Addr().String()
		}
		return (&net.Dialer{}).DialContext(ctx, "tcp4", target)
	}

	// Valid TLS host passes probe (accept #1) and returns fresh business conn (accept #2).
	c, err, handled := s.dial(t.Context(), targetGroup, &C.Metadata{NetWork: C.TCP, Host: "tls.example", DstPort: 443})
	if !handled || err != nil {
		t.Fatalf("expected TLS direct success, got handled=%v err=%v", handled, err)
	}
	buf := make([]byte, 16)
	n, _ := c.Read(buf)
	_ = c.Close()
	if string(buf[:n]) != "BUSINESS_OK" {
		t.Fatalf("expected fresh business conn, got %q", string(buf[:n]))
	}
	if tlsAccepts.Load() != 2 || c.Chains().Last() != "DIRECT" || c.ProviderChains().Last() != "" {
		t.Fatalf("probe/business separation or chain mismatch: accepts=%d chains=%v providers=%q", tlsAccepts.Load(), c.Chains(), c.ProviderChains().Last())
	}

	// Wrong-SNI host fails strict TLS probe and cleanly falls back to backupProxy with provider chain intact.
	fbConn, err, handled := s.dial(t.Context(), targetGroup, &C.Metadata{NetWork: C.TCP, Host: "wrong-sni.example", DstPort: 443})
	if !handled || err != nil {
		t.Fatalf("expected fallback on wrong cert, got err=%v", err)
	}
	if fbNode.dials.Load() != 1 || fbConn.ProviderChains().Last() != "backup-src" {
		t.Fatalf("expected fallback leaf provider attribution, dials=%d providers=%v", fbNode.dials.Load(), fbConn.ProviderChains())
	}
	_ = fbConn.Close()

	// Port 80 HEAD probe passes and returns fresh business conn.
	hc, err, handled := s.dial(t.Context(), targetGroup, &C.Metadata{NetWork: C.TCP, Host: "http.example", DstPort: 80})
	if !handled || err != nil {
		t.Fatalf("expected HTTP HEAD direct success, got err=%v", err)
	}
	n, _ = hc.Read(buf)
	_ = hc.Close()
	if string(buf[:n]) != "HTTP_BUSINESS" || httpAccepts.Load() != 2 {
		t.Fatalf("unexpected HTTP result %q accepts=%d", string(buf[:n]), httpAccepts.Load())
	}

	// Second request hits cache (no extra probe).
	hc2, err, handled := s.dial(t.Context(), targetGroup, &C.Metadata{NetWork: C.TCP, Host: "http.example", DstPort: 80})
	if !handled || err != nil {
		t.Fatalf("expected cached HTTP direct, got err=%v", err)
	}
	_ = hc2.Close()
	if s.cacheHits.Load() < 1 {
		t.Fatal("expected cache hit")
	}
}

func TestDirectFallbackNightModeManualOverrideAndNoNIC(t *testing.T) {
	cfg, targetGroup, fbNode, req := directFixture(t)
	req.Mode = "night"
	path := physicalPath{v4: physicalRoute{index: 1}, v6: physicalRoute{index: 2}}
	s := buildDirectFallback(cfg, req, 1, path)
	defer s.cancel()
	s.detectRoute = nil

	var dialedV4, dialedV6 atomic.Int64
	s.resolveDNS = func(_ context.Context, _ physicalPath, host string, qtype uint16) (directDNSAnswer, error) {
		if qtype == dns.TypeAAAA && host == "v6ok.example" {
			return directDNSAnswer{ips: []netip.Addr{netip.MustParseAddr("2606:4700:4700::1111")}, minTTL: 60 * time.Second}, nil
		}
		if qtype == dns.TypeA {
			return directDNSAnswer{ips: []netip.Addr{netip.MustParseAddr("1.1.1.1")}, minTTL: 60 * time.Second}, nil
		}
		return directDNSAnswer{}, nil
	}
	s.dialPhysical = func(_ context.Context, _ physicalPath, ip netip.Addr, _ string) (net.Conn, error) {
		if ip.Is6() {
			dialedV6.Add(1)
		} else {
			dialedV4.Add(1)
		}
		a, b := net.Pipe()
		go func() {
			_, _ = io.Copy(io.Discard, b)
			_ = b.Close()
		}()
		return a, nil
	}

	// Night mode on restricted port 443 with no IPv6: MUST skip IPv4 and go directly to fallbackProxy.
	c, err, handled := s.dial(t.Context(), targetGroup, &C.Metadata{NetWork: C.TCP, Host: "v4only.example", DstPort: 443})
	if !handled || err != nil || dialedV4.Load() != 0 || fbNode.dials.Load() != 1 {
		t.Fatalf("night restricted port should skip IPv4 and fallback: err=%v v4=%d fb=%d", err, dialedV4.Load(), fbNode.dials.Load())
	}
	_ = c.Close()

	// Night mode on non-restricted high port 8443: IPv4 direct IS allowed!
	c2, err, handled := s.dial(t.Context(), targetGroup, &C.Metadata{NetWork: C.TCP, Host: "highport.example", DstPort: 8443})
	if !handled || err != nil || dialedV4.Load() == 0 {
		t.Fatalf("night high port should allow IPv4 direct: err=%v v4=%d", err, dialedV4.Load())
	}
	_ = c2.Close()

	// Night mode on high port with IPv6 available prefers IPv6.
	c3, err, handled := s.dial(t.Context(), targetGroup, &C.Metadata{NetWork: C.TCP, Host: "v6ok.example", DstPort: 8443})
	if !handled || err != nil || dialedV6.Load() == 0 || s.ipv6Connections.Load() != 1 {
		t.Fatalf("expected IPv6 direct: err=%v v6=%d", err, dialedV6.Load())
	}
	_ = c3.Close()

	// Manual override: when user switches Domestic from DIRECT to BackupGroup, hook must step aside.
	sel, _ := adapterAs[*outboundgroup.Selector](targetGroup)
	if err := sel.Set("BackupGroup"); err != nil {
		t.Fatal(err)
	}
	if _, _, handled := s.dial(t.Context(), targetGroup, &C.Metadata{NetWork: C.TCP, Host: "manual.example", DstPort: 443}); handled {
		t.Fatal("manual non-DIRECT selection must bypass directFallback")
	}
	_ = sel.Set("DIRECT")

	// Monotonic updateRoute must ignore stale older epochs, and concurrent
	// detectRoute must not overwrite a newer updateRoute epoch.
	s.updateRoute(10, physicalPath{v4: physicalRoute{index: 9}})
	s.updateRoute(5, physicalPath{v4: physicalRoute{index: 1}})
	if _, _, curPath := s.refreshState(); curPath.v4.index != 9 {
		t.Fatalf("stale epoch regressed physical path: %+v", curPath)
	}
	s.mu.Lock()
	s.lastCheck = time.Time{}
	s.mu.Unlock()
	s.detectRoute = func() physicalPath {
		// Simulate updateRoute advancing epoch while detectRoute runs unlocked.
		s.updateRoute(12, physicalPath{v4: physicalRoute{index: 12}})
		return physicalPath{v4: physicalRoute{index: 9}}
	}
	if _, _, curPath := s.refreshState(); curPath.v4.index != 12 {
		t.Fatalf("stale detectRoute overwrote newer updateRoute path: %+v", curPath)
	}
	s.detectRoute = nil

	// No physical interface bound: never silently dials OS default, cleanly routes to fallbackProxy after DNS safety check.
	s.updateRoute(13, physicalPath{})
	beforeV4, beforeV6 := dialedV4.Load(), dialedV6.Load()
	c4, err, handled := s.dial(t.Context(), targetGroup, &C.Metadata{NetWork: C.TCP, Host: "nonic.example", DstPort: 8443})
	if !handled || err != nil || dialedV4.Load() != beforeV4 || dialedV6.Load() != beforeV6 || fbNode.dials.Load() != 2 {
		t.Fatalf("expected fallback without physical NIC: err=%v fb=%d", err, fbNode.dials.Load())
	}
	_ = c4.Close()

	// Control IPC apply/status/clear_cache/stop, serial check & reentrancy depth guard.
	configMu.Lock()
	oldCfg := currentConfig
	currentConfig = cfg
	configMu.Unlock()
	defer func() {
		stopDirectFallback()
		configMu.Lock()
		currentConfig = oldCfg
		configMu.Unlock()
	}()
	directFallback.Lock()
	directFallback.serial = 0
	directFallback.Unlock()
	res := directFallbackControl(req)
	if res["enabled"] != true || res["configuredMode"] != "night" || res["effectiveMode"] != "night" {
		t.Fatalf("apply failed: %v", res)
	}
	fbNode.reenterOn = targetGroup
	directFallback.Lock()
	directFallback.current.detectRoute = nil
	directFallback.current.resolveDNS = s.resolveDNS
	directFallback.current.updateRoute(9999999999999999, physicalPath{})
	directFallback.Unlock()
	c5, err := targetGroup.DialContext(t.Context(), &C.Metadata{NetWork: C.TCP, Host: "reentry.example", DstPort: 443})
	if err != nil {
		t.Fatalf("reentry guard failed: %v", err)
	}
	_ = c5.Close()
	if directFallbackControl(directFallbackRequest{Op: "clear_cache", ProfileID: 11, Serial: 99})["enabled"] != false {
		t.Fatal("stale serial clear_cache should be rejected")
	}
	if directFallbackControl(directFallbackRequest{Op: "clear_cache", ProfileID: 11, Serial: 100})["cacheSize"] != 0 {
		t.Fatal("clear_cache failed")
	}
	stopRes := directFallbackControl(directFallbackRequest{Op: "stop", Serial: 101})
	if stopRes["enabled"] != false || adapter.DirectFallbackLookup.Load() != nil {
		t.Fatalf("stop failed: %v", stopRes)
	}
}
