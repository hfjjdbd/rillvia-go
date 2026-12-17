package core

import (
	"bytes"
	"context"
	"crypto/tls"
	"errors"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"slices"
	"strings"
	"time"

	"github.com/miekg/dns"
)

var (
	errPhysical = errors.New("physical_unavailable")
	errUpstream = errors.New("upstream_failed")
	errConflict = errors.New("policy_conflict")
	errProbe    = errors.New("probe_failed")
)

type physicalRoute struct {
	index  uint32
	metric uint64
}
type physicalPath struct {
	v4, v6    physicalRoute
	signature [32]byte
}

func (p physicalPath) supports(ip netip.Addr) bool {
	return ip.Is4() && p.v4.index != 0 || ip.Is6() && p.v6.index != 0
}
func entryName(s string) string { return strings.ToLower(strings.TrimSuffix(s, ".")) }

var entryExcluded = []netip.Prefix{
	netip.MustParsePrefix("0.0.0.0/8"), netip.MustParsePrefix("100.64.0.0/10"),
	netip.MustParsePrefix("192.0.0.0/24"), netip.MustParsePrefix("192.0.2.0/24"),
	netip.MustParsePrefix("192.88.99.0/24"), netip.MustParsePrefix("198.18.0.0/15"),
	netip.MustParsePrefix("198.51.100.0/24"), netip.MustParsePrefix("203.0.113.0/24"),
	netip.MustParsePrefix("240.0.0.0/4"), netip.MustParsePrefix("2001::/23"),
	netip.MustParsePrefix("2001:db8::/32"), netip.MustParsePrefix("2002::/16"), netip.MustParsePrefix("3fff::/20"),
}

func publicEntryIP(ip netip.Addr) bool {
	if !ip.IsGlobalUnicast() || ip.IsPrivate() || ip.Is4In6() || ip.Zone() != "" || ip.Is6() && ip.As16()[0]&0xe0 != 0x20 {
		return false
	}
	for _, prefix := range entryExcluded {
		if prefix.Contains(ip) {
			return false
		}
	}
	return true
}

type dnsTarget struct {
	endpoint string
	address  netip.Addr
	ecs      string
	dot      bool
}
type entryExchange func(context.Context, physicalPath, dnsTarget, *dns.Msg) (*dns.Msg, error)

func entryQuery(name string, qtype uint16, ecs string) *dns.Msg {
	msg := new(dns.Msg).SetQuestion(dns.Fqdn(name), qtype)
	if ecs != "" {
		prefix := netip.MustParsePrefix(ecs)
		msg.SetEdns0(1232, false)
		msg.IsEdns0().Option = []dns.EDNS0{&dns.EDNS0_SUBNET{Code: dns.EDNS0SUBNET, Family: 1, SourceNetmask: uint8(prefix.Bits()), Address: prefix.Masked().Addr().AsSlice()}}
	}
	return msg
}

