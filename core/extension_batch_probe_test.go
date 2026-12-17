package core

import (
	"context"
	"encoding/json"
	"fmt"
	"github.com/metacubex/mihomo/adapter"
	G "github.com/metacubex/mihomo/adapter/outboundgroup"
	C "github.com/metacubex/mihomo/constant"
	P "github.com/metacubex/mihomo/constant/provider"
	"github.com/metacubex/mihomo/tunnel"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func fixtureBatch(t *testing.T, n int) (*batchJob, *extensionTestProvider) {
	t.Helper()
	pd := &extensionTestProvider{version: 1}
	for i := range n {
		pd.nodes = append(pd.nodes, &extensionTestProxy{name: fmt.Sprint(i), kind: C.Trojan})
	}
	tunnel.UpdateProxies(nil, map[string]P.ProxyProvider{"fixture": pd})
	gen := snapshotSource(pd).generation
	req := batchCommand{JobRef: t.Name(), Rounds: 1, External: true}
	for i, p := range pd.nodes {
		req.Targets = append(req.Targets, extensionTarget{"fixture", p.Name(), gen, fmt.Sprintf("node_%032x", i)})
	}
	j, err := newBatchJob(req)
	if err != nil {
		t.Fatal(err)
	}
	batchJobs.Store(req.JobRef, j)
	j.frame.State = "paused"
	t.Cleanup(func() { j.stop(); batchJobs.Delete(req.JobRef); tunnel.UpdateProxies(nil, nil) })
	return j, pd
}

func fakeResponse(r probeRequest, city string) *ProbeResult {
	switch {
	case strings.Contains(r.url, "generate_204"):
		return &ProbeResult{StatusCode: 204, Delay: 31, tlsMs: 7}
	case strings.Contains(r.url, "geojs"):
		return &ProbeResult{StatusCode: 200, Delay: 13, Body: fmt.Sprintf(`{"ip":"203.0.113.1","country_code":"US","city":"%s"}`, city)}
	case strings.Contains(r.url, "trace"):
		return &ProbeResult{StatusCode: 200, Body: "loc=US"}
	}
	return &ProbeResult{StatusCode: 200}
}

func batchOp(t *testing.T, j *batchJob, op string) batchFrame {
	t.Helper()
	f, err := extensionBatch(batchCommand{JobRef: j.req.JobRef, Op: op})
	if err != nil {
		t.Fatal(err)
	}
	return f
}

func waitBatch(t *testing.T, j *batchJob, state string) batchFrame {
	t.Helper()
	for range 2000 {
		f := batchOp(t, j, "snapshot")
		if f.State == state {
			return f
		}
		time.Sleep(time.Millisecond)
	}
	t.Fatal("timeout", state)
	return batchFrame{}
}

func TestBatchRounds(t *testing.T) {
	j, _ := fixtureBatch(t, 1)
	j.req.Rounds = 3
	for _, tc := range []struct {
		cities     string
		stable, ok bool
	}{{"aba", true, true}, {"abb", true, true}, {"abc", false, true}, {"ab!", false, false}, {"-aa", false, false}, {"aa-", false, false}} {
		i, calls := -1, 0
		j.call = func(_ context.Context, r probeRequest) *ProbeResult {
			calls++
			if strings.Contains(r.url, "generate_204") {
				i++
				if tc.cities[i] == '-' {
					return &ProbeResult{StatusCode: 200}
				}
			}
			res := fakeResponse(r, tc.cities[i:i+1])
			if tc.cities[i] == '!' && strings.Contains(r.url, "trace") {
				res.Body = "loc=JP"
			}
			return res
		}
		l := batchLane{j, j.req.Targets[0]}
		row := l.scan(j.ctx)
		if row.OK != tc.ok || row.Stable != tc.stable || tc.cities[0] == '-' && calls != 1 || row.OK && (row.Geo != 13 || row.Connect != 31 || row.TLS != 7) {
			t.Fatal(row, calls)
		}
	}
}

func TestBatchIndependentSameService(t *testing.T) {
	j, pd := fixtureBatch(t, 2)
	group, err := G.NewSelector(G.GroupCommonOption{Name: "fixture-group"}, G.SelectorOption{}, nil, []P.ProxyProvider{pd})
	if err != nil || group.Set("1") != nil {
		t.Fatal("fixture selector")
	}
	tunnel.UpdateProxies(map[string]C.Proxy{"fixture-group": adapter.NewProxy(group)}, map[string]P.ProxyProvider{"fixture": pd})
	defer func() {
		if group.Now() != "1" {
			t.Fatal("selection changed")
		}
	}()
	j.req.Services = []string{"github"}
	var calls atomic.Int32
	gate := make(chan struct{})
	j.call = func(ctx context.Context, r probeRequest) *ProbeResult {
		if !r.noRedirect || r.pinned == nil || r.pinned.Name() != r.proxyName {
			t.Error("pin")
		}
		if strings.Contains(r.url, "github") {
			if calls.Add(1) == 2 {
				close(gate)
			}
			select {
			case <-ctx.Done():
				t.Error("cross cancel")
			case <-gate:
			case <-time.After(time.Second):
				t.Error("not concurrent")
			}
		}
		return fakeResponse(r, "A")
	}
	batchOp(t, j, "resume")
	for _, r := range waitBatch(t, j, "completed").Rows {
		if r.Services[0].Status != "ok" {
			t.Fatal(r)
		}
	}
	if len(pd.nodes) != 2 || calls.Load() != 2 {
		t.Fatal(calls.Load())
	}
}

func TestBatchPausePages(t *testing.T) {
	j, _ := fixtureBatch(t, 300)
	j.req.Concurrency = new(1)
	gate := make(chan struct{})
	start := make(chan struct{})
	var calls atomic.Int32
	j.call = func(ctx context.Context, r probeRequest) *ProbeResult {
		if calls.Add(1) == 1 {
			close(start)
			<-gate
		}
		return fakeResponse(r, "A")
	}
	batchOp(t, j, "resume")
	<-start
	batchOp(t, j, "pause")
	close(gate)
	if f := waitBatch(t, j, "paused"); f.Completed != 1 {
		t.Fatal(f.Completed)
	}
	batchOp(t, j, "resume")
	if f := waitBatch(t, j, "completed"); f.Passed != 300 || calls.Load() != 900 {
		t.Fatal(f.Passed, calls.Load())
	}
}

func TestBatchStaleResume(t *testing.T) {
	j, pd := fixtureBatch(t, 1)
	pd.version++
	if _, err := extensionBatch(batchCommand{Op: "resume", JobRef: j.req.JobRef}); err == nil {
		t.Fatal("stale")
	}
}

func TestBatchDiscardLate(t *testing.T) {
	j, _ := fixtureBatch(t, 2)
	gate := make(chan struct{})
	start := make(chan struct{}, 2)
	j.call = func(ctx context.Context, r probeRequest) *ProbeResult {
		start <- struct{}{}
		<-gate
		return fakeResponse(r, "A")
	}
	batchOp(t, j, "resume")
	<-start
	batchOp(t, j, "cancel")
	close(gate)
	time.Sleep(15 * time.Millisecond)
	j.mu.Lock()
	defer j.mu.Unlock()
	if j.frame.State != "cancelled" || len(j.frame.Rows) != 0 {
		t.Fatal(j.frame)
	}
}

func TestBatchQualityQuota(t *testing.T) {
	j, _ := fixtureBatch(t, 1)
	t.Cleanup(func() { qualityQuota.Lock(); qualityQuota.next = [6]time.Time{}; qualityQuota.Unlock() })
	l := batchLane{j, j.req.Targets[0]}
	calls := 0
	j.call = func(_ context.Context, r probeRequest) *ProbeResult { calls++; return &ProbeResult{StatusCode: 429} }
	for _, ip := range []string{"203.0.113.1", "203.0.113.1", "203.0.113.2"} {
		if j.quality.lookup(j.ctx, &l, ip).Type != "unknown" {
			t.Fatal("429")
		}
	}
	if calls != 1 || len(qualityTemplates) != 6 {
		t.Fatal(calls)
	}
	for _, url := range qualityTemplates {
		if !strings.HasPrefix(url, "https://") {
			t.Fatal("plaintext")
		}
	}
	for _, id := range strings.Fields("google github youtube chatgpt claude gemini netflix disney prime_video spotify tiktok discord bilibili") {
		if _, ok := batchChecker(id); !ok {
			t.Fatal(id)
		}
	}
	if _, ok := batchChecker("custom"); ok {
		t.Fatal("custom")
	}
}

func TestBatchInlineCollisionAndInput(t *testing.T) {
	var r batchCommand
	if json.Unmarshal([]byte(`{"op":"start","url":"custom"}`), &r) == nil {
		t.Fatal("unknown argument")
	}
	inline := &extensionTestProxy{name: "same", kind: C.Trojan}
	external := &extensionTestProxy{name: "same", kind: C.Trojan}
	pd := &extensionTestProvider{version: 1, nodes: []C.Proxy{external}}
	tunnel.UpdateProxies(map[string]C.Proxy{"same": inline}, map[string]P.ProxyProvider{"source": pd})
	t.Cleanup(func() { tunnel.UpdateProxies(nil, nil) })
	ref := "node_" + strings.Repeat("a", 32)
	j, err := newBatchJob(batchCommand{Rounds: 1, Targets: []extensionTarget{{Name: "same", Ref: ref}}})
	if err != nil {
		t.Fatal(err)
	}
	defer j.stop()
	if j.pins[ref] != inline || tunnel.AllProxies()["same"] != external {
		t.Fatal("inline shadowed")
	}
}

func TestBatchThreeStagesDeduplicateAndDisagree(t *testing.T) {
	j, _ := fixtureBatch(t, 2)
	j.req.Quality = true
	j.req.Services = []string{"github"}
	t.Cleanup(func() { qualityQuota.Lock(); qualityQuota.next = [6]time.Time{}; qualityQuota.Unlock() })
	var quality, services atomic.Int32
	j.call = func(_ context.Context, r probeRequest) *ProbeResult {
		for _, url := range qualityTemplates {
			if strings.HasPrefix(r.url, strings.Split(url, "%s")[0]) {
				quality.Add(1)
				return &ProbeResult{StatusCode: 200, Body: `{"type":"hosting","is_proxy":true}`}
			}
		}
		if strings.Contains(r.url, "github") {
			services.Add(1)
		}
		return fakeResponse(r, "A")
	}
	batchOp(t, j, "resume")
	f := waitBatch(t, j, "completed")
	if f.Passed != 2 || quality.Load() != 6 || services.Load() != 2 {
		t.Fatal(f.Passed, quality.Load(), services.Load())
	}
	for _, r := range f.Rows {
		if r.Quality.Type != "hosting" || r.Quality.Risk != "high" || r.Quality.Confidence != 100 || r.Quality.At == 0 {
			t.Fatal(r)
		}
	}
	qualityQuota.Lock()
	qualityQuota.next = [6]time.Time{}
	qualityQuota.Unlock()
	j.call = func(_ context.Context, r probeRequest) *ProbeResult {
		if strings.Contains(r.url, "ident.me") {
			return &ProbeResult{StatusCode: 200, Body: `{"type":"business"}`}
		}
		return &ProbeResult{StatusCode: 200, Body: `{"type":"hosting"}`}
	}
	l := batchLane{j, j.req.Targets[0]}
	if j.quality.lookup(j.ctx, &l, "203.0.113.2").Type != "unknown" {
		t.Fatal("disagreement")
	}
}
