package core

import (
	"encoding/json"
	"errors"
	"github.com/metacubex/bbolt"
	"github.com/metacubex/mihomo/adapter/outboundgroup"
	"github.com/metacubex/mihomo/adapter/provider"
	"github.com/metacubex/mihomo/common/buf"
	"github.com/metacubex/mihomo/component/profile/cachefile"
	"net"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/listener"
	LC "github.com/metacubex/mihomo/listener/config"
	"github.com/metacubex/mihomo/tunnel"
	"github.com/metacubex/mihomo/tunnel/statistic"
)

type ledgerTCP struct {
	C.Conn
	closed bool
}

func (*ledgerTCP) Chains() C.Chain             { return C.Chain{"first", "inner", "outer"} }
func (*ledgerTCP) ProviderChains() C.Chain     { return C.Chain{"sample", "ignored", "other"} }
func (*ledgerTCP) RemoteDestination() string   { return "" }
func (*ledgerTCP) Write(b []byte) (int, error) { return len(b), nil }
func (*ledgerTCP) Read(b []byte) (int, error)  { return len(b), nil }
func (c *ledgerTCP) Close() error              { c.closed = true; return nil }

type ledgerUDP struct{ C.PacketConn }

func (ledgerUDP) Chains() C.Chain                           { return C.Chain{"first", "inner", "outer"} }
func (ledgerUDP) ProviderChains() C.Chain                   { return C.Chain{"sample", "", "other"} }
func (ledgerUDP) RemoteDestination() string                 { return "" }
func (ledgerUDP) WriteTo(b []byte, _ net.Addr) (int, error) { return len(b), nil }
func (ledgerUDP) ReadFrom(b []byte) (int, net.Addr, error)  { return len(b), nil, nil }
func (ledgerUDP) Close() error                              { return nil }

func ledgerFixture(t *testing.T) (*trafficLedger, *time.Time) {
	now := time.Date(2026, 12, 31, 23, 59, 59, 0, time.Local)
	l := openLedger(filepath.Join(t.TempDir(), "ledger.json"), func() time.Time { return now })
	prev := activeLedger.Swap(l)

	t.Cleanup(func() { activeLedger.Store(prev) })
	return l, &now
}

func TestLedgerNativeTCPUDP(t *testing.T) {
	l, now := ledgerFixture(t)
	m := new(statistic.Manager)
	tcp := statistic.NewTCPTracker(&ledgerTCP{}, m, &C.Metadata{LedgerProfile: 7}, nil, 7, 9, true)
	tcp.Write(make([]byte, 11))
	tcp.Read(make([]byte, 13))
	_, late := tcp.UnwrapWriter()
	tcp.Close()
	late[0](17)
	tcp.Close()
	udp := statistic.NewUDPTracker(ledgerUDP{}, m, &C.Metadata{LedgerProfile: 7}, nil, 2, 3, true)
	udp.WriteTo(make([]byte, 19), nil)
	udp.ReadFrom(make([]byte, 23))
	udp.Close()
	id := sourceID(7, "sample")
	p := l.data.Current[id]
	if len(l.data.Current) != 1 || p == nil || p.Upload != 56 || p.Download != 48 {
		t.Fatal(l.data, p)
	}
	long := statistic.NewTCPTracker(&ledgerTCP{}, m, &C.Metadata{LedgerProfile: 7}, nil, 5, 4, true)

	*now = now.Add(time.Second)
	long.Write(make([]byte, 31))
	long.Close()
	if p.Upload != 31 || p.Download != 0 || len(l.data.History) != 1 {
		t.Fatal(p)
	}
	for _, old := range l.data.History {
		if old.Upload != 61 || old.Download != 52 {
			t.Fatal(old)
		}
	}
	*now = now.Add(-time.Hour)
	l.add(id, 1, 1)
	if p.Upload != 32 || p.Download != 1 {
		t.Fatal("clock rollback", p)
	}
	for _, kind := range []string{"unknown", "direct", "internal_probe"} {
		binding := statistic.OpenTraffic(7, "", kind == "direct", kind == "internal_probe")
		binding.Emit(1, 2)
		binding.Release()
		if l.data.Current[kind].Download != 2 {
			t.Fatal(kind)
		}
	}
}

