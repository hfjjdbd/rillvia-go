package core

import (
	"context"
	"encoding/json"
	"errors"
	"net/netip"
	"strings"
	"sync"
	"time"
	"unicode"

	"github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/tunnel"
)

type egressRequest struct {
	Targets []extensionTarget `json:"targets"`
	ID      string            `json:"requestId"`
	Names   []string          `json:"nodeNames"`
	Timeout *int              `json:"timeoutMs"`
	Workers *int              `json:"concurrency"`
}
type egressResult struct {
	Name    string `json:"nodeName"`
	OK      bool   `json:"ok"`
	IP      string `json:"ip"`
	Country string `json:"country"`
	Code    string `json:"countryCode"`
	Region  string `json:"region"`
	City    string `json:"city"`
	Latency int64  `json:"latencyMs"`
	Error   string `json:"error"`
}
type egressBatch struct {
	Results   []egressResult `json:"results"`
	Cancelled bool           `json:"cancelled"`
}

type egressDetector interface {
	probe(context.Context, string, time.Duration) egressResult
}
type activeEgress struct{ pins map[string]constant.Proxy }

func (a activeEgress) probe(ctx context.Context, name string, timeout time.Duration) egressResult {
	p := a.pins[name]
	// 拒绝内置出口和策略组。固定已校验的节点，避免重载时二次查找走错出口。
	if !extensionProxy(p) {
		return egressResult{Error: "not_found"}
	}
	for _, url := range []string{"https://get.geojs.io/v1/ip/geo.json", "https://ipwho.is"} {
		r := runProbe(ctx, probeRequest{pinned: p, proxyName: name, url: url, timeout: timeout,
			headers: map[string]string{"User-Agent": browserUserAgent}, maxBody: outboundIpMaxBody, noRedirect: true})
		if r == nil || ctx.Err() != nil || r.Error == probeErrorTimeout {
			return egressResult{Error: probeErrorTimeout}
		}
		if r.Error == "" && r.StatusCode == 200 {
			if result, ok := parseEgress(r.Body, r.Delay); ok {
				return result
			}
		}
	}
	return egressResult{Error: probeErrorFailed}
}

func parseEgress(body string, delay int64) (egressResult, bool) {
	var g struct {
		IP, Country, Region, City string
		Code                      string `json:"country_code"`
	}
	if json.Unmarshal([]byte(body), &g) != nil {
		return egressResult{}, false
	}
	ip, err := netip.ParseAddr(g.IP)
	ip = ip.Unmap()
	if err != nil || ip.Zone() != "" || !ip.IsGlobalUnicast() || ip.IsPrivate() || sharedAddressSpace.Contains(ip) {
		return egressResult{}, false
	}
	code := strings.ToUpper(g.Code)
	if len(code) != 2 || strings.Trim(code, "ABCDEFGHIJKLMNOPQRSTUVWXYZ") != "" {
		return egressResult{}, false
	}
	for _, v := range []string{g.Country, g.Region, g.City} {
		if len(v) > 128 || strings.IndexFunc(v, unicode.IsControl) >= 0 {
			return egressResult{}, false
		}
	}
	return egressResult{OK: true, IP: ip.String(), Country: g.Country, Code: code, Region: g.Region, City: g.City, Latency: delay}, true
}

const (
	earlyCancelLimit = 256
	earlyCancelTTL   = 10 * time.Second
)

type egressManager struct {
	detector egressDetector
	mu       sync.Mutex
	active   map[string]context.CancelFunc
	early    map[string]time.Time
}

var extensionProbes = egressManager{detector: activeEgress{}}
var egressSlots = make(chan struct{}, 4)

// IPC 分派顺序不保证 goroutine 的执行顺序。登记和取消共用一把锁，
// 过期条目在下一次操作回收，不为每个 ID 启动定时器。
func (m *egressManager) pruneEarly(now time.Time) {
	for id, expires := range m.early {
		if !expires.After(now) {
			delete(m.early, id)
		}
	}
}

