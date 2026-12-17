package core

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/adapter/outbound"
	"github.com/metacubex/mihomo/adapter/outboundgroup"
	"github.com/metacubex/mihomo/adapter/provider"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	"github.com/miekg/dns"
)

var (
	errUnsafeTarget = errors.New("unsafe_direct_target")
	directHTTPLine  = regexp.MustCompile(`^HTTP/1\.[01] [0-9]{3}(?:[ \r\n])`)
)

type directSchedule struct {
	Weekdays []int `json:"weekdays"`
	StartSec int   `json:"startSec"`
	EndSec   int   `json:"endSec"`
}

type directFallbackRequest struct {
	Op                 string         `json:"op"`
	ProfileID          int64          `json:"profileId"`
	Serial             int64          `json:"serial"`
	TargetGroup        string         `json:"targetGroup"`
	FallbackGroup      string         `json:"fallbackGroup"`
	DnsProxyGroup      string         `json:"dnsProxyGroup,omitempty"`
	Mode               string         `json:"mode"`
	Schedule           directSchedule `json:"schedule"`
	RestrictedPorts    []int          `json:"restrictedPorts,omitempty"`
	SelectionTimeoutMs int            `json:"selectionTimeoutMs,omitempty"`
	StaggerMs          int            `json:"staggerMs,omitempty"`
	PositiveTtlSec     int            `json:"positiveTtlSec,omitempty"`
	NegativeTtlSec     int            `json:"negativeTtlSec,omitempty"`
	FallbackTimeoutMs  int            `json:"fallbackTimeoutMs,omitempty"`
}

type directCandidate struct {
	ip          netip.Addr
	until       time.Time
	gen         uint64
	unsafe      bool
	sawPublic   bool
	dnsVerified bool
}

type directSafetyEntry struct {
	safe   bool
	unsafe bool
	until  time.Time
	gen    uint64
}

type directFlight struct {
	done  chan struct{}
	value directCandidate
}

type directDepthKey struct{}

func withDirectFallbackDepth(ctx context.Context) context.Context {
	return context.WithValue(ctx, directDepthKey{}, directFallbackDepth(ctx)+1)
}

func directFallbackDepth(ctx context.Context) int {
	if ctx == nil {
		return 0
	}
	if v, ok := ctx.Value(directDepthKey{}).(int); ok {
		return v
	}
	return 0
}

func isReservedGroupName(name string) bool {
	switch strings.ToUpper(strings.TrimSpace(name)) {
	case "", "DIRECT", "REJECT", "REJECT-DROP", "GLOBAL", "COMPATIBLE", "PASS", "PASS-RULE", "DNS", "REMATCH":
		return true
	default:
		return false
	}
}

func effectiveDirectMode(mode string, sched directSchedule, now time.Time) string {
	switch mode {
	case "day", "night":
		return mode
	}
	if len(sched.Weekdays) == 0 || sched.StartSec == sched.EndSec {
		return "day"
	}
	local := now.Local()
	sec := local.Hour()*3600 + local.Minute()*60 + local.Second()
	wd := int(local.Weekday())
	if sched.StartSec < sched.EndSec {
		if slices.Contains(sched.Weekdays, wd) && sec >= sched.StartSec && sec < sched.EndSec {
			return "night"
		}
		return "day"
	}
	// Cross-midnight window (e.g. 23:00 -> 06:30): check today >= start or yesterday < end.
	prev := (wd + 6) % 7
	if (slices.Contains(sched.Weekdays, wd) && sec >= sched.StartSec) ||
		(slices.Contains(sched.Weekdays, prev) && sec < sched.EndSec) {
		return "night"
	}
	return "day"
}

func normalizeSchedule(in directSchedule) directSchedule {
	var days []int
	for _, d := range in.Weekdays {
		if d >= 0 && d <= 6 && !slices.Contains(days, d) {
			days = append(days, d)
		}
	}
	slices.Sort(days)
	start := max(0, min(in.StartSec, 86399))
	end := max(0, min(in.EndSec, 86399))
	return directSchedule{Weekdays: days, StartSec: start, EndSec: end}
}

func normalizeRestrictedPorts(ports []int) map[uint16]struct{} {
	out := map[uint16]struct{}{}
	for _, p := range ports {
		if p >= 1 && p <= 65535 && len(out) < 16 {
			out[uint16(p)] = struct{}{}
		}
	}
	if len(out) == 0 {
		out[80] = struct{}{}
		out[443] = struct{}{}
		out[8080] = struct{}{}
	}
	return out
}