func TestLedgerConcurrentClose(t *testing.T) {
	l, _ := ledgerFixture(t)
	tcp := statistic.NewTCPTracker(&ledgerTCP{}, new(statistic.Manager), &C.Metadata{LedgerProfile: 7}, nil, 1, 2, true)
	_, up := tcp.UnwrapWriter()
	_, down := tcp.UnwrapReader()
	var wg sync.WaitGroup
	for range 4 {
		wg.Go(func() {
			for range 500 {
				up[0](3)
				down[0](5)
			}
		})
	}
	tcp.Close()
	wg.Wait()
	p := l.data.Current[sourceID(7, "sample")]
	if p.Upload != 6001 || p.Download != 10002 {
		t.Fatal(p)
	}
}

func TestLedgerFirstFlushGap(t *testing.T) {
	l, _ := ledgerFixture(t)
	l.add("fresh", 7, 1)
	restarted := openLedger(l.path, l.now)
	if restarted.period("fresh", 0).Gap != "unclean_shutdown" {
		t.Fatal("first flush gap")
	}
}

func TestLedgerDayRestart(t *testing.T) {
	l, now := ledgerFixture(t)
	l.add("a", 10, 20)
	l.add("b", 7, 8)
	l.period("a", 12)
	*now = now.Add(time.Hour)
	if l.period("a", 0).Upload != 10 || l.period("b", 0).Upload != 0 {
		t.Fatal(l.data)
	}
	l.flush(false)
	l.flush(false)
	restarted := openLedger(l.path, l.now)
	p := restarted.period("a", 0)
	if p.Gap != "unclean_shutdown" || p.Upload != 10 || p.Day != 12 || p.Seq != 1 {
		t.Fatal(p)
	}
	*now = now.AddDate(0, 0, 11)
	restarted.add("a", 3, 5)
	restarted.flush(true)
	final := openLedger(l.path, l.now).period("a", 0)
	if final.Gap != "" || final.Upload != 3 || final.Day != 12 {
		t.Fatal(final)
	}
}

func TestLedgerExtensionSelection(t *testing.T) {
	keepTunnel(t)
	l, _ := ledgerFixture(t)
	names := config.GetProxyNameList()
	t.Cleanup(func() { config.SetProxyNameList(names) })
	cfg, err := config.Parse([]byte(`tun: {enable: false}
proxy-providers:
  sample:
    type: inline
    payload:
      - {name: first, type: socks5, server: 203.0.113.1, port: 1080}
      - {name: second, type: socks5, server: 203.0.113.2, port: 1080}
proxy-groups:
  - {name: active, type: select, use: [sample]}
  - {name: auto, type: fallback, use: [sample]}
rules: ["MATCH,active"]
`))
	if err != nil {
		t.Fatal(err)
	}
	bindLedgerProfile(cfg, 7)
	withCurrentConfig(t, cfg)
	tunnel.UpdateProfileProxies(7, cfg.Proxies, cfg.Providers)
	conn := &ledgerTCP{}
	tcp := statistic.NewTCPTracker(conn, statistic.DefaultManager, &C.Metadata{LedgerProfile: 7}, nil, 11, 12, true)
	defer tcp.Close()
	req := ledgerRequest{Profile: 7, Provider: "sample", Group: "active", Member: "second"}
	for _, bad := range [][2]string{{"GLOBAL", "second"}, {"auto", "second"}, {"active", "DIRECT"}, {"active", "REJECT"}, {"active", "missing"}} {
		if extensionSelector(bad[0], bad[1]) != nil {
			t.Fatal(bad)
		}
	}
	get := func() selectionRequest {
		r := ledgerStats(req)
		if !r.Complete || r.Upload != 11 || r.Ticket == "" {
			t.Fatal(r)
		}
		return selectionRequest{req.Group, req.Member, &r.Version, &r.Selected, r.Ticket}
	}
	a := get()
	a.Group = "unauthorized"
	if extensionSelect(a)["status"] != "denied" {
		t.Fatal("unexpected group")
	}
	b := get()
	bumpRouteEpoch()
	if extensionSelect(b)["status"] != "stale_route" {
		t.Fatal("stale route")
	}
	c := get()
	l.data.Current[sourceID(7, "sample")].Gap = "unclean_shutdown"
	if extensionSelect(c)["status"] != "ledger_incomplete" {
		t.Fatal("gap")
	}
	l.data.Current[sourceID(7, "sample")].Gap = ""
	d, other := get(), get()
	replies := make(chan string, 2)
	for _, r := range []selectionRequest{d, other} {
		go func() { replies <- extensionSelect(r)["status"] }()
	}
	got := map[string]bool{<-replies: true, <-replies: true}
	if !got["switched"] || !got["stale_route"] || extensionSelect(d)["status"] != "denied" || conn.closed || statistic.DefaultManager.Get(tcp.ID()) == nil {
		t.Fatal("selection or existing flow")
	}
}

