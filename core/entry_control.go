package core

import (
	"context"
	"fmt"
	"net"
	"net/netip"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/adapter/provider"
	"github.com/metacubex/mihomo/component/resolver"
	"github.com/metacubex/mihomo/component/trie"
	"github.com/metacubex/mihomo/config"
	P "github.com/metacubex/mihomo/constant/provider"
	D "github.com/metacubex/mihomo/dns"
)

type entryGrant struct {
	ProviderName, Generation, Template string
	ECS, DoT                           bool
	BudgetMS                           int
}
type entryRequest struct {
	Op                string
	ProfileID, Serial int64
	Grants            []entryGrant
	Providers         []string
}
type entryController struct {
	sync.Mutex
	current       *entrySession
	policy        entryRequest
	epoch, serial int64
	path          physicalPath
	initialized   bool
	lastChange    time.Time
	watch         *time.Timer
	heartbeat     time.Time
}

var smartEntry entryController

// Synchronous, including provider replacement. The worker never takes the
// configuration or membership locks.
func stopEntries() {
	smartEntry.Lock()
	defer smartEntry.Unlock()
	smartEntry.stopLocked()
	smartEntry.policy = entryRequest{}
}
func (c *entryController) stopLocked() {
	if c.watch != nil {
		c.watch.Stop()
		c.watch = nil
	}
	if s := c.current; s != nil {
		s.cancel()
		<-s.done
		resolver.EntryLookup.Store(nil)
		c.current = nil
	}
}

func init() {
	provider.BeforeProxySetChange = func() {
		stopEntries()
		stopDirectFallback()
	}
}

func normalizeDoHURL(raw string) (string, bool) {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || !strings.EqualFold(u.Scheme, "https") || u.Hostname() == "" || u.User != nil || u.Fragment != "" {
		return "", false
	}
	u.Scheme = "https"
	host := strings.ToLower(u.Hostname())
	port := u.Port()
	if port == "" || port == "443" {
		if strings.Contains(host, ":") {
			u.Host = "[" + host + "]"
		} else {
			u.Host = host
		}
	} else {
		u.Host = net.JoinHostPort(host, port)
	}
	return u.String(), true
}

func policyFor(cfg *config.DNS, name string) (string, bool) {
	if cfg == nil {
		return "", false
	}
	var upstream string
	apply := func(list []D.NameServer, explicit bool) bool {
		found := false
		for _, ns := range list {
			if ns.Net != "https" {
				continue
			}
			norm, ok := normalizeDoHURL(ns.Addr)
			if !ok || ns.ProxyName != "" || ns.ProxyAdapter != nil || len(ns.Params) != 0 || upstream != "" && upstream != norm {
				return false
			}
			found = true
			upstream = norm
		}
		return found || !explicit
	}
	matched := false
	for _, policy := range cfg.ProxyServerPolicy {
		var ok bool
		if policy.Matcher != nil {
			ok = policy.Matcher.MatchDomain(name)
		} else {
			tr := trie.New[bool]()
			if tr.Insert(policy.Domain, true) != nil {
				return "", true
			}
			ok = tr.Search(name) != nil
		}
		if ok {
			matched = true
			if !apply(policy.NameServers, true) {
				return "", true
			}
		}
	}
	if !matched && !apply(cfg.ProxyServerNameserver, false) {
		return "", true
	}
	return upstream, false
}

type entryBoundary struct {
	upstream string
	blocked  bool
}

func (b *entryBoundary) merge(upstream string, blocked bool) {
	if blocked || upstream != "" && b.upstream != "" && b.upstream != upstream {
		b.blocked = true
	}
	if upstream != "" {
		b.upstream = upstream
	}
}