// groupReaches checks both group membership and dialer-proxy references to
// guarantee static loop immunity between fallback/dnsProxy and targetGroup.
func groupReaches(start C.Proxy, forbidden *adapter.Proxy, all map[string]C.Proxy) bool {
	visited := map[C.Proxy]bool{}
	onStack := map[C.Proxy]bool{}
	var walk func(C.Proxy) bool
	walk = func(node C.Proxy) bool {
		if node == nil {
			return false
		}
		if node == forbidden {
			return true
		}
		if onStack[node] {
			return true
		}
		if visited[node] {
			return false
		}
		visited[node] = true
		onStack[node] = true
		defer delete(onStack, node)
		if info := node.ProxyInfo(); info.DialerProxy != "" {
			if next, ok := all[info.DialerProxy]; ok && walk(next) {
				return true
			}
		}
		if g, ok := adapterAs[outboundgroup.ProxyGroup](node); ok {
			for _, member := range g.Proxies() {
				if walk(member) {
					return true
				}
			}
		}
		return false
	}
	return walk(start)
}

func isAllDigits(s string) bool {
	if s == "" {
		return false
	}
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
	}
	return true
}

func isUnsafeDirectHostname(raw string) bool {
	if raw == "" || strings.TrimSpace(raw) != raw {
		return true
	}
	// Strip at most one canonical root dot; any remaining trailing dot, leading
	// dot or consecutive dots (e.g. "localhost..") is strictly rejected.
	host := strings.ToLower(strings.TrimSuffix(raw, "."))
	if host == "" || len(host) > 253 || strings.HasPrefix(host, ".") || strings.HasSuffix(host, ".") || strings.Contains(host, "..") {
		return true
	}
	labels := strings.Split(host, ".")
	if len(labels) < 2 {
		return true
	}
	for _, label := range labels {
		if len(label) == 0 || len(label) > 63 || label[0] == '-' || label[len(label)-1] == '-' {
			return true
		}
		for i := 0; i < len(label); i++ {
			c := label[i]
			if !((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-') {
				return true
			}
		}
	}
	// Reject shorthand/octal/hex IPv4 lookalikes ("127.1", "0177.0.0.1", "0x7f.1").
	tld := labels[len(labels)-1]
	if isAllDigits(tld) || strings.HasPrefix(tld, "0x") {
		return true
	}
	if host == "localhost" ||
		strings.HasSuffix(host, ".localhost") ||
		strings.HasSuffix(host, ".local") ||
		strings.HasSuffix(host, ".internal") ||
		strings.HasSuffix(host, ".home.arpa") ||
		strings.HasSuffix(host, ".lan") {
		return true
	}
	return false
}

type directDNSAnswer struct {
	ips    []netip.Addr
	minTTL time.Duration
	unsafe bool
}

// directAnswer validates every CNAME and A/AAAA record strictly. Any private,
// loopback, link-local, ULA, CGNAT, Fake-IP, local CNAME or ambiguous CNAME/A
// mix marks the entire target unsafe so fallbackProxy is never used to bypass SSRF.
func directAnswer(q, r *dns.Msg, isFake func(netip.Addr) bool) (directDNSAnswer, error) {
	if r == nil || !r.Response || r.Truncated || r.Id != q.Id || r.Rcode != dns.RcodeSuccess ||
		r.Opcode != dns.OpcodeQuery || len(r.Question) != 1 || r.Question[0] != q.Question[0] {
		return directDNSAnswer{}, errUpstream
	}
	name := entryName(q.Question[0].Name)
	minTTL := time.Duration(0)
	recordTTL := func(sec uint32) {
		d := time.Duration(sec) * time.Second
		if d > 0 && (minTTL == 0 || d < minTTL) {
			minTTL = d
		}
	}
	for range 12 {
		var next string
		var ips []netip.Addr
		for _, rr := range r.Answer {
			if rr.Header().Class != dns.ClassINET || entryName(rr.Header().Name) != name {
				continue
			}
			switch v := rr.(type) {
			case *dns.CNAME:
				if isUnsafeDirectHostname(v.Target) {
					return directDNSAnswer{unsafe: true}, errUnsafeTarget
				}
				target := entryName(v.Target)
				if next != "" && target != next {
					return directDNSAnswer{unsafe: true}, errUnsafeTarget
				}
				next = target
			case *dns.A:
				if q.Question[0].Qtype == dns.TypeA {
					ip, ok := netip.AddrFromSlice(v.A.To4())
					if !ok || !publicEntryIP(ip) || (isFake != nil && isFake(ip)) {
						return directDNSAnswer{unsafe: true}, errUnsafeTarget
					}
					recordTTL(v.Hdr.Ttl)
					if !slices.Contains(ips, ip) {
						ips = append(ips, ip)
					}
				}
			case *dns.AAAA:
				if q.Question[0].Qtype == dns.TypeAAAA {
					ip, ok := netip.AddrFromSlice(v.AAAA)
					if !ok || !ip.Is6() || !publicEntryIP(ip) || (isFake != nil && isFake(ip)) {
						return directDNSAnswer{unsafe: true}, errUnsafeTarget
					}
					recordTTL(v.Hdr.Ttl)
					if !slices.Contains(ips, ip) {
						ips = append(ips, ip)
					}
				}
			}
		}
		if next == "" {
			return directDNSAnswer{ips: ips, minTTL: minTTL}, nil
		}
		if len(ips) > 0 {
			return directDNSAnswer{unsafe: true}, errUnsafeTarget
		}
		name = next
	}
	return directDNSAnswer{unsafe: true}, errUnsafeTarget
}

type directDialPhysicalFunc func(ctx context.Context, path physicalPath, ip netip.Addr, port string) (net.Conn, error)
type directResolveFunc func(ctx context.Context, path physicalPath, host string, qtype uint16) (directDNSAnswer, error)

type directFallbackSession struct {
	ctx             context.Context
	cancel          context.CancelFunc
	profileID       int64
	cfgDNS          *config.DNS
	targetProxy     *adapter.Proxy
	fallbackProxy   *adapter.Proxy
	dnsProxy        *adapter.Proxy
	directAdapter   *outbound.Direct
	configuredMode  string
	schedule        directSchedule
	restrictedPorts map[uint16]struct{}
	selectionBudget time.Duration
	stagger         time.Duration
	positiveTTL     time.Duration
	negativeTTL     time.Duration
	fallbackTimeout time.Duration
	policyHash      [32]byte

	now          func() time.Time
	detectRoute  func() physicalPath
	roots        *x509.CertPool
	dialPhysical directDialPhysicalFunc
	resolveDNS   directResolveFunc
	probeSem     chan struct{}

	mu          sync.Mutex
	mode        string
	epoch       int64
	path        physicalPath
	gen         uint64
	lastCheck   time.Time
	probing     bool
	cache       map[string]directCandidate
	safetyCache map[string]directSafetyEntry
	pending     map[string]*directFlight
	updatedUTC  time.Time

	ipv6Connections     atomic.Int64
	ipv4Connections     atomic.Int64
	fallbackConnections atomic.Int64
	rejectedUnsafe      atomic.Int64
	cacheHits           atomic.Int64
	probeFailures       atomic.Int64
}

func buildDirectFallback(cfg *config.Config, req directFallbackRequest, epoch int64, path physicalPath) *directFallbackSession {
	if cfg == nil || req.ProfileID == 0 || cfg.LedgerProfile != req.ProfileID {
		return nil
	}
	if isReservedGroupName(req.TargetGroup) || isReservedGroupName(req.FallbackGroup) || req.TargetGroup == req.FallbackGroup {
		return nil
	}
	targetRaw, ok := cfg.Proxies[req.TargetGroup]
	if !ok {
		return nil
	}
	targetProxy, ok := targetRaw.(*adapter.Proxy)
	if !ok || targetProxy.Type() != C.Selector {
		return nil
	}
	if sel, ok := adapterAs[*outboundgroup.Selector](targetProxy); !ok || sel.Hidden() {
		return nil
	}
	fallbackRaw, ok := cfg.Proxies[req.FallbackGroup]
	if !ok {
		return nil
	}
	fallbackProxy, ok := fallbackRaw.(*adapter.Proxy)
	if !ok || fallbackProxy == targetProxy || fallbackProxy.Type() < C.Relay {
		return nil
	}
	if groupReaches(fallbackProxy, targetProxy, cfg.Proxies) {
		return nil
	}
	var dnsProxy *adapter.Proxy
	if strings.TrimSpace(req.DnsProxyGroup) != "" {
		if isReservedGroupName(req.DnsProxyGroup) || req.DnsProxyGroup == req.TargetGroup {
			return nil
		}
		raw, ok := cfg.Proxies[req.DnsProxyGroup]
		if !ok {
			return nil
		}
		dp, ok := raw.(*adapter.Proxy)
		if !ok || dp == targetProxy || dp.Type() < C.Relay || groupReaches(dp, targetProxy, cfg.Proxies) {
			return nil
		}
		dnsProxy = dp
	}
	mode := req.Mode
	if mode != "auto" && mode != "day" && mode != "night" {
		mode = "auto"
	}
	sched := normalizeSchedule(req.Schedule)
	ports := normalizeRestrictedPorts(req.RestrictedPorts)
	selMs := req.SelectionTimeoutMs
	if selMs == 0 {
		selMs = 1800
	}
	selMs = max(500, min(selMs, 5000))
	staggerMs := req.StaggerMs
	if staggerMs == 0 {
		staggerMs = 200
	}
	staggerMs = max(50, min(staggerMs, 1000))
	posSec := req.PositiveTtlSec
	if posSec == 0 {
		posSec = 300
	}
	posSec = max(30, min(posSec, 900))
	negSec := req.NegativeTtlSec
	if negSec == 0 {
		negSec = 20
	}
	negSec = max(5, min(negSec, 120))
	fbMs := req.FallbackTimeoutMs
	if fbMs == 0 {
		fbMs = 5000
	}
	fbMs = max(1000, min(fbMs, 15000))

	ctx, cancel := context.WithCancel(context.Background())
	s := &directFallbackSession{
		ctx:             ctx,
		cancel:          cancel,
		profileID:       req.ProfileID,
		cfgDNS:          cfg.DNS,
		targetProxy:     targetProxy,
		fallbackProxy:   fallbackProxy,
		dnsProxy:        dnsProxy,
		directAdapter:   outbound.NewDirect(),
		configuredMode:  mode,
		schedule:        sched,
		restrictedPorts: ports,
		selectionBudget: time.Duration(selMs) * time.Millisecond,
		stagger:         time.Duration(staggerMs) * time.Millisecond,
		positiveTTL:     time.Duration(posSec) * time.Second,
		negativeTTL:     time.Duration(negSec) * time.Second,
		fallbackTimeout: time.Duration(fbMs) * time.Millisecond,
		policyHash:      sha256.Sum256([]byte(fmt.Sprint(req.ProfileID, req.TargetGroup, req.FallbackGroup, req.DnsProxyGroup, mode, sched, ports, selMs, staggerMs, posSec, negSec, fbMs))),
		now:             time.Now,
		detectRoute:     physicalRoutes,
		probeSem:        make(chan struct{}, 16),
		cache:           map[string]directCandidate{},
		safetyCache:     map[string]directSafetyEntry{},
		pending:         map[string]*directFlight{},
		gen:             1,
		epoch:           epoch,
		path:            path,
	}
	s.dialPhysical = func(ctx context.Context, p physicalPath, ip netip.Addr, port string) (net.Conn, error) {
		return p.dial(ctx, ip, port)
	}
	s.resolveDNS = s.defaultResolveDNS
	s.mode = effectiveDirectMode(s.configuredMode, s.schedule, s.now())
	s.lastCheck = s.now()
	s.updatedUTC = s.now().UTC()
	return s
}

func (s *directFallbackSession) fake(ip netip.Addr) bool {
	return s.cfgDNS != nil && (s.cfgDNS.FakeIPRange.Contains(ip) || s.cfgDNS.FakeIPRange6.Contains(ip))
}

func (s *directFallbackSession) isRestrictedPort(port uint16) bool {
	_, ok := s.restrictedPorts[port]
	return ok
}

func (s *directFallbackSession) resetCachesLocked(now time.Time) {
	s.gen++
	s.cache = map[string]directCandidate{}
	s.safetyCache = map[string]directSafetyEntry{}
	s.pending = map[string]*directFlight{}
	s.updatedUTC = now.UTC()
}

// refreshState runs physicalRoutes() strictly outside s.mu and enforces
// monotonic epoch updates so concurrent dials or stale snapshots never regress.
func (s *directFallbackSession) refreshState() (mode string, gen uint64, path physicalPath) {
	now := s.now()
	s.mu.Lock()
	needProbe := s.detectRoute != nil && !s.probing && now.Sub(s.lastCheck) >= time.Second
	beforeEpoch := s.epoch
	if needProbe {
		s.probing = true
	}
	s.mu.Unlock()

	var probed physicalPath
	if needProbe {
		defer func() {
			// Ensure probing flag is never left stuck true on panic.
			if r := recover(); r != nil {
				s.mu.Lock()
				s.probing = false
				s.mu.Unlock()
				panic(r)
			}
		}()
		probed = s.detectRoute()
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	changed := false
	if needProbe {
		s.probing = false
		s.lastCheck = now
		if s.epoch == beforeEpoch && probed != s.path {
			s.path = probed
			s.epoch++
			changed = true
		}
	}
	nextMode := effectiveDirectMode(s.configuredMode, s.schedule, now)
	if nextMode != s.mode {
		s.mode = nextMode
		changed = true
	}
	if changed {
		s.resetCachesLocked(now)
	}
	return s.mode, s.gen, s.path
}

func (s *directFallbackSession) clearCache() {
	s.mu.Lock()
	s.resetCachesLocked(s.now())
	s.mu.Unlock()
}

func (s *directFallbackSession) updateRoute(epoch int64, path physicalPath) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if epoch < s.epoch {
		return
	}
	if epoch > s.epoch || path != s.path {
		if epoch > s.epoch {
			s.epoch = epoch
		} else {
			s.epoch++
		}
		s.path = path
		s.lastCheck = s.now()
		s.resetCachesLocked(s.now())
	}
}

func (s *directFallbackSession) exchangeOverProxy(ctx context.Context, proxy *adapter.Proxy, host string, qtype uint16) (directDNSAnswer, error) {
	q := entryQuery(host, qtype, "")
	wire, err := q.Pack()
	if err != nil {
		return directDNSAnswer{}, errUpstream
	}
	proxyCtx := withDirectFallbackDepth(ctx)
	req, err := http.NewRequestWithContext(proxyCtx, http.MethodPost, publicGoogleDNS, bytes.NewReader(wire))
	if err != nil {
		return directDNSAnswer{}, errUpstream
	}
	req.Header.Set("Content-Type", "application/dns-message")
	req.Header.Set("Accept", "application/dns-message")
	tr := &http.Transport{
		TLSClientConfig:    &tls.Config{ServerName: "dns.google", MinVersion: tls.VersionTLS12, RootCAs: s.roots},
		DisableKeepAlives:  true,
		DisableCompression: true,
		DialContext: func(dctx context.Context, _, _ string) (net.Conn, error) {
			meta := &C.Metadata{NetWork: C.TCP, DstIP: netip.MustParseAddr("8.8.8.8"), DstPort: 443}
			return proxy.DialContext(withDirectFallbackDepth(dctx), meta)
		},
	}
	defer tr.CloseIdleConnections()
	resp, err := tr.RoundTrip(req)
	if err != nil {
		return directDNSAnswer{}, errUpstream
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return directDNSAnswer{}, errUpstream
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, 65536))
	if err != nil || len(body) > 65535 {
		return directDNSAnswer{}, errUpstream
	}
	out := new(dns.Msg)
	if out.Unpack(body) != nil {
		return directDNSAnswer{}, errUpstream
	}
	return directAnswer(q, out, s.fake)
}

