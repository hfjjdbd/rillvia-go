package core

import (
	"context"
	"errors"
	"fmt"
	"sync/atomic"
	"testing"
	"time"

	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/adapter/outbound"
	G "github.com/metacubex/mihomo/adapter/outboundgroup"
	AP "github.com/metacubex/mihomo/adapter/provider"
	"github.com/metacubex/mihomo/common/utils"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	P "github.com/metacubex/mihomo/constant/provider"
	"github.com/metacubex/mihomo/hub/executor"
	"github.com/metacubex/mihomo/tunnel"
)

type extensionTestProxy struct {
	C.Proxy
	name  string
	kind  C.AdapterType
	calls atomic.Int32
}

func (p *extensionTestProxy) Name() string        { return p.name }
func (p *extensionTestProxy) Addr() string        { return "203.0.113.10:443" }
func (p *extensionTestProxy) Type() C.AdapterType { return p.kind }
func (p *extensionTestProxy) SupportUDP() bool    { return true }
func (p *extensionTestProxy) DialContext(context.Context, *C.Metadata) (C.Conn, error) {
	p.calls.Add(1)
	return nil, errors.New("offline fixture")
}

type extensionTestProvider struct {
	P.ProxyProvider
	nodes   []C.Proxy
	vehicle P.VehicleType
	kind    P.ProviderType
	version uint32
}

func (p *extensionTestProvider) Type() P.ProviderType       { return p.kind }
func (p *extensionTestProvider) VehicleType() P.VehicleType { return p.vehicle }
func (p *extensionTestProvider) Version() uint32            { return p.version }
func (p *extensionTestProvider) Proxies() []C.Proxy         { return p.nodes }

func TestExtensionNodesPage(t *testing.T) {
	a := &extensionTestProvider{}
	tunnel.UpdateProxies(nil, map[string]P.ProxyProvider{"a": a})
	t.Cleanup(func() { tunnel.UpdateProxies(nil, nil) })
	req := extensionNodeRequest{Provider: "a", Cursor: -1, Limit: new(999)}
	if listExtensionNodes(req).Ready {
		t.Fatal("pending")
	}
	a.version = 1
	for i := range 257 {
		a.nodes = append(a.nodes, &extensionTestProxy{name: fmt.Sprint(i), kind: C.Trojan})
	}
	for _, kind := range []C.AdapterType{C.Direct, C.Relay, C.Selector, C.Pass, C.Reject} {
		a.nodes = append(a.nodes, &extensionTestProxy{name: kind.String(), kind: kind})
	}
	page := listExtensionNodes(req)
	if !page.Ready || page.Total != 257 || len(page.Nodes) != 256 || *page.Next != 256 {
		t.Fatal(page.Total)
	}
	req.Cursor = *page.Next
	req.Limit = new(0)
	last := listExtensionNodes(req)
	if len(last.Nodes) != 1 || last.Nodes[0].Key != "256" || last.Next != nil || last.Generation != page.Generation {
		t.Fatal(last)
	}
	a.version++
	if listExtensionNodes(req).Generation == last.Generation {
		t.Fatal("version")
	}
	a.vehicle = P.Compatible
	if listExtensionNodes(req).Ready {
		t.Fatal("compatible")
	}
	a.vehicle = P.File
	a.kind = P.Rule
	if listExtensionNodes(req).Ready {
		t.Fatal("rule")
	}
}

func TestExtensionPinnedInstanceAndOrderedFilter(t *testing.T) {
	left := &extensionTestProxy{name: "same", kind: C.Trojan}
	right := &extensionTestProxy{name: "same", kind: C.Trojan}
	special := &extensionTestProxy{name: "a.+[x]`", kind: C.Trojan}
	a := &extensionTestProvider{version: 1, nodes: []C.Proxy{left}}
	b := &extensionTestProvider{version: 1, nodes: []C.Proxy{right, &extensionTestProxy{name: "aZx", kind: C.Trojan}, special}}
	tunnel.UpdateProxies(nil, map[string]P.ProxyProvider{"a": a, "b": b})
	t.Cleanup(func() { tunnel.UpdateProxies(nil, nil) })
	target := extensionTarget{"b", "same", snapshotSource(b).generation, "node_1"}
	req := egressRequest{ID: "test", Targets: []extensionTarget{target}}
	batch, err := extensionProbes.run(req)
	if err != nil || batch.Results[0].Name != "node_1" || right.calls.Load() == 0 || left.calls.Load() != 0 {
		t.Fatal(batch, err)
	}
	if r, err := extensionProbes.run(egressRequest{ID: "guess", Names: []string{"same"}}); err != nil || r.Results[0].Error != "not_found" {
		t.Fatal(r, err)
	}
	req.Targets[0].Name = "missing"
	if _, err := extensionProbes.run(req); err == nil {
		t.Fatal("guess")
	}
	req.Targets[0] = target
	b.version++
	if _, err := extensionProbes.run(req); err == nil {
		t.Fatal("stale")
	}
	group, err := G.NewSelector(G.GroupCommonOption{Name: "g", Filter: "\\Aa\\.\\+\\[x\\]\\x60\\z`\\Asame\\z"}, G.SelectorOption{}, nil, []P.ProxyProvider{b})
	if err != nil {
		t.Fatal(err)
	}
	if got := group.Proxies(); len(got) != 2 || got[0] != special || got[1] != right {
		t.Fatal(got)
	}
}

