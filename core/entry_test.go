package core

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"slices"
	"sync"
	"testing"
	"time"

	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/component/resolver"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	P "github.com/metacubex/mihomo/constant/provider"
	D "github.com/metacubex/mihomo/dns"
	"github.com/miekg/dns"
)

func entryFixture(t *testing.T) (*config.Config, entryRequest, *entrySession, *entryPlan, *adapter.Proxy) {
	t.Helper()
	p, err := adapter.ParseProxy(map[string]any{"type": "http", "name": "test", "server": "entry.example", "port": 443, "sni": "test.example"})
	if err != nil {
		t.Fatal(err)
	}
	pd := &extensionTestProvider{version: 1, nodes: []C.Proxy{p}}
	cfg := &config.Config{LedgerProfile: 7, DNS: &config.DNS{}, Providers: map[string]P.ProxyProvider{"source": pd}}
	req := entryRequest{ProfileID: 7, Grants: []entryGrant{{"source", snapshotSource(pd).generation, "public", false, false, 5000}}}
	s := buildEntries(cfg, req, physicalPath{v4: physicalRoute{index: 1}}, 12)
	if s == nil {
		t.Fatal("missing session")
	}
	t.Cleanup(s.cancel)
	e := s.entries["entry.example"]
	if e == nil || e.samples[0].sni != "test.example" {
		t.Fatal("sample")
	}
	return cfg, req, s, e, p.(*adapter.Proxy)
}

func entryReply(q *dns.Msg) *dns.Msg {
	r := new(dns.Msg).SetReply(q)
	r.Answer = []dns.RR{&dns.A{Hdr: dns.RR_Header{Name: q.Question[0].Name, Rrtype: dns.TypeA, Class: dns.ClassINET}, A: net.ParseIP("1.1.1.1")}}
	return r
}
func TestEntryOffAndIsolation(t *testing.T) {
	cfg, req, s, e, p := entryFixture(t)
	if resolver.EntryLookup.Load() != nil || buildEntries(cfg, entryRequest{}, s.path, 1) != nil || smartEntry.current != nil {
		t.Fatal("started by default")
	}
	req.ProfileID++
	if buildEntries(cfg, req, s.path, 1) != nil {
		t.Fatal("profile")
	}
	req.ProfileID--
	req.Grants[0].Generation = "stale"
	if buildEntries(cfg, req, s.path, 1) != nil {
		t.Fatal("generation")
	}
	if _, _, ok := s.lookup(t.Context(), p, "business.example"); ok {
		t.Fatal("business")
	}
	if _, _, ok := s.lookup(t.Context(), &adapter.Proxy{}, e.key.host); ok {
		t.Fatal("another provider")
	}
	hook := resolver.EntryHook(s.lookup)
	resolver.EntryLookup.Store(&hook)
	defer resolver.EntryLookup.Store(nil)
	ctx := resolver.WithEntry(t.Context(), p)
	e.blocked = true
	go s.run()
	defer func() { s.cancel(); <-s.done }()
	if _, err := resolver.LookupIPv4WithResolver(resolver.WithInitiator(ctx, resolver.InitiatorProxy), e.key.host, nil); err != errUpstream {
		t.Fatal(err)
	}
	// An ordinary lookup of the very same name must use the caller's resolver.
	fake := &businessDNS{}
	if _, err := resolver.LookupIPv4WithResolver(ctx, e.key.host, fake); !errors.Is(err, errBusiness) {
		t.Fatal(err)
	}
}

type businessDNS struct{ resolver.Resolver }

var errBusiness = errors.New("business")

func (*businessDNS) Invalid() bool { return true }
func (*businessDNS) LookupIPv4(context.Context, string) ([]netip.Addr, error) {
	return nil, errBusiness
}