func (s *directFallbackSession) defaultResolveDNS(ctx context.Context, path physicalPath, host string, qtype uint16) (directDNSAnswer, error) {
	if s.dnsProxy != nil {
		sub, cancel := context.WithTimeout(ctx, min(750*time.Millisecond, s.selectionBudget/2))
		ans, err := s.exchangeOverProxy(sub, s.dnsProxy, host, qtype)
		cancel()
		if err == nil || errors.Is(err, errUnsafeTarget) || ctx.Err() != nil {
			return ans, err
		}
	}
	targets := []dnsTarget{}
	for _, spec := range []struct {
		endpoint string
		ip       string
		dot      bool
	}{
		{"https://dot.pub/dns-query", "1.12.12.12", true},
		{publicAliDNS, "223.5.5.5", true},
		{publicAliDNS, "2400:3200::1", true},
		{publicAliDNS, "223.5.5.5", false},
		{publicGoogleDNS, "8.8.8.8", true},
		{publicGoogleDNS, "2001:4860:4860::8888", true},
	} {
		ip := netip.MustParseAddr(spec.ip)
		if path.supports(ip) {
			targets = append(targets, dnsTarget{endpoint: spec.endpoint, address: ip, dot: spec.dot})
		}
	}
	if len(targets) == 0 {
		return directDNSAnswer{}, errPhysical
	}
	q := entryQuery(host, qtype, "")
	for _, t := range targets {
		if ctx.Err() != nil {
			return directDNSAnswer{}, ctx.Err()
		}
		sub, cancel := context.WithTimeout(ctx, min(600*time.Millisecond, s.selectionBudget/2))
		r, err := exchangeEntry(sub, path, t, q)
		cancel()
		if errors.Is(err, errPhysical) {
			return directDNSAnswer{}, errPhysical
		}
		if err != nil {
			continue
		}
		ans, err := directAnswer(q, r, s.fake)
		if errors.Is(err, errUnsafeTarget) {
			return ans, err
		}
		if err == nil {
			return ans, nil
		}
	}
	return directDNSAnswer{}, errUpstream
}