// Source documents can carry their own DNS section. Treat an ambiguous
// dedicated declaration as a restriction, including on an unselected source
// that shares the host. When policyOnly is true, evaluate only explicit
// domain-policy rules (and invalid flags), never projecting a single source's
// default nameserver onto unrelated domains or DoH bootstrap hostnames.
func sourceBoundary(fields map[string]any, name string, policyOnly bool) entryBoundary {
	var b entryBoundary
	if fields == nil {
		return b
	}
	if fields["invalid"] != nil {
		b.blocked = true
	}
	add := func(raw any, explicit bool) {
		list, ok := raw.([]any)
		if !ok {
			list = []any{raw}
		}
		found := false
		for _, item := range list {
			v, ok := item.(string)
			if !ok {
				b.blocked = true
				continue
			}
			if strings.HasPrefix(strings.ToLower(strings.TrimSpace(v)), "https://") {
				if norm, ok := normalizeDoHURL(v); ok {
					b.merge(norm, false)
					found = true
				} else {
					b.blocked = true
				}
			} else if strings.Contains(strings.ToLower(v), "https:") {
				b.blocked = true
			}
		}
		if explicit && !found {
			b.blocked = true
		}
	}
	for _, key := range []string{"proxy-server-nameserver", "nameserver"} {
		matched := false
		if raw, ok := fields[key+"-policy"]; ok {
			rules, valid := raw.(map[string]any)
			if !valid {
				b.blocked = true
			}
			for pattern, values := range rules {
				parts := strings.Split(pattern, ",")
				for _, part := range parts {
					part = strings.TrimSpace(part)
					tr := trie.New[bool]()
					if part == "" || strings.Contains(part, ":") || tr.Insert(part, true) != nil {
						b.blocked = true
						continue
					}
					if tr.Search(name) != nil {
						matched = true
						add(values, true)
					}
				}
			}
		}
		if !matched && !policyOnly {
			if raw, ok := fields[key]; ok {
				add(raw, false)
			}
		}
		if matched || (!policyOnly && (b.upstream != "" || b.blocked)) {
			return b
		}
	}
	return b
}

func sourceBoundaries(cfg *config.Config) (map[string]entryBoundary, []map[string]any) {
	result := map[string]entryBoundary{}
	var rules []map[string]any
	seenRules := map[*adapter.Proxy]bool{}
	for _, pd := range cfg.Providers {
		if pd == nil || pd.VehicleType() == P.Compatible {
			continue
		}
		addedProviderRule := false
		for _, member := range pd.Proxies() {
			p, ok := member.(*adapter.Proxy)
			if !ok {
				continue
			}
			if p.EntryDNS != nil && !addedProviderRule && !seenRules[p] {
				rules = append(rules, p.EntryDNS)
				seenRules[p] = true
				addedProviderRule = true
			}
			host, _, err := net.SplitHostPort(p.Addr())
			if err != nil {
				continue
			}
			host = entryName(host)
			b := result[host]
			own := sourceBoundary(p.EntryDNS, host, false)
			b.merge(own.upstream, own.blocked)
			result[host] = b
		}
	}
	return result, rules
}

func (s *entrySession) restricted(name string) bool {
	_, known := s.aliases[name]
	_, entry := s.boundaries[name]
	if known || entry {
		return true
	}
	for _, rules := range s.sourceRules {
		b := sourceBoundary(rules, name, true)
		if b.blocked || b.upstream != "" {
			return true
		}
	}
	return false
}

// Only the serial worker reads or extends the alias ownership table. A
// dedicated answer may reserve a previously unknown name, never publish it.
func (s *entrySession) compatible(e *entryPlan, name string) bool {
	upstream, blocked := policyFor(s.cfg, name)
	b := s.boundaries[name]
	b.merge(upstream, blocked)
	for _, rules := range s.sourceRules {
		own := sourceBoundary(rules, name, true)
		b.merge(own.upstream, own.blocked)
	}
	if b.blocked || b.upstream != "" && b.upstream != e.upstream {
		return false
	}
	if owner, ok := s.aliases[name]; ok && owner != e.upstream {
		return false
	}
	if other := s.entries[name]; other != nil && (other.blocked || other.upstream != e.upstream) {
		if e.upstream != "" {
			s.aliases[name] = e.upstream
		}
		return false
	}
	s.aliases[name] = e.upstream
	return true
}