func TestLedgerDelayedDialProfile(t *testing.T) {
	keepTunnel(t)
	l, _ := ledgerFixture(t)
	cfg, err := config.Parse([]byte("tun: {enable: false}"))
	if err != nil {
		t.Fatal(err)
	}
	tunnel.UpdateProfileProxies(7, cfg.Proxies, cfg.Providers)
	tcp, udp := &C.Metadata{SpecialProxy: "DIRECT", NetWork: C.TCP}, &C.Metadata{SpecialProxy: "DIRECT", NetWork: C.UDP}
	for _, m := range []*C.Metadata{tcp, udp} {
		if _, err = tunnel.ResolveRoute(m); err != nil {
			t.Fatal(err)
		}
	}
	// 两个拨号都在旧代选好出口，新配置发布后才完成。
	tunnel.UpdateProfileProxies(8, cfg.Proxies, cfg.Providers)
	m := new(statistic.Manager)
	statistic.NewTCPTracker(&ledgerTCP{}, m, tcp, nil, 5, 7, true).Close()
	statistic.NewUDPTracker(ledgerUDP{}, m, udp, nil, 11, 13, true).Close()
	p := l.data.Current[sourceID(7, "sample")]
	if p == nil || p.Upload != 16 || p.Download != 20 || l.data.Current[sourceID(8, "sample")] != nil {
		t.Fatal(l.data)
	}
}

func TestLedgerAmbiguousMember(t *testing.T) {
	keepTunnel(t)
	ledgerFixture(t)
	cfg, err := config.Parse([]byte(`tun: {enable: false}
proxy-providers:
  sample:
    type: inline
    payload:
      - {name: first, type: socks5, server: 203.0.113.1, port: 1080}
      - {name: duplicate, type: direct}
  other:
    type: inline
    payload:
      - {name: duplicate, type: socks5, server: 203.0.113.2, port: 1080}
proxy-groups:
  - {name: active, type: select, use: [sample,other]}
`))
	if err != nil {
		t.Fatal(err)
	}
	bindLedgerProfile(cfg, 7)
	withCurrentConfig(t, cfg)
	tunnel.UpdateProfileProxies(7, cfg.Proxies, cfg.Providers)
	s, ok := adapterAs[*outboundgroup.Selector](lookupProxy("active"))
	if !ok || len(s.Proxies()) != 3 || s.Proxies()[1].Type() != C.Direct {
		t.Fatal("fixture")
	}
	r := ledgerStats(ledgerRequest{Profile: 7, Provider: "sample", Group: "active", Member: "duplicate"})
	if r.Ticket != "" || extensionSelector("active", "duplicate") != nil || s.SelectUnique("first", s.Proxies()[2]) || extensionSelect(selectionRequest{Group: "active", Member: "duplicate", Ticket: r.Ticket, Version: &r.Version})["status"] != "denied" || s.Now() != "first" {
		t.Fatal("ambiguous")
	}
}

type blockedLedgerConn struct {
	ledgerTCP
	started, release chan struct{}
}

func (c *blockedLedgerConn) Write(b []byte) (int, error) {
	close(c.started)
	<-c.release
	return len(b), nil
}

func TestLedgerShutdownDrain(t *testing.T) {
	for _, timeout := range []bool{false, true} {
		name := "complete"
		if timeout {
			name = "timeout"
		}
		t.Run(name, func(t *testing.T) {
			l, _ := ledgerFixture(t)
			c := &blockedLedgerConn{started: make(chan struct{}), release: make(chan struct{})}
			tcp := statistic.NewTCPTracker(c, new(statistic.Manager), &C.Metadata{LedgerProfile: 7}, nil, 1, 0, true)
			done := make(chan struct{})
			go func() { tcp.Write(make([]byte, 20)); close(done) }()
			<-c.started
			tcp.Close()
			detachLedger()
			if timeout {
				l.drain(time.Millisecond)
			}
			close(c.release)
			<-done
			if !timeout {
				l.drain(time.Second)
			}
			raw, err := os.ReadFile(l.path)
			var saved ledgerFile
			if err != nil || json.Unmarshal(raw, &saved) != nil || saved.Clean == timeout {
				t.Fatal(saved, err)
			}
			p := openLedger(l.path, l.now).period(sourceID(7, "sample"), 0)
			if timeout && p.Gap != "unclean_shutdown" || !timeout && (p.Upload != 21 || p.Gap != "") {
				t.Fatal(p)
			}
		})
	}
}