func (s *directFallbackSession) probeDirect(ctx context.Context, path physicalPath, ip netip.Addr, host string, port uint16) bool {
	select {
	case s.probeSem <- struct{}{}:
		defer func() { <-s.probeSem }()
	case <-ctx.Done():
		return false
	}
	portStr := strconv.Itoa(int(port))
	conn, err := s.dialPhysical(ctx, path, ip, portStr)
	if err != nil {
		return false
	}
	defer conn.Close()
	stop := context.AfterFunc(ctx, func() { _ = conn.Close() })
	defer stop()
	if deadline, ok := ctx.Deadline(); ok {
		_ = conn.SetDeadline(deadline)
	}
	switch port {
	case 443:
		cfg := &tls.Config{ServerName: host, MinVersion: tls.VersionTLS12, RootCAs: s.roots}
		return tls.Client(conn, cfg).HandshakeContext(ctx) == nil
	case 80, 8080:
		authority := host
		if port != 80 {
			authority = net.JoinHostPort(host, portStr)
		} else if strings.Contains(host, ":") {
			authority = "[" + host + "]"
		}
		if _, err := fmt.Fprintf(conn, "HEAD / HTTP/1.1\r\nHost: %s\r\nConnection: close\r\n\r\n", authority); err != nil {
			return false
		}
		line, err := bufio.NewReaderSize(conn, 4096).ReadSlice('\n')
		return err == nil && directHTTPLine.Match(line)
	default:
		return true
	}
}