func TestEntryPrivateOnly(t *testing.T) {
	cfg, req, s, e, _ := entryFixture(t)
	const dedicated = "https://resolver.example/dns-query"
	cfg.DNS.ProxyServerPolicy = []D.Policy{{Domain: e.key.host, NameServers: []D.NameServer{{Net: "https", Addr: dedicated}}}}
	req.Grants[0].DoT = true
	req.Grants[0].ECS = true
	req.Grants = append(req.Grants, entryGrant{"source", req.Grants[0].Generation, "private", false, false, 2000})
	s = buildEntries(cfg, req, s.path, 1)
	defer s.cancel()
	e = s.entries[e.key.host]
	var seen []string
	s.exchange = func(_ context.Context, _ physicalPath, target dnsTarget, q *dns.Msg) (*dns.Msg, error) {
		seen = append(seen, q.Question[0].Name)
		if q.IsEdns0() != nil || target.dot {
			t.Fatal("extras on dedicated")
		}
		if isPublicBootstrapEndpoint(target.endpoint) {
			if q.Question[0].Name != "resolver.example." {
				t.Fatal("disclosure")
			}
			return entryReply(q), nil
		}
		if target.endpoint != dedicated {
			t.Fatal("wrong upstream")
		}
		return nil, errUpstream
	}
	if _, err := s.resolve(t.Context(), e); err != errUpstream || len(seen) != 2 {
		t.Fatal(err, seen)
	}
	cfg.DNS.ProxyServerPolicy = nil
	other := buildEntries(cfg, req, s.path, 1)
	defer other.cancel()
	if !other.entries[e.key.host].blocked {
		t.Fatal("missing dedicated must close")
	}
}
func TestEntryCNAMEAndPublicOptions(t *testing.T) {
	_, _, s, e, _ := entryFixture(t)
	calls := 0
	s.exchange = func(_ context.Context, _ physicalPath, target dnsTarget, q *dns.Msg) (*dns.Msg, error) {
		calls++
		if target.dot || q.IsEdns0() != nil {
			t.Fatal("default extras")
		}
		r := entryReply(q)
		r.Answer = append(r.Answer, &dns.CNAME{Hdr: dns.RR_Header{Name: q.Question[0].Name, Class: dns.ClassINET}, Target: "private.example."})
		return r, nil
	}
	s.entries["private.example"] = &entryPlan{upstream: "https://resolver.example"}
	if _, err := s.resolve(t.Context(), e); err != errConflict || calls != 1 {
		t.Fatal(err)
	}
	calls = 0
	var seenECS, seenPlain, seenDoT int
	e.ecs = true
	e.dot = true
	s.exchange = func(_ context.Context, _ physicalPath, target dnsTarget, q *dns.Msg) (*dns.Msg, error) {
		calls++
		if target.dot {
			seenDoT++
			return entryReply(q), nil
		}
		if q.IsEdns0() != nil {
			if seenPlain == 0 {
				t.Fatal("ecs before plain")
			}
			seenECS++
		} else {
			seenPlain++
		}
		return nil, errUpstream
	}
	if ips, err := s.resolve(t.Context(), e); len(ips) != 1 || seenPlain != 2 || seenECS != 3 || seenDoT != 1 || calls != 6 || err != nil {
		t.Fatal(err, seenPlain, seenECS, seenDoT, calls)
	}
	// Regional failover: if Google is unreachable, AliDNS succeeds (and vice versa).
	e.ecs = false
	e.dot = false
	s.exchange = func(_ context.Context, _ physicalPath, target dnsTarget, q *dns.Msg) (*dns.Msg, error) {
		if target.endpoint == publicGoogleDNS {
			return nil, errUpstream
		}
		return entryReply(q), nil
	}
	if ips, err := s.resolve(t.Context(), e); err != nil || len(ips) != 1 {
		t.Fatal("alidns failover", err, ips)
	}
	s.exchange = func(_ context.Context, _ physicalPath, target dnsTarget, q *dns.Msg) (*dns.Msg, error) {
		if target.endpoint == publicAliDNS {
			return nil, errUpstream
		}
		return entryReply(q), nil
	}
	if ips, err := s.resolve(t.Context(), e); err != nil || len(ips) != 1 {
		t.Fatal("google failover", err, ips)
	}
}
func TestEntryBoundaryOfUnselectedSource(t *testing.T) {
	cfg, req, s, e, _ := entryFixture(t)
	peer, err := adapter.ParseProxy(map[string]any{"type": "http", "name": "peer", "server": "entry.example", "port": 443})
	if err != nil {
		t.Fatal(err)
	}
	const url = "https://resolver.example/dns-query"
	peer.(*adapter.Proxy).EntryDNS = map[string]any{"nameserver": []any{url}}
	cfg.Providers["second"] = &extensionTestProvider{version: 1, nodes: []C.Proxy{peer}}
	next := buildEntries(cfg, req, s.path, 42)
	defer next.cancel()
	if next.entries[e.key.host].upstream != url || len(next.proxies) != 1 {
		t.Fatal("unselected source constraint lost")
	}
	cfg.DNS.ProxyServerNameserver = []D.NameServer{{Net: "https", Addr: "https://other.example/dns-query"}}
	conflict := buildEntries(cfg, req, s.path, 42)
	defer conflict.cancel()
	if !conflict.entries[e.key.host].blocked {
		t.Fatal("incompatible resolvers")
	}
}