type progressError int

func (progressError) Error() string  { return "partial" }
func (n progressError) Written() int { return int(n) }

type bufferConn struct {
	ledgerTCP
	err error
}

func (c *bufferConn) WriteBuffer(b *buf.Buffer) error { b.Release(); return c.err }

func TestTrackerWriteBufferProgress(t *testing.T) {
	l, _ := ledgerFixture(t)
	c := &bufferConn{}
	tcp := statistic.NewTCPTracker(c, new(statistic.Manager), &C.Metadata{LedgerProfile: 7}, nil, 0, 0, true)
	defer tcp.Close()
	for _, tc := range []struct {
		err   error
		total int64
		gap   bool
	}{{progressError(0), 0, false}, {progressError(3), 3, false}, {errors.New("unknown"), 3, true}, {nil, 13, true}} {
		c.err = tc.err
		tcp.WriteBuffer(buf.As(make([]byte, 10)))
		p := l.period(sourceID(7, "sample"), 0)
		if tcp.UploadTotal.Load() != tc.total || p.Upload != tc.total || (p.Gap != "") != tc.gap {
			t.Fatal(p, tc)
		}
	}
}

func TestSubscriptionInfoProfileIsolation(t *testing.T) {
	db, err := bbolt.Open(filepath.Join(t.TempDir(), "cache"), 0600, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	cache := &cachefile.CacheFile{DB: db}
	keepTunnel(t)
	ledgerFixture(t)
	const first = "https://example.invalid/a"
	a := sourceID(7, "sample")
	key := cachefile.SubscriptionKey(a, first)
	if key == a || len(key) != 64 || key != cachefile.SubscriptionKey(a, "https://EXAMPLE.invalid:443/a#fragment") {
		t.Fatal("invalid key")
	}
	cache.SetSubscriptionInfo(a, "upload=99")
	cache.SetSubscriptionInfo(key, "upload=31")
	for _, tc := range []struct {
		name    string
		profile int64
		url     string
		want    int64
	}{
		{"same", 7, first, 31}, {"changedURL", 7, "https://example.invalid/b", 0},
		{"file", 7, "", 0}, {"otherProfile", 8, first, 0}, {"unknown", 0, first, 0},
		{"noHeader", 7, first, 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			spec := "type: file, path: ./sample.yaml"
			if tc.url != "" {
				spec = "type: http, url: " + tc.url
			}
			cfg, err := config.Parse([]byte("tun: {enable: false}\nproxy-providers:\n  sample: {" + spec + "}\n"))
			if err != nil {
				t.Fatal(err)
			}
			bindLedgerProfile(cfg, tc.profile)
			withCurrentConfig(t, cfg)
			tunnel.UpdateProfileProxies(tc.profile, cfg.Proxies, cfg.Providers)
			pd := cfg.Providers["sample"].(*provider.ProxySetProvider)
			if tc.name == "noHeader" {
				pd.RecordSubscription(cache, "")
			}
			pd.RestoreSubscription(cache)
			r := ledgerStats(ledgerRequest{Profile: tc.profile, Provider: "sample"})
			if !r.Complete || r.Remote["upload"] != tc.want || tc.want == 0 && (r.Remote != nil || pd.GetSubscriptionInfo() != nil) {
				t.Fatal(r)
			}
		})
	}
}

