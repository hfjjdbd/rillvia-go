package core

import (
	"cmp"
	"context"
	"crypto/sha256"
	"crypto/tls"
	"errors"
	"fmt"
	"net/netip"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/config"
)

type entrySample struct{ port, sni string }
type entryKey struct {
	profile         int64
	sourceStableKey string
	networkEpoch    int64
	policyHash      [32]byte
	host            string
	sampleVersion   [32]byte
}
type entryPlan struct {
	key               entryKey
	samples           []entrySample
	upstream          string
	blocked, ecs, dot bool
	budget            time.Duration
	sources           []string
}
type entryRecord struct {
	ips                     []netip.Addr
	failure                 string
	updated, expires, stale time.Time
}
type entrySession struct {
	ctx         context.Context
	cancel      context.CancelFunc
	done        chan struct{}
	path        physicalPath
	cfg         *config.DNS
	entries     map[string]*entryPlan
	proxies     map[*adapter.Proxy]*entryPlan
	aliases     map[string]string
	boundaries  map[string]entryBoundary
	sourceRules []map[string]any
	exchange    entryExchange
	probe       entryProbe
	now         func() time.Time
	mu          sync.Mutex
	cache       map[entryKey]entryRecord
	waiting     map[entryKey]chan struct{}
	work        chan *entryPlan
}

func sampleEntries(all []entrySample) []entrySample {
	if len(all) <= 3 {
		return all
	}
	return []entrySample{all[0], all[len(all)/2], all[len(all)-1]}
}

type entryProbe func(context.Context, physicalPath, netip.Addr, entrySample) error

func handshakeEntry(ctx context.Context, path physicalPath, ip netip.Addr, sample entrySample) error {
	conn, err := path.dial(ctx, ip, sample.port)
	if err != nil {
		return err
	}
	defer conn.Close()
	// Probe only. No credentials or application bytes, no shared TLS state.
	return tls.Client(conn, &tls.Config{ServerName: sample.sni, MinVersion: tls.VersionTLS12}).HandshakeContext(ctx)
}

func (s *entrySession) rank(ctx context.Context, ips []netip.Addr, samples []entrySample) ([]netip.Addr, error) {
	type score struct {
		ip    netip.Addr
		count int
		slow  time.Duration
		bind  bool
	}
	scores := make([]score, len(ips))
	for i, ip := range ips {
		scores[i].ip = ip
	}
	for _, sample := range sampleEntries(samples) {
		// A round barrier prevents any second sample overtaking a first sample.
		for start := 0; start < len(ips) && ctx.Err() == nil; start += 4 {
			var wg sync.WaitGroup
			for i := start; i < min(start+4, len(ips)); i++ {
				wg.Go(func() {
					sub, cancel := context.WithTimeout(ctx, 1200*time.Millisecond)
					defer cancel()
					before := s.now()
					err := s.probe(sub, s.path, ips[i], sample)
					if err == nil && sub.Err() == nil {
						scores[i].count++
						scores[i].slow = max(scores[i].slow, s.now().Sub(before))
					}
					if errors.Is(err, errPhysical) {
						scores[i].bind = true
					}
				})
			}
			wg.Wait()
		}
	}
	slices.SortStableFunc(scores, func(a, b score) int {
		if a.count != b.count {
			return b.count - a.count
		}
		return cmp.Compare(a.slow, b.slow)
	})
	var out []netip.Addr
	for _, v := range scores {
		if v.count > 0 && len(out) < 3 {
			out = append(out, v.ip)
		}
		if v.bind && len(out) == 0 {
			return nil, errPhysical
		}
	}
	if len(out) == 0 {
		return nil, errProbe
	}
	return out, nil
}

func (s *entrySession) fake(ip netip.Addr) bool {
	return s.cfg != nil && (s.cfg.FakeIPRange.Contains(ip) || s.cfg.FakeIPRange6.Contains(ip))
}