func TestEntryNetworkEpoch(t *testing.T) {
	var c entryController
	now := time.Unix(1, 0)
	a := physicalPath{v4: physicalRoute{index: 1}}
	b := physicalPath{v6: physicalRoute{index: 2}}
	if c.observe(a, false, now) {
		t.Fatal("initial notification")
	}
	before := c.epoch
	if !c.observe(b, false, now) || c.epoch != before+1 {
		t.Fatal("route")
	}
	if c.observe(b, true, now.Add(300*time.Millisecond)) {
		t.Fatal("duplicate")
	}
	if !c.observe(b, true, now.Add(time.Second)) || c.epoch != before+2 {
		t.Fatal("connectivity")
	}
}

func TestEntryPublicFilter(t *testing.T) {
	for _, raw := range []string{"127.0.0.1", "0.0.0.0", "10.2.3.4", "172.16.3.2", "192.168.0.1", "100.64.0.1", "169.254.1.1", "198.19.0.1", "224.0.0.1", "::", "::1", "::ffff:8.8.8.8", "fc00::1", "fe80::1", "ff02::1", "2001:2::1", "2001:db8::1"} {
		if publicEntryIP(netip.MustParseAddr(raw)) {
			t.Fatal(raw)
		}
	}
	v6 := netip.MustParseAddr("2606:4700:4700::1111")
	if !publicEntryIP(v6) || (physicalPath{v4: physicalRoute{index: 1}}).supports(v6) {
		t.Fatal("v6")
	}
	_, _, s, e, _ := entryFixture(t)
	s.path = physicalPath{}
	if _, err := s.resolve(t.Context(), e); err != errPhysical {
		t.Fatal(err)
	}
}
func TestEntryFairRounds(t *testing.T) {
	_, _, s, _, _ := entryFixture(t)
	ips := []netip.Addr{}
	for i := byte(1); i <= 6; i++ {
		ips = append(ips, netip.AddrFrom4([4]byte{1, 1, 1, i}))
	}
	var mu sync.Mutex
	var order []string
	s.now = func() time.Time { return time.Unix(0, 0) }
	s.probe = func(_ context.Context, _ physicalPath, ip netip.Addr, sample entrySample) error {
		mu.Lock()
		defer mu.Unlock()
		order = append(order, sample.port)
		if ip.As4()[3] < 4 && sample.port != "a" {
			return errProbe
		}
		return nil
	}
	out, err := s.rank(t.Context(), ips, []entrySample{{"a", ""}, {"b", ""}, {"c", ""}, {"d", ""}, {"e", ""}})
	if err != nil || !slices.Equal(out, ips[3:]) || len(order) != 18 {
		t.Fatal(err, out, order)
	}
	for i, port := range order {
		if port != []string{"a", "c", "e"}[i/6] {
			t.Fatal(order)
		}
	}
}
func TestEntryTTLAndCancel(t *testing.T) {
	cfg, req, s, e, _ := entryFixture(t)
	now := time.Unix(100, 0)
	s.now = func() time.Time { return now }
	s.exchange = func(_ context.Context, _ physicalPath, _ dnsTarget, q *dns.Msg) (*dns.Msg, error) {
		return entryReply(q), nil
	}
	s.probe = func(context.Context, physicalPath, netip.Addr, entrySample) error { return nil }
	r := s.fresh(e, entryRecord{})
	if r.expires.Sub(now) != 180*time.Second || len(r.ips) != 1 {
		t.Fatal(r)
	}
	s.exchange = func(context.Context, physicalPath, dnsTarget, *dns.Msg) (*dns.Msg, error) { return nil, errUpstream }
	now = r.expires
	stale := s.fresh(e, r)
	if len(stale.ips) != 1 || stale.expires.Sub(now) != 30*time.Second {
		t.Fatal(stale)
	}
	now = r.stale
	if len(s.fresh(e, stale).ips) != 0 {
		t.Fatal("stale resurrection")
	}
	next := buildEntries(cfg, req, s.path, 13)
	defer next.cancel()
	if next.entries[e.key.host].key == e.key || len(next.cache) != 0 {
		t.Fatal("epoch")
	}
	started := make(chan struct{})
	s.exchange = func(ctx context.Context, _ physicalPath, _ dnsTarget, _ *dns.Msg) (*dns.Msg, error) {
		close(started)
		<-ctx.Done()
		return nil, ctx.Err()
	}
	go s.run()
	<-started
	c := entryController{current: s}
	c.stopLocked()
	select {
	case <-s.done:
	default:
		t.Fatal("worker survived stop")
	}
	if len(s.cache) != 0 {
		t.Fatal("late write")
	}
}