func (s *directFallbackSession) choose(parent context.Context, path physicalPath, host string, port uint16, route string) directCandidate {
	ctx, cancel := context.WithTimeout(parent, s.selectionBudget)
	defer cancel()
	qtype := dns.TypeAAAA
	if route == "ipv4" {
		qtype = dns.TypeA
	}
	ans, err := s.resolveDNS(ctx, path, host, qtype)
	negative := directCandidate{until: s.now().Add(s.negativeTTL)}
	if errors.Is(err, errUnsafeTarget) || ans.unsafe {
		negative.unsafe = true
		return negative
	}
	if err != nil {
		return negative
	}
	var usable []netip.Addr
	for _, ip := range ans.ips {
		if !publicEntryIP(ip) || s.fake(ip) {
			negative.unsafe = true
			return negative
		}
		negative.sawPublic = true
		if (route == "ipv4") == ip.Is4() && path.supports(ip) {
			usable = append(usable, ip)
		}
	}
	negative.dnsVerified = true
	if len(usable) == 0 {
		return negative
	}
	maxTry := min(len(usable), max(1, int(s.selectionBudget/s.stagger)+1), 8)
	results := make(chan directCandidate, maxTry)
	finished := make([]chan struct{}, maxTry)
	for i := range finished {
		finished[i] = make(chan struct{})
	}
	ttl := s.positiveTTL
	if ans.minTTL > 0 && ans.minTTL < ttl {
		ttl = ans.minTTL
	}
	for i, ip := range usable[:maxTry] {
		go func(idx int, addr netip.Addr) {
			defer close(finished[idx])
			if idx > 0 {
				delay := time.Duration(idx) * s.stagger
				var prev <-chan struct{}
				if route == "ipv4" {
					prev = finished[idx-1]
				}
				select {
				case <-ctx.Done():
					results <- directCandidate{}
					return
				case <-prev:
				case <-time.After(delay):
				}
			}
			if s.probeDirect(ctx, path, addr, host, port) {
				results <- directCandidate{ip: addr, until: s.now().Add(ttl), sawPublic: true, dnsVerified: true}
			} else {
				results <- directCandidate{}
			}
		}(i, ip)
	}
	for range maxTry {
		select {
		case c := <-results:
			if c.ip.IsValid() {
				return c
			}
		case <-ctx.Done():
			s.probeFailures.Add(1)
			return negative
		}
	}
	s.probeFailures.Add(1)
	return negative
}

