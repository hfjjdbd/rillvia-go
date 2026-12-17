package core

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

type fakeEgress func(context.Context, string, time.Duration) egressResult

func (f fakeEgress) probe(c context.Context, n string, d time.Duration) egressResult {
	return f(c, n, d)
}

func TestExtensionEgressBatch(t *testing.T) {
	var live, peak atomic.Int32
	var once sync.Once
	full := make(chan struct{})
	m := egressManager{detector: fakeEgress(func(c context.Context, n string, d time.Duration) egressResult {
		if d != time.Second {
			t.Errorf("timeout %v", d)
		}
		count := live.Add(1)
		defer live.Add(-1)
		for old := peak.Load(); old < count; old = peak.Load() {
			if peak.CompareAndSwap(old, count) {
				break
			}
		}
		if count == 4 {
			once.Do(func() { close(full) })
		}
		select {
		case <-full:
		case <-c.Done():
			t.Error("worker barrier timed out")
		}
		switch n {
		case "timeout":
			<-c.Done()
		case "panic":
			panic("not for export")

		}
		return egressResult{OK: true}
	})}
	high, low := 99, 0
	r := egressRequest{nil, "a", []string{"timeout", "panic", "1", "2", "3", "4", "5", "6", "1"}, &low, &high}
	b, err := m.run(r)
	if err != nil || len(b.Results) != 8 || peak.Load() != 4 || b.Results[0].Error != "timeout" || b.Results[1].Error != "failed" || !b.Results[2].OK || len(m.active) != 0 {
		t.Fatal(b, peak.Load(), err)
	}
	for i := 0; i < 258; i++ {
		r.Names = append(r.Names, fmt.Sprint(i))
	}
	if _, err = m.run(r); err == nil {
		t.Fatal("oversize")
	}
	if _, err = m.run(egressRequest{Names: []string{"1"}}); err == nil {
		t.Fatal("empty ID")
	}
	if boundedEgress(nil, 2, 1, 4) != 2 || boundedEgress(&low, 2, 1, 4) != 1 || boundedEgress(new(16000), 5000, 1000, 15000) != 15000 {
		t.Fatal("limits")
	}
}
func TestExtensionEgressCancel(t *testing.T) {
	started := make(chan struct{})
	m := egressManager{detector: fakeEgress(func(c context.Context, n string, d time.Duration) egressResult {
		if d != 5*time.Second {
			t.Error("default")
		}
		if n == "second" {
			close(started)
			<-c.Done()
		}
		return egressResult{OK: true}
	})}
	r := egressRequest{ID: "batch", Names: []string{"first", "second", "third"}, Workers: new(1)}
	out := make(chan egressBatch, 1)
	go func() { b, _ := m.run(r); out <- b }()
	select {
	case <-started:
	case <-time.After(time.Second):
		t.Fatal("start")
	}
	if _, err := m.run(r); err == nil {
		t.Fatal("duplicate")
	}
	if m.cancel(egressRequest{ID: "other"}) || !m.cancel(r) {
		t.Fatal("id")
	}
	select {
	case b := <-out:
		if !b.Cancelled || len(b.Results) != 1 || b.Results[0].Name != "first" || len(m.active) != 0 || m.cancel(r) {
			t.Fatal(b)
		}
	case <-time.After(time.Second):
		t.Fatal("cancel")
	}
}
func TestExtensionEgressRedaction(t *testing.T) {
	b, err := extensionProbes.run(egressRequest{ID: "missing", Names: []string{"missing.test"}})
	if err != nil || b.Results[0].Error != "not_found" {
		t.Fatal(b, err)
	}
	r, ok := parseEgress(`{"ip":"203.0.113.1","country_code":"us","region":"CA","city":"LA","extra":"omit"}`, 31)
	raw, _ := json.Marshal(r)
	var fields map[string]any
	if !ok || r.Code != "US" || r.Region != "CA" || r.Latency != 31 || strings.Contains(string(raw), "omit") || json.Unmarshal(raw, &fields) != nil || len(fields) != 9 {
		t.Fatal(string(raw))
	}
	if _, ok := parseEgress(`{"ip":"127.0.0.1","country_code":"US"}`, 1); ok {
		t.Fatal("private")
	}
}

func TestExtensionEgressEarlyCancel(t *testing.T) {
	var calls atomic.Int32
	m := egressManager{detector: fakeEgress(func(context.Context, string, time.Duration) egressResult {
		calls.Add(1)
		return egressResult{OK: true}
	})}
	r := egressRequest{ID: "early", Names: []string{"A"}}
	m.cancel(r)
	m.cancel(r)
	b, err := m.run(r)
	if err != nil || !b.Cancelled || b.Results == nil || len(b.Results) != 0 || calls.Load() != 0 || len(m.active) != 0 || len(m.early) != 0 {
		t.Fatalf("early cancel: %+v %v calls=%d", b, err, calls.Load())
	}
	b, err = m.run(r)
	if err != nil || b.Cancelled || calls.Load() != 1 {
		t.Fatal("consumed tombstone", b, err)
	}
	m.cancel(r)
	m.early[r.ID] = time.Now().Add(-time.Second)
	b, err = m.run(r)
	if err != nil || b.Cancelled || calls.Load() != 2 || len(m.early) != 0 {
		t.Fatal("expired tombstone", b, err)
	}
	m.cancel(egressRequest{ID: " "})
	m.cancel(egressRequest{ID: strings.Repeat("a", 257)})
	if len(m.early) != 0 {
		t.Fatal("invalid IDs cached")
	}
	for i := 0; i < earlyCancelLimit+12; i++ {
		m.cancel(egressRequest{ID: fmt.Sprint(i)})
	}
	if len(m.early) != earlyCancelLimit {
		t.Fatal("unbounded cancellations", len(m.early))
	}
	m.cancel(r)
	b, err = m.run(r)
	if err != nil || !b.Cancelled || calls.Load() != 2 || len(m.early) != earlyCancelLimit-1 {
		t.Fatal("newest lost", b, err)
	}
}