func TestEntryCommaPolicyWildcardCNAMEAndPort443(t *testing.T) {
	cfg, req, s, e, _ := entryFixture(t)
	// 1. Comma-separated multi-domain policy on unselected source must protect entry.example.
	peer, err := adapter.ParseProxy(map[string]any{"type": "http", "name": "peer", "server": "other.example", "port": 443})
	if err != nil {
		t.Fatal(err)
	}
	const privURL = "https://resolver.example/dns-query"
	peer.(*adapter.Proxy).EntryDNS = map[string]any{
		"proxy-server-nameserver-policy": map[string]any{
			"alpha.example,entry.example": []any{privURL},
			"+.secret.example":            []any{privURL},
		},
	}
	cfg.Providers["unselected"] = &extensionTestProvider{version: 1, nodes: []C.Proxy{peer}}
	// 2. Main config declares the same DoH with explicit :443 -> must normalize equally without false conflict.
	cfg.DNS.ProxyServerPolicy = []D.Policy{{
		Domain:      "entry.example",
		NameServers: []D.NameServer{{Net: "https", Addr: "https://resolver.example:443/dns-query"}},
	}}
	s1 := buildEntries(cfg, req, s.path, 50)
	defer s1.cancel()
	if s1.entries[e.key.host].blocked || s1.entries[e.key.host].upstream != privURL {
		t.Fatalf("expected normalized matching upstream %q, got upstream=%q blocked=%v", privURL, s1.entries[e.key.host].upstream, s1.entries[e.key.host].blocked)
	}

	// 3. Public entry whose CNAME hits an unselected source's wildcard policy must fail closed.
	cfg.DNS.ProxyServerPolicy = nil
	peer.(*adapter.Proxy).EntryDNS = map[string]any{
		"proxy-server-nameserver-policy": map[string]any{
			"+.secret.example": []any{privURL},
		},
	}
	s2 := buildEntries(cfg, req, s.path, 51)
	defer s2.cancel()
	e2 := s2.entries[e.key.host]
	if e2.upstream != "" || e2.blocked {
		t.Fatalf("expected public entry, got upstream=%q blocked=%v", e2.upstream, e2.blocked)
	}
	s2.exchange = func(_ context.Context, _ physicalPath, _ dnsTarget, q *dns.Msg) (*dns.Msg, error) {
		r := entryReply(q)
		r.Answer = []dns.RR{
			&dns.CNAME{Hdr: dns.RR_Header{Name: q.Question[0].Name, Rrtype: dns.TypeCNAME, Class: dns.ClassINET}, Target: "node.secret.example."},
			&dns.A{Hdr: dns.RR_Header{Name: "node.secret.example.", Rrtype: dns.TypeA, Class: dns.ClassINET}, A: net.ParseIP("1.1.1.1")},
		}
		return r, nil
	}
	if _, err := s2.resolve(t.Context(), e2); err != errConflict {
		t.Fatalf("expected errConflict on unselected wildcard CNAME, got %v", err)
	}

	// 4. Default top-level dns.nameserver on one source must NOT block DoH
	// bootstrap of that resolver or break an unrelated public source.
	privNode, err := adapter.ParseProxy(map[string]any{"type": "http", "name": "priv", "server": "priv-entry.example", "port": 443})
	if err != nil {
		t.Fatal(err)
	}
	privNode.(*adapter.Proxy).EntryDNS = map[string]any{
		"nameserver": []any{privURL},
	}
	pubNode, err := adapter.ParseProxy(map[string]any{"type": "http", "name": "pub", "server": "pub-entry.example", "port": 443})
	if err != nil {
		t.Fatal(err)
	}
	pdPriv := &extensionTestProvider{version: 1, nodes: []C.Proxy{privNode}}
	pdPub := &extensionTestProvider{version: 1, nodes: []C.Proxy{pubNode}}
	cfg4 := &config.Config{LedgerProfile: 7, DNS: &config.DNS{}, Providers: map[string]P.ProxyProvider{"privSrc": pdPriv, "pubSrc": pdPub}}
	req4 := entryRequest{ProfileID: 7, Grants: []entryGrant{
		{"privSrc", snapshotSource(pdPriv).generation, "dedicated", false, false, 5000},
		{"pubSrc", snapshotSource(pdPub).generation, "public", false, false, 5000},
	}}
	s4 := buildEntries(cfg4, req4, s.path, 52)
	defer s4.cancel()
	s4.exchange = func(_ context.Context, _ physicalPath, target dnsTarget, q *dns.Msg) (*dns.Msg, error) {
		return entryReply(q), nil
	}
	if ips, err := s4.resolve(t.Context(), s4.entries["priv-entry.example"]); err != nil || len(ips) != 1 {
		t.Fatalf("dedicated source with default nameserver failed bootstrap: err=%v ips=%v", err, ips)
	}
	if ips, err := s4.resolve(t.Context(), s4.entries["pub-entry.example"]); err != nil || len(ips) != 1 {
		t.Fatalf("unrelated public source falsely blocked by peer default nameserver: err=%v ips=%v", err, ips)
	}
}