func (s *entrySession) fresh(e *entryPlan, old entryRecord) entryRecord {
	ctx, cancel := context.WithTimeout(s.ctx, e.budget)
	defer cancel()
	ips, err := s.resolve(ctx, e)
	if err == nil {
		ips, err = s.rank(ctx, ips, e.samples)
	}
	now := s.now()
	if err == nil {
		return entryRecord{ips: ips, updated: now, expires: now.Add(180 * time.Second), stale: now.Add(240 * time.Second)}
	}
	if ctx.Err() != nil {
		err = ctx.Err()
	}
	failure := "timeout"
	switch err {
	case errUpstream, errProbe, errConflict, errPhysical:
		failure = err.Error()
	}
	r := entryRecord{failure: failure, updated: now, expires: now.Add(30 * time.Second)}
	if err != errConflict && err != errPhysical && now.Before(old.stale) {
		r.ips = old.ips
		r.stale = old.stale
		if r.expires.After(r.stale) {
			r.expires = r.stale
		}
	}
	return r
}

func (s *entrySession) scheduleLocked(e *entryPlan, force bool) chan struct{} {
	if ch := s.waiting[e.key]; ch != nil {
		return ch
	}
	if !force && s.now().Before(s.cache[e.key].expires) {
		return nil
	}
	ch := make(chan struct{})
	s.waiting[e.key] = ch
	s.work <- e // one slot per plan, at most one outstanding job per key
	return ch
}
func (s *entrySession) warm(force bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, private := range []bool{true, false} {
		for _, e := range s.entries {
			if (e.upstream != "" || e.blocked) == private {
				s.scheduleLocked(e, force)
			}
		}
	}
}
func (s *entrySession) refresh(names []string, policy entryRequest) {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, g := range policy.Grants {
		if !slices.Contains(names, g.ProviderName) {
			continue
		}
		stable := sourceID(policy.ProfileID, g.ProviderName) + "." + g.Generation
		for _, e := range s.entries {
			if slices.Contains(e.sources, stable) {
				s.scheduleLocked(e, true)
			}
		}
	}
}
func (s *entrySession) run() {
	defer close(s.done)
	ticker := time.NewTicker(time.Second)
	defer ticker.Stop()
	s.warm(false)
	for {
		select {
		case <-s.ctx.Done():
			return
		case <-ticker.C:
			s.warm(false)
		case e := <-s.work:
			if s.ctx.Err() != nil {
				return
			}
			s.mu.Lock()
			old := s.cache[e.key]
			s.mu.Unlock()
			record := s.fresh(e, old)
			s.mu.Lock()
			if s.ctx.Err() == nil {
				s.cache[e.key] = record
			}
			close(s.waiting[e.key])
			delete(s.waiting, e.key)
			s.mu.Unlock()
		}
	}
}
func (s *entrySession) lookup(ctx context.Context, identity any, host string) ([]netip.Addr, error, bool) {
	proxy, ok := identity.(*adapter.Proxy)
	if !ok {
		return nil, nil, false
	}
	e := s.proxies[proxy]
	if e == nil || e.key.host != entryName(host) {
		return nil, nil, false
	}
	s.mu.Lock()
	ch := s.scheduleLocked(e, false)
	s.mu.Unlock()
	if ch != nil {
		select {
		case <-ctx.Done():
			return nil, ctx.Err(), true
		case <-s.ctx.Done():
			return nil, context.Canceled, true
		case <-ch:
		}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	r := s.cache[e.key]
	if s.ctx.Err() != nil || len(r.ips) == 0 || !s.now().Before(r.stale) {
		return nil, errUpstream, true
	}
	return slices.Clone(r.ips), nil, true
}

func (e *entryPlan) seal(profile, epoch int64) {
	slices.Sort(e.sources)
	e.samples = sampleEntries(e.samples)
	e.key.profile = profile
	e.key.networkEpoch = epoch
	e.key.sourceStableKey = strings.Join(e.sources, ",")
	e.key.policyHash = sha256.Sum256([]byte(fmt.Sprint(e.upstream, e.blocked, e.ecs, e.dot, e.budget)))
	e.key.sampleVersion = sha256.Sum256([]byte(fmt.Sprintf("%q", e.samples)))
}