func (m *egressManager) cancel(req egressRequest) bool {
	if strings.TrimSpace(req.ID) == "" || len(req.ID) > 256 {
		return false
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	now := time.Now()
	m.pruneEarly(now)
	if cancel := m.active[req.ID]; cancel != nil {
		cancel()
		return true
	}
	if m.early == nil {
		m.early = make(map[string]time.Time)
	}
	if _, exists := m.early[req.ID]; !exists && len(m.early) >= earlyCancelLimit {
		var oldest string
		for id, expires := range m.early {
			if oldest == "" || expires.Before(m.early[oldest]) {
				oldest = id
			}
		}
		delete(m.early, oldest)
	}
	m.early[req.ID] = now.Add(earlyCancelTTL)
	// 返回值仍表示是否取消了已登记的活动请求。
	return false
}

func boundedEgress(v *int, def, low, high int) int {
	if v == nil {
		return def
	}
	return max(low, min(*v, high))
}

func (m *egressManager) one(detector egressDetector, parent context.Context, name string, timeout time.Duration) (out egressResult) {
	defer func() {
		if recover() != nil {
			out = egressResult{Error: probeErrorFailed}
		}
		out.Name = name
	}()
	ctx, stop := context.WithTimeout(parent, timeout)
	defer stop()
	select {
	case egressSlots <- struct{}{}:
		defer func() { <-egressSlots }()
	case <-ctx.Done():
		return egressResult{Error: probeErrorTimeout}
	}
	result := detector.probe(ctx, name, timeout)
	if ctx.Err() != nil {
		return egressResult{Error: probeErrorTimeout}
	}
	return result
}

func (m *egressManager) run(req egressRequest) (egressBatch, error) {
	var batch egressBatch
	detector := m.detector
	if len(req.Targets) > 0 {
		if len(req.Names) > 0 || len(req.Targets) > 256 {
			return batch, errors.New("invalid targets")
		}
		pins, err := pinExtensionTargets(req.Targets)
		if err != nil {
			return batch, err
		}
		detector = activeEgress{pins}
		for _, t := range req.Targets {
			req.Names = append(req.Names, t.Ref)
		}
	} else if _, active := detector.(activeEgress); active {
		// 顶层表不含外部来源，永远不按合并后的名字查找。
		configMu.Lock()
		detector = activeEgress{tunnel.Proxies()}
		configMu.Unlock()
	}
	if strings.TrimSpace(req.ID) == "" || len(req.ID) > 256 || len(req.Names) == 0 {
		return batch, errors.New("invalid request")
	}
	seen := map[string]bool{}
	var names []string
	for _, name := range req.Names {
		if seen[name] {
			continue
		}
		if len(names) >= 256 || strings.TrimSpace(name) == "" || len(name) > 1024 || strings.IndexFunc(name, unicode.IsControl) >= 0 {
			return batch, errors.New("invalid nodeNames")
		}
		names = append(names, name)
		seen[name] = true
	}
	timeout := time.Duration(boundedEgress(req.Timeout, 5000, 1000, 15000)) * time.Millisecond
	workers := boundedEgress(req.Workers, 2, 1, 4)
	m.mu.Lock()
	m.pruneEarly(time.Now())
	if _, ok := m.early[req.ID]; ok {
		delete(m.early, req.ID)
		m.mu.Unlock()
		return egressBatch{Results: []egressResult{}, Cancelled: true}, nil
	}
	if m.active == nil {
		m.active = map[string]context.CancelFunc{}
	}
	if m.active[req.ID] != nil {
		m.mu.Unlock()
		return batch, errors.New("duplicate requestId")
	}
	ctx, cancel := context.WithCancel(context.Background())
	m.active[req.ID] = cancel
	m.mu.Unlock()
	defer cancel()
	results := make([]egressResult, len(names))
	var wg sync.WaitGroup
	jobs := make(chan int, len(names))
	for i := range names {
		jobs <- i
	}
	close(jobs)
	for range min(workers, len(names)) {
		wg.Go(func() {
			for i := range jobs {
				if ctx.Err() != nil {
					return
				}
				r := m.one(detector, ctx, names[i], timeout)
				if ctx.Err() != nil {
					return
				}
				results[i] = r
			}
		})
	}
	wg.Wait()
	m.mu.Lock()
	delete(m.active, req.ID)
	batch.Cancelled = ctx.Err() != nil
	m.mu.Unlock()
	batch.Results = make([]egressResult, 0, len(names))
	for _, r := range results {
		if r.Name != "" {
			batch.Results = append(batch.Results, r)
		}
	}
	return batch, nil
}