func TestExtensionSelectionCandidate(t *testing.T) {
	const candidate = `proxy-providers:
  first:
    type: inline
    payload:
      - {name: same, type: socks5, server: 203.0.113.10, port: 1080}
  second:
    type: inline
    payload:
      - {name: same, type: socks5, server: 203.0.113.11, port: 1080}
proxy-groups:
  - name: approved
    type: fallback
    use: [second]
    empty-fallback: REJECT
    rillvia-generation: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
    filter: '\Asame\z'
rules: ['MATCH,approved']
`
	if err := config.ValidateCandidate([]byte(candidate)); err != nil {
		t.Fatal(err)
	}
}

type offlineVehicle struct {
	P.Vehicle
	path string
}

func (v offlineVehicle) Type() P.VehicleType { return P.HTTP }
func (v offlineVehicle) Path() string        { return v.path }
func (v offlineVehicle) Write([]byte) error  { return nil }
func (v offlineVehicle) Read(context.Context, utils.HashType) ([]byte, utils.HashType, error) {
	return nil, utils.HashType{}, errors.New("offline")
}

func TestExtensionRecoveryAndFailClosed(t *testing.T) {
	events := make(chan string, 8)
	old := executor.DefaultProviderLoadedHook
	executor.DefaultProviderLoadedHook = func(name string) { events <- name }
	t.Cleanup(func() { executor.DefaultProviderLoadedHook = old })
	parse := func(data []byte) ([]C.Proxy, error) {
		name, server := "same", "203.0.113.10"
		switch string(data) {
		case "renamed":
			name = "other"
		case "replaced":
			server = "203.0.113.11"
		}
		p, err := adapter.ParseProxy(map[string]any{"name": name, "type": "socks5", "server": server, "port": 1080})
		return []C.Proxy{p}, err
	}
	pd, err := AP.NewProxySetProvider("source", 0, []map[string]any{{"name": "fallback"}}, parse, offlineVehicle{path: t.TempDir() + "/missing"}, AP.NewHealthCheck(nil, "", 0, 0, true, nil))
	if err != nil {
		t.Fatal(err)
	}
	defer pd.Close()
	if pd.Initial() == nil || len(pd.Proxies()) != 1 || snapshotSource(pd).generation != "" {
		t.Fatal("fallback payload must be pending")
	}
	update := func(payload string) {
		t.Helper()
		if _, _, err := pd.SideUpdate([]byte(payload)); err != nil {
			t.Fatal(err)
		}
		select {
		case name := <-events:
			if name != "source" {
				t.Fatal(name)
			}
		case <-time.After(time.Second):
			t.Fatal("missed recovery/update")
		}
	}
	update("verified")
	stamp := snapshotSource(pd).generation
	if pd.Version() != 1 || stamp == "" {
		t.Fatal("not ready")
	}
	reject := adapter.NewProxy(outbound.NewReject())
	proxies := map[string]C.Proxy{"REJECT": reject, "COMPATIBLE": adapter.NewProxy(outbound.NewCompatible())}
	groups := []G.ProxyGroup{}
	for _, kind := range []string{"fallback", "select", "url-test"} {
		g, err := G.ParseProxyGroup(map[string]any{"name": "managed", "type": kind, "use": []string{"source"}, "filter": "^same$", "rillvia-generation": stamp}, proxies, map[string]P.ProxyProvider{"source": pd}, nil, nil)
		if err != nil {
			t.Fatal(err)
		}
		if g.Now() != "same" {
			t.Fatal(kind, g.Now())
		}
		groups = append(groups, g)
		empty, err := G.ParseProxyGroup(map[string]any{"name": "empty", "type": kind, "use": []string{"source"}, "filter": "^missing$", "rillvia-generation": stamp}, proxies, map[string]P.ProxyProvider{"source": pd}, nil, nil)
		if err != nil || empty.Unwrap(nil, false) != reject {
			t.Fatal("empty group did not reject", kind, err)
		}
	}
	for _, payload := range []string{"replaced", "renamed"} {
		update(payload)
		for _, g := range groups {
			if g.Now() != "REJECT" || g.Unwrap(nil, false) != reject || len(g.Proxies()) != 1 || g.Proxies()[0] != reject {
				t.Fatalf("%s leaked on %s", g.Type(), payload)
			}
		}
	}
}