func TestLedgerPrepareShutdownPending(t *testing.T) {
	for _, mode := range []string{"joined", "timeout", "failedStop", "failedWrite", "aborted"} {
		t.Run(mode, func(t *testing.T) {
			l, _ := ledgerFixture(t)
			preserveShutdownState(t)
			shutdownResult = nil
			trafficStopping.Store(false)
			m := new(statistic.Manager)
			p, ok := statistic.BeginPendingTraffic(7, "sample", false)
			if !ok || p == nil {
				t.Fatal("not reserved")
			}
			p.Written(19)
			oldPath := l.path
			if mode == "failedWrite" {
				l.path = filepath.Dir(oldPath)
			}
			stopped := make(chan struct{})
			receipt := make(chan shutdownReceipt, 1)
			timeout := time.Second
			if mode == "timeout" {
				timeout = 10 * time.Millisecond
			}
			go func() {
				configMu.Lock()
				defer configMu.Unlock()
				receipt <- prepareShutdownLocked(func() error {
					if activeLedger.Load() != l {
						panic("detached before stopping listeners")
					}
					close(stopped)
					if mode == "failedStop" {
						return errors.New("stop")
					}
					return nil
				}, timeout)
			}()
			<-stopped
			<-l.stop
			late := statistic.NewUDPTracker(ledgerUDP{}, m, &C.Metadata{LedgerProfile: 7}, nil, 0, 0, true)
			if late.Admitted() {
				t.Fatal("late UDP admitted")
			}
			late.Close()
			if _, allowed := statistic.BeginPendingTraffic(7, "sample", false); allowed {
				t.Fatal("accepted during shutdown")
			}
			if mode != "timeout" {
				select {
				case <-receipt:
					t.Fatal("early receipt")
				default:
				}
				if mode != "aborted" {
					tcp := statistic.NewTCPTracker(&ledgerTCP{}, m, &C.Metadata{LedgerProfile: 7}, nil, 19, 0, true, p)
					tcp.Close()
				}
				p.End()
			}
			result := <-receipt
			p.End()
			clean := mode == "joined" || mode == "aborted"
			if result.Clean != clean || handlePrepareShutdown() != result {
				t.Fatal(result)
			}
			raw, err := os.ReadFile(oldPath)
			var saved ledgerFile
			if err != nil || json.Unmarshal(raw, &saved) != nil || saved.Clean != clean {
				t.Fatal(saved, err)
			}
			if clean && saved.Current[sourceID(7, "sample")].Upload != 19 {
				t.Fatal(saved)
			}
		})
	}
}

func TestLedgerShutdownClosesTunnelListeners(t *testing.T) {
	preserveShutdownState(t)
	ledgerFixture(t)
	t.Cleanup(func() { listener.PatchTunnel(nil, tunnel.Tunnel) })
	listener.PatchTunnel([]LC.Tunnel{{
		Network: []string{"tcp", "udp"}, Address: "127.0.0.1:0", Target: "127.0.0.1:0",
	}}, tunnel.Tunnel)
	tcp, udp := listener.TunnelAddresses()
	if len(tcp) != 1 || len(udp) != 1 || tcp[0] == "127.0.0.1:0" || udp[0] == "127.0.0.1:0" {
		t.Fatalf("missing listeners: %v %v", tcp, udp)
	}
	if !handlePrepareShutdown().Clean {
		t.Fatal("shutdown did not complete")
	}
	if leftTCP, leftUDP := listener.TunnelAddresses(); len(leftTCP)+len(leftUDP) != 0 {
		t.Fatal("listener maps not empty")
	}
	if c, err := net.DialTimeout("tcp4", tcp[0], time.Second); err == nil {
		c.Close()
		t.Fatal("TCP still accepting")
	}
	l, err := net.Listen("tcp4", tcp[0])
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	// UDP Dial 不握手，重新独占同一端口才能验证原套接字已释放。
	pc, err := net.ListenPacket("udp4", udp[0])
	if err != nil {
		t.Fatal(err)
	}
	defer pc.Close()
}

func TestLedgerManualSelectionRejectsStaleProfile(t *testing.T) {
	keepTunnel(t)
	g := selectorGroup(t, "G", "a", "b")
	withCurrentConfig(t, &config.Config{LedgerProfile: 2})
	tunnel.UpdateProfileProxies(2, map[string]C.Proxy{"G": g}, nil)
	var req ChangeProxyParams
	if err := json.Unmarshal([]byte(`{"expectedProfileId":1,"group-name":"G","proxy-name":"b"}`), &req); err != nil {
		t.Fatal(err)
	}
	if r := handleChangeProxy(&req); r.Message != "stale profile" || r.Changed || groupNow(t, g) != "a" {
		t.Fatal(r)
	}
	*req.ExpectedProfileID = 2
	if r := handleChangeProxy(&req); !r.Changed || groupNow(t, g) != "b" {
		t.Fatal(r)
	}
}

func TestLedgerManualSelectionConfigBusy(t *testing.T) {
	keepTunnel(t)
	g := selectorGroup(t, "G", "a", "b")
	id := int64(2)
	withCurrentConfig(t, &config.Config{LedgerProfile: id})
	tunnel.UpdateProfileProxies(id, map[string]C.Proxy{"G": g}, nil)
	configMu.Lock()
	defer configMu.Unlock()
	r := handleChangeProxy(&ChangeProxyParams{ExpectedProfileID: &id, GroupName: "G", ProxyName: "b"})
	if r.Message != "config busy" || r.Changed || groupNow(t, g) != "a" {
		t.Fatal(r)
	}
}