func (s *directFallbackSession) selectCandidate(ctx context.Context, path physicalPath, host string, port uint16, route string, gen uint64) directCandidate {
	key := fmt.Sprintf("%s|%s|%d", route, host, port)
	s.mu.Lock()
	if s.gen != gen {
		s.mu.Unlock()
		return directCandidate{gen: gen}
	}
	if old, ok := s.cache[key]; ok && old.until.After(s.now()) && old.gen == gen {
		s.cacheHits.Add(1)
		s.mu.Unlock()
		return old
	}
	if fl := s.pending[key]; fl != nil {
		s.mu.Unlock()
		select {
		case <-fl.done:
			return fl.value
		case <-ctx.Done():
			return directCandidate{gen: gen}
		case <-s.ctx.Done():
			return directCandidate{gen: gen}
		}
	}
	fl := &directFlight{done: make(chan struct{})}
	s.pending[key] = fl
	s.mu.Unlock()

	c := s.choose(s.ctx, path, host, port, route)
	c.gen = gen

	s.mu.Lock()
	if s.pending[key] == fl {
		delete(s.pending, key)
	}
	if s.gen == gen && s.ctx.Err() == nil {
		if len(s.cache) >= 1024 {
			for k := range s.cache {
				delete(s.cache, k)
				break
			}
		}
		s.cache[key] = c
		s.updatedUTC = s.now().UTC()
	}
	fl.value = c
	close(fl.done)
	s.mu.Unlock()
	return c
}

// verifyDomainSafe ensures both A and AAAA records are verified free of
// private/loopback/local/Fake-IP/unsafe-CNAME targets before fallbackProxy is
// ever dialed, even in night mode, single-stack NICs or no-NIC transitions.
func (s *directFallbackSession) verifyDomainSafe(ctx context.Context, path physicalPath, host string, checkedV4, checkedV6, sawPublic bool, gen uint64) bool {
	s.mu.Lock()
	if entry, ok := s.safetyCache[host]; ok && entry.until.After(s.now()) && entry.gen == gen {
		s.mu.Unlock()
		return entry.safe && !entry.unsafe
	}
	s.mu.Unlock()

	unsafe := false
	hasPublic := sawPublic
	v4OK, v6OK := checkedV4, checkedV6
	checkFamily := func(qt uint16) bool {
		qctx, cancel := context.WithTimeout(ctx, s.selectionBudget)
		defer cancel()
		ans, err := s.resolveDNS(qctx, path, host, qt)
		if errors.Is(err, errUnsafeTarget) || ans.unsafe {
			unsafe = true
			return false
		}
		if err != nil {
			return false
		}
		for _, ip := range ans.ips {
			if !publicEntryIP(ip) || s.fake(ip) {
				unsafe = true
				return false
			}
			hasPublic = true
		}
		return true
	}
	if !v4OK {
		v4OK = checkFamily(dns.TypeA)
	}
	if !unsafe && v4OK && !v6OK {
		v6OK = checkFamily(dns.TypeAAAA)
	}
	safe := v4OK && v6OK && !unsafe && hasPublic

	s.mu.Lock()
	if s.gen == gen && s.ctx.Err() == nil {
		if len(s.safetyCache) >= 1024 {
			for k := range s.safetyCache {
				delete(s.safetyCache, k)
				break
			}
		}
		ttl := s.negativeTTL
		if safe {
			ttl = s.positiveTTL
		}
		s.safetyCache[host] = directSafetyEntry{safe: safe, unsafe: unsafe, until: s.now().Add(ttl), gen: gen}
	}
	s.mu.Unlock()
	return safe
}