// No ambient HTTP proxy, redirects, connection pool or OS resolver. Both
// transports verify the resolver's identity, including IP SANs for literals.
func exchangeEntry(ctx context.Context, path physicalPath, t dnsTarget, msg *dns.Msg) (*dns.Msg, error) {
	u, err := url.Parse(t.endpoint)
	if err != nil || u.Scheme != "https" || u.Hostname() == "" || u.User != nil || u.Fragment != "" {
		return nil, errConflict
	}
	port := u.Port()
	if port == "" {
		port = "443"
	}
	config := &tls.Config{ServerName: u.Hostname(), MinVersion: tls.VersionTLS12}
	if t.dot {
		conn, err := path.dial(ctx, t.address, "853")
		if err != nil {
			return nil, err
		}
		defer conn.Close()
		stop := context.AfterFunc(ctx, func() { conn.Close() })
		defer stop()
		secure := tls.Client(conn, config)
		if err = secure.HandshakeContext(ctx); err != nil {
			return nil, err
		}
		dc := dns.Conn{Conn: secure}
		if err = dc.WriteMsg(msg); err != nil {
			return nil, err
		}
		return dc.ReadMsg()
	}
	wire, err := msg.Pack()
	if err != nil {
		return nil, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, u.String(), bytes.NewReader(wire))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/dns-message")
	req.Header.Set("Accept", "application/dns-message")
	tr := &http.Transport{TLSClientConfig: config, DisableKeepAlives: true, DisableCompression: true,
		DialContext: func(ctxDial context.Context, _, _ string) (net.Conn, error) {
			// net/http detaches dial cancellation from the request context.
			return path.dial(ctx, t.address, port)
		}}
	defer tr.CloseIdleConnections()
	resp, err := tr.RoundTrip(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 || !strings.EqualFold(strings.TrimSpace(strings.Split(resp.Header.Get("Content-Type"), ";")[0]), "application/dns-message") {
		return nil, errUpstream
	}
	data, err := io.ReadAll(io.LimitReader(resp.Body, 65536))
	if err != nil || len(data) > 65535 {
		return nil, errUpstream
	}
	out := new(dns.Msg)
	if out.Unpack(data) != nil {
		return nil, errUpstream
	}
	return out, nil
}

func entryAnswer(q, r *dns.Msg, guard func(string) bool) ([]netip.Addr, error) {
	if r == nil || !r.Response || r.Truncated || r.Id != q.Id || r.Rcode != dns.RcodeSuccess || r.Opcode != dns.OpcodeQuery || len(r.Question) != 1 || r.Question[0] != q.Question[0] {
		return nil, errUpstream
	}
	name := entryName(q.Question[0].Name)
	for range 12 {
		var next string
		var ips []netip.Addr
		for _, rr := range r.Answer {
			if rr.Header().Class != dns.ClassINET || entryName(rr.Header().Name) != name {
				continue
			}
			switch v := rr.(type) {
			case *dns.CNAME:
				target := entryName(v.Target)
				if target == "" || next != "" && target != next || !guard(target) {
					return nil, errConflict
				}
				next = target
			case *dns.A:
				if q.Question[0].Qtype == dns.TypeA {
					if ip, ok := netip.AddrFromSlice(v.A.To4()); ok && publicEntryIP(ip) {
						ips = append(ips, ip)
					}
				}
			case *dns.AAAA:
				if q.Question[0].Qtype == dns.TypeAAAA {
					if ip, ok := netip.AddrFromSlice(v.AAAA); ok && ip.Is6() && publicEntryIP(ip) {
						ips = append(ips, ip)
					}
				}
			}
		}
		if next == "" {
			return ips, nil
		}
		if len(ips) > 0 {
			return nil, errConflict
		}
		name = next // Never issue a second upstream query for an alias.
	}
	return nil, errConflict
}

const (
	publicAliDNS    = "https://dns.alidns.com/dns-query"
	publicGoogleDNS = "https://dns.google/dns-query"
)

func isPublicBootstrapEndpoint(endpoint string) bool {
	return endpoint == publicAliDNS || endpoint == publicGoogleDNS
}

func bootstrapTargets(path physicalPath) []dnsTarget {
	var targets []dnsTarget
	for _, spec := range []struct {
		endpoint string
		ip       string
	}{
		{publicAliDNS, "223.5.5.5"},
		{publicAliDNS, "2400:3200::1"},
		{publicGoogleDNS, "8.8.8.8"},
		{publicGoogleDNS, "2001:4860:4860::8888"},
	} {
		ip := netip.MustParseAddr(spec.ip)
		if path.supports(ip) {
			targets = append(targets, dnsTarget{endpoint: spec.endpoint, address: ip})
		}
	}
	return targets
}

func (s *entrySession) query(ctx context.Context, name string, targets []dnsTarget, guard func(string) bool, stopOnFirst bool) ([]netip.Addr, *dnsTarget, error) {
	var result []netip.Addr
	var winner *dnsTarget
	for i, target := range targets {
		gotForTarget := false
		for _, qt := range []uint16{dns.TypeA, dns.TypeAAAA} {
			if qt == dns.TypeA && s.path.v4.index == 0 || qt == dns.TypeAAAA && s.path.v6.index == 0 {
				continue
			}
			if ctx.Err() != nil {
				return result, winner, ctx.Err()
			}
			sub, cancel := context.WithTimeout(ctx, 1200*time.Millisecond)
			q := entryQuery(name, qt, target.ecs)
			r, err := s.exchange(sub, s.path, target, q)
			cancel()
			if errors.Is(err, errPhysical) {
				return nil, nil, errPhysical
			}
			if err != nil {
				// Transport/TLS/HTTP failure or timeout on this resolver IP:
				// avoid burning another full timeout retrying AAAA on the same unreachable target.
				break
			}
			ips, err := entryAnswer(q, r, guard)
			if err == errConflict {
				return nil, nil, err
			}
			for _, ip := range ips {
				if s.path.supports(ip) && !s.fake(ip) && !slices.Contains(result, ip) && len(result) < 12 {
					result = append(result, ip)
					gotForTarget = true
				}
			}
		}
		if gotForTarget && winner == nil {
			t := targets[i]
			winner = &t
		}
		if stopOnFirst && gotForTarget {
			break
		}
	}
	if len(result) == 0 {
		return nil, nil, errUpstream
	}
	return result, winner, nil
}

func (s *entrySession) resolve(ctx context.Context, e *entryPlan) ([]netip.Addr, error) {
	if e.blocked || !s.compatible(e, e.key.host) {
		return nil, errConflict
	}
	public := bootstrapTargets(s.path)
	if len(public) == 0 {
		return nil, errPhysical
	}
	guard := func(alias string) bool { return s.compatible(e, alias) }
	if e.upstream != "" {
		u, err := url.Parse(e.upstream)
		if err != nil || u.Scheme != "https" || u.Hostname() == "" || u.User != nil {
			return nil, errConflict
		}
		name := entryName(u.Hostname())
		addr, err := netip.ParseAddr(name)
		ips := []netip.Addr{addr}
		if err != nil {
			if s.entries[name] != nil || s.restricted(name) {
				return nil, errConflict
			}
			ips, _, err = s.query(ctx, name, public, func(alias string) bool { return s.entries[alias] == nil && !s.restricted(alias) }, true)
			if err != nil {
				return nil, err
			}
		}
		var targets []dnsTarget
		for _, ip := range ips {
			if publicEntryIP(ip) && s.path.supports(ip) && !s.fake(ip) {
				targets = append(targets, dnsTarget{endpoint: e.upstream, address: ip})
			}
		}
		// This branch is terminal even when bootstrap or the private resolver fails.
		resolved, _, err := s.query(ctx, e.key.host, targets, guard, true)
		return resolved, err
	}
	// Stop after the first healthy public resolver so blackholed out-of-region
	// resolvers (e.g. Google DoH on mainland campus networks) do not exhaust e.budget
	// before TLS handshake ranking runs.
	ips, winner, err := s.query(ctx, e.key.host, public, guard, true)
	if errors.Is(err, errConflict) || errors.Is(err, errPhysical) || ctx.Err() != nil {
		return nil, err
	}
	if e.ecs {
		ecsBase := public[0]
		if winner != nil {
			ecsBase = *winner
		}
		var ecsTargets []dnsTarget
		for _, prefix := range []string{"119.29.29.0/24", "1.0.16.0/20", "8.8.8.0/24"} {
			t := ecsBase
			t.ecs = prefix
			ecsTargets = append(ecsTargets, t)
		}
		ecsIPs, _, ecsErr := s.query(ctx, e.key.host, ecsTargets, guard, false)
		if errors.Is(ecsErr, errConflict) || errors.Is(ecsErr, errPhysical) {
			return nil, ecsErr
		}
		for _, ip := range ecsIPs {
			if !slices.Contains(ips, ip) && len(ips) < 12 {
				ips = append(ips, ip)
			}
		}
		if len(ips) > 0 {
			err = nil
		} else if ecsErr != nil {
			err = ecsErr
		}
	}
	if len(ips) == 0 && err == errUpstream && e.dot {
		for i := range public {
			public[i].dot = true
		}
		dotIPs, _, dotErr := s.query(ctx, e.key.host, public, guard, true)
		return dotIPs, dotErr
	}
	return ips, err
}