func buildEntries(cfg *config.Config, req entryRequest, path physicalPath, epoch int64) *entrySession {
	if cfg == nil || req.ProfileID == 0 || cfg.LedgerProfile != req.ProfileID || len(req.Grants) == 0 {
		return nil
	}
	boundaries, sourceRules := sourceBoundaries(cfg)
	s := &entrySession{cfg: cfg.DNS, boundaries: boundaries, sourceRules: sourceRules, path: path, entries: map[string]*entryPlan{}, proxies: map[*adapter.Proxy]*entryPlan{}, aliases: map[string]string{}, exchange: exchangeEntry, probe: handshakeEntry, now: time.Now, cache: map[entryKey]entryRecord{}, waiting: map[entryKey]chan struct{}{}, done: make(chan struct{})}
	for _, g := range req.Grants {
		members, generation := P.ExtensionMembers(cfg.Providers[g.ProviderName])
		if generation == "" || generation != g.Generation {
			return nil
		}
		stable := sourceID(req.ProfileID, g.ProviderName) + "." + generation
		for _, member := range members {
			proxy, ok := member.(*adapter.Proxy)
			if !ok {
				continue
			}
			name, port, err := net.SplitHostPort(proxy.Addr())
			name = entryName(name)
			if err != nil || !strings.Contains(name, ".") || strings.ContainsAny(name, " /\\#@:?") {
				continue
			}
			if _, err := netip.ParseAddr(name); err == nil {
				continue
			}
			n, err := strconv.ParseUint(port, 10, 16)
			if err != nil || n == 0 {
				continue
			}
			e := s.entries[name]
			if e == nil {
				upstream, blocked := policyFor(cfg.DNS, name)
				b := s.boundaries[name]
				b.merge(upstream, blocked)
				e = &entryPlan{key: entryKey{host: name}, upstream: b.upstream, blocked: b.blocked, ecs: g.ECS, dot: g.DoT, budget: 10 * time.Second}
				s.entries[name] = e
			}
			if g.Template != "public" && (g.Template != "dedicated" && g.Template != "private" || e.upstream == "") {
				e.blocked = true
			}
			e.ecs = e.ecs && g.ECS && e.upstream == ""
			e.dot = e.dot && g.DoT && e.upstream == ""
			e.budget = min(e.budget, time.Duration(max(1000, min(g.BudgetMS, 10000)))*time.Millisecond)
			if !slices.Contains(e.sources, stable) {
				e.sources = append(e.sources, stable)
			}
			sni := proxy.EntrySNI
			if sni == "" {
				sni = name
			}
			sample := entrySample{port, sni}
			if !slices.Contains(e.samples, sample) {
				e.samples = append(e.samples, sample)
			}
			s.proxies[proxy] = e
		}
	}
	if len(s.entries) == 0 {
		return nil
	}
	for _, e := range s.entries {
		e.seal(req.ProfileID, epoch)
	}
	s.ctx, s.cancel = context.WithCancel(context.Background())
	s.work = make(chan *entryPlan, len(s.entries))
	return s
}

type entryHealth struct {
	Ready    int            `json:"ready"`
	Total    int            `json:"total"`
	Winners  int            `json:"winners"`
	Failures map[string]int `json:"failures"`
	Updated  string         `json:"updated"`
}