func (s *directFallbackSession) validateTarget(metadata *C.Metadata) (host string, literalIP netip.Addr, isLiteral bool, err error) {
	if metadata == nil || metadata.DstPort == 0 {
		return "", netip.Addr{}, false, errUnsafeTarget
	}
	if metadata.DstIP.IsValid() {
		dst := metadata.DstIP.Unmap()
		if !s.fake(dst) && !publicEntryIP(dst) {
			return "", netip.Addr{}, false, errUnsafeTarget
		}
	}
	rawHost := metadata.Host
	if rawHost == "" {
		if !metadata.DstIP.IsValid() {
			return "", netip.Addr{}, false, errUnsafeTarget
		}
		ip := metadata.DstIP.Unmap()
		if !publicEntryIP(ip) || s.fake(ip) {
			return "", netip.Addr{}, false, errUnsafeTarget
		}
		return ip.String(), ip, true, nil
	}
	if ip, parseErr := netip.ParseAddr(rawHost); parseErr == nil {
		ip = ip.Unmap()
		if !publicEntryIP(ip) || s.fake(ip) {
			return "", netip.Addr{}, false, errUnsafeTarget
		}
		return ip.String(), ip, true, nil
	}
	if isUnsafeDirectHostname(rawHost) {
		return "", netip.Addr{}, false, errUnsafeTarget
	}
	return entryName(rawHost), netip.Addr{}, false, nil
}

func (s *directFallbackSession) dial(ctx context.Context, proxy *adapter.Proxy, metadata *C.Metadata) (C.Conn, error, bool) {
	if proxy != s.targetProxy || directFallbackDepth(ctx) > 0 || s.ctx.Err() != nil {
		return nil, nil, false
	}
	// Respect manual user overrides: only intercept when targetGroup points to DIRECT.
	if selected := s.targetProxy.Unwrap(metadata, false); selected == nil || selected.Type() != C.Direct {
		return nil, nil, false
	}
	host, literalIP, isLiteral, err := s.validateTarget(metadata)
	if err != nil {
		s.rejectedUnsafe.Add(1)
		return nil, errUnsafeTarget, true
	}
	port := metadata.DstPort
	portStr := strconv.Itoa(int(port))
	mode, gen, path := s.refreshState()
	allow4 := mode == "day" || !s.isRestrictedPort(port)

	dialCtx, cancel := context.WithCancel(ctx)
	defer cancel()
	stopCancel := context.AfterFunc(s.ctx, cancel)
	defer stopCancel()

	checkedV4, checkedV6, sawPublic := false, false, false
	for _, route := range []string{"ipv6", "ipv4"} {
		if route == "ipv6" && path.v6.index == 0 {
			continue
		}
		if route == "ipv4" && (!allow4 || path.v4.index == 0) {
			continue
		}
		var chosen directCandidate
		if isLiteral {
			if (route == "ipv4") != literalIP.Is4() {
				continue
			}
			if s.isRestrictedPort(port) {
				pctx, pcancel := context.WithTimeout(dialCtx, s.selectionBudget)
				ok := s.probeDirect(pctx, path, literalIP, host, port)
				pcancel()
				if !ok {
					s.probeFailures.Add(1)
					continue
				}
			}
			chosen = directCandidate{ip: literalIP, gen: gen, sawPublic: true}
		} else {
			chosen = s.selectCandidate(dialCtx, path, host, port, route, gen)
			if chosen.dnsVerified {
				if route == "ipv4" {
					checkedV4 = true
				} else {
					checkedV6 = true
				}
			}
			if chosen.unsafe {
				s.rejectedUnsafe.Add(1)
				return nil, errUnsafeTarget, true
			}
			if chosen.sawPublic {
				sawPublic = true
			}
			if !chosen.ip.IsValid() {
				continue
			}
		}
		// Re-check generation before opening the fresh business connection (no byte replay).
		if _, currentGen, _ := s.refreshState(); currentGen != chosen.gen {
			break
		}
		openCtx, openCancel := context.WithTimeout(dialCtx, s.selectionBudget)
		rawConn, dialErr := s.dialPhysical(openCtx, path, chosen.ip, portStr)
		openCancel()
		if dialErr == nil {
			if _, currentGen, _ := s.refreshState(); currentGen == chosen.gen {
				c := outbound.NewConn(rawConn, s.directAdapter)
				c.AppendToChains(s.targetProxy)
				if chosen.ip.Is6() {
					s.ipv6Connections.Add(1)
				} else {
					s.ipv4Connections.Add(1)
				}
				return c, nil, true
			}
			_ = rawConn.Close()
			break
		}
		if !isLiteral {
			s.mu.Lock()
			if s.gen == gen {
				delete(s.cache, fmt.Sprintf("%s|%s|%d", route, host, port))
			}
			s.mu.Unlock()
		}
	}

	// Mandatory dual-stack DNS safety gate before forwarding any domain to fallbackProxy.
	if !isLiteral {
		if !s.verifyDomainSafe(dialCtx, path, host, checkedV4, checkedV6, sawPublic, gen) {
			s.rejectedUnsafe.Add(1)
			return nil, errUnsafeTarget, true
		}
	}

	// Direct paths exhausted: dial authorized fallbackGroup.
	fbCtx, fbCancel := context.WithTimeout(withDirectFallbackDepth(dialCtx), s.fallbackTimeout)
	defer fbCancel()
	cleanMeta := metadata.Clone()
	if cleanMeta.Host != "" {
		cleanMeta.DstIP = netip.Addr{}
	}
	fbConn, fbErr := s.fallbackProxy.DialContext(fbCtx, cleanMeta)
	if fbErr != nil {
		return nil, fbErr, true
	}
	fbConn.AppendToChains(s.targetProxy)
	s.fallbackConnections.Add(1)
	return fbConn, nil, true
}