func TestEntryPublicShortCircuitsBlockedFallbackAndDeadTarget(t *testing.T) {
	_, _, s, e, _ := entryFixture(t)
	s.path = physicalPath{v4: physicalRoute{index: 1}, v6: physicalRoute{index: 2}}
	var googleCalls, aliV4Calls, aliV6Calls int
	s.exchange = func(_ context.Context, _ physicalPath, target dnsTarget, q *dns.Msg) (*dns.Msg, error) {
		switch target.endpoint {
		case publicGoogleDNS:
			googleCalls++
			return nil, context.DeadlineExceeded
		case publicAliDNS:
			if target.address.Is4() {
				aliV4Calls++
				// Simulate IPv4 transport failure (e.g. night-time IPv4/443 block):
				// must skip AAAA on the same unreachable IPv4 address and move straight to AliDNS IPv6.
				return nil, context.DeadlineExceeded
			}
			aliV6Calls++
			r := new(dns.Msg).SetReply(q)
			if q.Question[0].Qtype == dns.TypeA {
				r.Answer = []dns.RR{&dns.A{Hdr: dns.RR_Header{Name: q.Question[0].Name, Rrtype: dns.TypeA, Class: dns.ClassINET}, A: net.ParseIP("1.1.1.1")}}
			} else {
				r.Answer = []dns.RR{&dns.AAAA{Hdr: dns.RR_Header{Name: q.Question[0].Name, Rrtype: dns.TypeAAAA, Class: dns.ClassINET}, AAAA: net.ParseIP("2606:4700:4700::1111")}}
			}
			return r, nil
		default:
			return nil, errUpstream
		}
	}
	ips, err := s.resolve(t.Context(), e)
	if err != nil || len(ips) != 2 {
		t.Fatalf("expected dual-stack IPs from AliDNS v6, got ips=%v err=%v", ips, err)
	}
	if aliV4Calls != 1 {
		t.Fatalf("expected unreachable AliDNS v4 to abort after 1 transport error (not burn AAAA), got %d", aliV4Calls)
	}
	if aliV6Calls != 2 {
		t.Fatalf("expected healthy AliDNS v6 to query both A and AAAA, got %d", aliV6Calls)
	}
	if googleCalls != 0 {
		t.Fatalf("expected healthy AliDNS to short-circuit before blocked Google DNS, got %d calls", googleCalls)
	}
}