func (s *entrySession) health(stable string) entryHealth {
	h := entryHealth{Failures: map[string]int{}}
	if s == nil {
		return h
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	var latest time.Time
	for _, e := range s.entries {
		if !slices.Contains(e.sources, stable) {
			continue
		}
		h.Total++
		r := s.cache[e.key]
		if len(r.ips) > 0 && s.now().Before(r.stale) {
			h.Ready++
			h.Winners += len(r.ips)
		}
		if r.failure != "" {
			h.Failures[r.failure]++
		}
		if r.updated.After(latest) {
			latest = r.updated
		}
	}
	if !latest.IsZero() {
		h.Updated = latest.UTC().Format(time.RFC3339)
	}
	return h
}

func (c *entryController) observe(path physicalPath, connected bool, now time.Time) bool {
	if !c.initialized {
		c.initialized = true
		c.path = path
		c.epoch = max(c.epoch+1, now.UnixMicro())
		return false
	}
	if path == c.path && (!connected || now.Sub(c.lastChange) < 500*time.Millisecond) {
		return false
	}
	c.path = path
	if now.Sub(c.lastChange) >= 500*time.Millisecond {
		c.epoch++
	}
	c.lastChange = now
	notifyDirectFallbackRoute(c.epoch, c.path)
	return true
}

// Watch the physical route even while Dart is waiting on a long action. A
// lost host must not leave a policy alive indefinitely. A stale timer cannot
// act on a newer session, including after a provider replacement.
func (c *entryController) watchLocked(s *entrySession) {
	c.watch = time.AfterFunc(500*time.Millisecond, func() {
		configMu.Lock()
		defer configMu.Unlock()
		defer provider.LockMembership()()
		c.Lock()
		defer c.Unlock()
		if c.current != s {
			return
		}
		if time.Since(c.heartbeat) > 60*time.Second {
			c.stopLocked()
			c.policy = entryRequest{}
			return
		}
		if c.observe(physicalRoutes(), false, time.Now()) {
			c.replaceLocked()
		} else {
			c.watchLocked(s)
		}
	})
}
func (c *entryController) replaceLocked() {
	c.stopLocked()
	c.current = buildEntries(currentConfig, c.policy, c.path, c.epoch)
	if s := c.current; s != nil {
		hook := resolver.EntryHook(s.lookup)
		s.warm(false)
		resolver.EntryLookup.Store(&hook)
		go s.run()
		c.watchLocked(s)
	}
}

// Lock order: config -> membership -> controller -> session. Only the host
// submits grants. No endpoint, address or upstream is ever serialized.
func entryControl(req entryRequest) map[string]any {
	configMu.Lock()
	defer configMu.Unlock()
	defer provider.LockMembership()()
	c := &smartEntry
	c.Lock()
	defer c.Unlock()
	out := map[string]any{}
	if shutdownResult != nil {
		return out
	}
	replace := false
	switch req.Op {
	case "apply", "stop":
		if req.Serial <= c.serial {
			return out
		}
		c.serial = req.Serial
		c.stopLocked()
		c.policy = entryRequest{}
		if req.Op == "stop" || len(req.Grants) == 0 {
			return out
		}
		c.policy = req
		replace = true
	case "poll", "connectivity":
	case "refresh", "read":
	default:
		return out
	}
	if req.Serial == c.serial && (replace || req.Op == "poll" || req.Op == "connectivity") {
		c.heartbeat = time.Now()
	}
	if replace || req.Op == "poll" && c.current == nil || req.Op == "connectivity" {
		if c.observe(physicalRoutes(), req.Op == "connectivity", time.Now()) {
			replace = true
		}
	}
	if replace {
		c.replaceLocked()
	}
	out["networkEpoch"] = c.epoch
	out["enabled"] = c.current != nil
	if req.Op == "read" || req.Op == "refresh" {
		if c.current != nil && req.ProfileID == c.policy.ProfileID && req.Serial == c.serial {
			if req.Op == "refresh" {
				c.current.refresh(req.Providers, c.policy)
			}
			rows := map[string]entryHealth{}
			for _, g := range c.policy.Grants {
				if !slices.Contains(req.Providers, g.ProviderName) {
					continue
				}
				rows[g.ProviderName] = c.current.health(fmt.Sprintf("%s.%s", sourceID(req.ProfileID, g.ProviderName), g.Generation))
			}
			out["sources"] = rows
		}
	}
	return out
}