func (s *directFallbackSession) snapshot() map[string]any {
	mode, _, _ := s.refreshState()
	s.mu.Lock()
	epoch := s.epoch
	cacheSize := len(s.cache)
	updated := ""
	if !s.updatedUTC.IsZero() {
		updated = s.updatedUTC.UTC().Format(time.RFC3339)
	}
	s.mu.Unlock()
	return map[string]any{
		"enabled":             true,
		"configuredMode":      s.configuredMode,
		"effectiveMode":       mode,
		"networkEpoch":        epoch,
		"ipv6Connections":     s.ipv6Connections.Load(),
		"ipv4Connections":     s.ipv4Connections.Load(),
		"fallbackConnections": s.fallbackConnections.Load(),
		"rejectedUnsafe":      s.rejectedUnsafe.Load(),
		"cacheHits":           s.cacheHits.Load(),
		"probeFailures":       s.probeFailures.Load(),
		"cacheSize":           cacheSize,
		"updated":             updated,
	}
}

type directFallbackController struct {
	sync.Mutex
	current *directFallbackSession
	serial  int64
}

var directFallback directFallbackController

func stopDirectFallback() {
	directFallback.Lock()
	defer directFallback.Unlock()
	directFallback.stopLocked()
}

func (c *directFallbackController) stopLocked() {
	adapter.DirectFallbackLookup.Store(nil)
	if s := c.current; s != nil {
		s.cancel()
		c.current = nil
	}
}

func notifyDirectFallbackRoute(epoch int64, path physicalPath) {
	directFallback.Lock()
	s := directFallback.current
	directFallback.Unlock()
	if s != nil {
		s.updateRoute(epoch, path)
	}
}

func currentSmartEntryRoute() (int64, physicalPath) {
	p := physicalRoutes()
	smartEntry.Lock()
	defer smartEntry.Unlock()
	if !smartEntry.initialized || smartEntry.current == nil {
		smartEntry.observe(p, false, time.Now())
	}
	return smartEntry.epoch, smartEntry.path
}

// Lock order: config -> membership -> (smartEntry read/release) -> directFallback -> session.
func directFallbackControl(req directFallbackRequest) map[string]any {
	configMu.Lock()
	defer configMu.Unlock()
	defer provider.LockMembership()()
	if shutdownResult != nil {
		return map[string]any{"enabled": false}
	}
	var epoch int64
	var path physicalPath
	if req.Op == "apply" || req.Op == "status" {
		epoch, path = currentSmartEntryRoute()
	}
	c := &directFallback
	c.Lock()
	defer c.Unlock()
	switch req.Op {
	case "apply", "stop":
		if req.Serial <= c.serial {
			if c.current != nil {
				return c.current.snapshot()
			}
			return map[string]any{"enabled": false}
		}
		c.serial = req.Serial
		c.stopLocked()
		if req.Op == "stop" {
			return map[string]any{"enabled": false}
		}
		s := buildDirectFallback(currentConfig, req, epoch, path)
		if s == nil {
			return map[string]any{"enabled": false}
		}
		hook := adapter.DirectFallbackHook(s.dial)
		c.current = s
		adapter.DirectFallbackLookup.Store(&hook)
		return s.snapshot()
	case "clear_cache":
		if c.current != nil && req.ProfileID == c.current.profileID && req.Serial == c.serial {
			c.current.clearCache()
			return c.current.snapshot()
		}
		return map[string]any{"enabled": false}
	case "status":
		if c.current != nil && (req.ProfileID == 0 || req.ProfileID == c.current.profileID) && req.Serial == c.serial {
			c.current.updateRoute(epoch, path)
			return c.current.snapshot()
		}
		return map[string]any{"enabled": false}
	default:
		return map[string]any{"enabled": false}
	}
}
