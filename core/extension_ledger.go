package core

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"maps"
	"os"
	"path/filepath"
	"sync"
	"sync/atomic"
	"time"

	"github.com/metacubex/mihomo/adapter/provider"
	"github.com/metacubex/mihomo/config"
	"github.com/metacubex/mihomo/tunnel"
	"github.com/metacubex/mihomo/tunnel/statistic"
)

type ledgerPeriod struct {
	Start    int64  `json:"periodStart"`
	End      int64  `json:"periodEnd"`
	Day      int    `json:"resetDay"`
	Upload   int64  `json:"upload"`
	Download int64  `json:"download"`
	Gap      string `json:"gapReason,omitempty"`
	Instance string `json:"coreInstanceId"`
	Seq      uint64 `json:"seq"`
}

type ledgerFile struct {
	Clean   bool
	LastGap int64
	Current map[string]*ledgerPeriod
	History map[string]ledgerPeriod
}

type trafficLedger struct {
	mu, disk         sync.Mutex
	data             ledgerFile
	path, instance   string
	dirty, failed    bool
	now              func() time.Time
	stop, drained    chan struct{}
	stopping, frozen bool
	cursors          int
}

var activeLedger atomic.Pointer[trafficLedger]
var trafficStopping atomic.Bool

func bindLedgerProfile(cfg *config.Config, profile int64) {
	cfg.LedgerProfile = profile
	for name, pd := range cfg.Providers {
		if v, ok := pd.(*provider.ProxySetProvider); ok && profile != 0 {
			v.BindSubscriptionKey(sourceID(profile, name))
		}
	}
}

func sourceID(profile int64, name string) string {
	return fmt.Sprintf("%x", sha256.Sum256([]byte(fmt.Sprintf("%d:%s", profile, name))))
}

func init() {
	statistic.TrafficStopping = trafficStopping.Load
	statistic.OpenTraffic = func(profile int64, name string, direct, internal bool) *statistic.TrafficBinding {
		l := activeLedger.Load()
		if l == nil {
			return nil
		}
		id := "unknown"
		switch {
		case internal:
			id = "internal_probe"
		case direct:
			id = "direct"
		case name != "":
			id = sourceID(profile, name)
		}
		l.mu.Lock()
		defer l.mu.Unlock()
		if l.stopping {
			return nil
		}
		l.cursors++
		return &statistic.TrafficBinding{
			Emit: func(up, down int64) { l.add(id, up, down) },
			Gap: func() {
				l.mu.Lock()
				defer l.mu.Unlock()
				if !l.frozen {
					l.period(id, 0).Gap = "write_uncertain"
					l.dirty = true
				}
			},
			Release: func() {
				l.mu.Lock()
				defer l.mu.Unlock()
				l.cursors--
				if l.cursors == 0 && l.stopping {
					close(l.drained)
				}
			},
		}
	}
}

func startLedger(home string) {
	path := filepath.Join(home, "traffic-ledger", "monthly.json")
	if l := activeLedger.Load(); l != nil && l.path == path {
		return
	}
	stopLedger()
	if home == "" {
		return
	}
	l := openLedger(path, time.Now)
	if l == nil {
		return
	} // 损坏的账本留在原处，禁止自动切换。
	activeLedger.Store(l)
	go func() {
		ticker := time.NewTicker(3 * time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-ticker.C:
				l.flush(false)
			case <-l.stop:
				return
			}
		}
	}()
}

func detachLedger() *trafficLedger {
	l := activeLedger.Swap(nil)
	if l != nil {
		l.mu.Lock()
		l.stopping = true
		close(l.stop)
		if l.cursors == 0 {
			close(l.drained)
		}
		l.mu.Unlock()
	}
	return l
}
func (l *trafficLedger) drain(timeout time.Duration) bool { return l.finishDrain(timeout, true) }
func (l *trafficLedger) finishDrain(timeout time.Duration, listenersStopped bool) bool {
	if l == nil {
		return false
	}
	clean := false
	select {
	case <-l.drained:
		clean = true
	case <-time.After(timeout):
	}
	l.mu.Lock()
	l.frozen = true
	l.dirty = true
	l.mu.Unlock()
	l.flush(clean && listenersStopped)
	l.mu.Lock()
	defer l.mu.Unlock()
	return clean && listenersStopped && !l.failed && l.data.Clean
}

// 更换主目录不代表已停止接入，不在这里签发干净退出。
func stopLedger() { detachLedger().finishDrain(time.Second, false) }

func openLedger(path string, clock func() time.Time) *trafficLedger {
	l := &trafficLedger{path: path, now: clock, instance: rand.Text(), stop: make(chan struct{}), drained: make(chan struct{}), dirty: true}
	l.data = ledgerFile{Clean: true, Current: map[string]*ledgerPeriod{}, History: map[string]ledgerPeriod{}}
	raw, err := os.ReadFile(path)
	if err == nil {
		if json.Unmarshal(raw, &l.data) != nil || l.data.Current == nil || l.data.History == nil {
			return nil
		}
		if !l.data.Clean {
			// 首个写盘窗口内新增的来源可能还没有记录，保守标记本期。
			l.data.LastGap = clock().UnixMilli()
		}
		for _, p := range l.data.Current {
			if p == nil || p.Day < 1 || p.Day > 28 || p.End <= p.Start || p.Upload < 0 || p.Download < 0 {
				return nil
			}
			if !l.data.Clean {
				p.Gap = "unclean_shutdown"
			}
		}
	} else if !os.IsNotExist(err) {
		return nil
	}
	l.flush(false)
	return l
}

func periodAt(t time.Time, day int) ledgerPeriod {
	start := time.Date(t.Year(), t.Month(), day, 0, 0, 0, 0, t.Location())
	if t.Before(start) {
		start = start.AddDate(0, -1, 0)
	}
	return ledgerPeriod{Day: day, Start: start.UnixMilli(), End: start.AddDate(0, 1, 0).UnixMilli()}
}

// 只前进。改日时沿用本期起点、累计和缺口，仅改变下一次截断。
func (l *trafficLedger) period(id string, day int) *ledgerPeriod {
	now := l.now()
	p := l.data.Current[id]
	if p == nil {
		v := periodAt(now, max(day, 1))
		p = &v
		l.data.Current[id] = p
		l.dirty = true
	} else if now.UnixMilli() >= p.End {
		l.data.History[fmt.Sprintf("%s/%d", id, p.Start)] = *p
		*p = periodAt(now, p.Day)
		l.dirty = true
	}
	if l.data.LastGap != 0 && p.Start <= l.data.LastGap && l.data.LastGap < p.End {
		p.Gap = "unclean_shutdown"
	}
	if day != 0 && p.Day != day {
		p.Day = day
		p.End = periodAt(time.UnixMilli(max(now.UnixMilli(), p.Start)).In(now.Location()), day).End
		l.dirty = true
	}
	return p
}

func (l *trafficLedger) add(id string, up, down int64) {
	l.mu.Lock()
	if l.frozen {
		l.mu.Unlock()
		return
	}
	p := l.period(id, 0)
	p.Upload += up
	p.Download += down
	if p.Instance != l.instance {
		p.Instance = l.instance
		p.Seq = 0
	}
	p.Seq++
	l.dirty = true
	l.mu.Unlock()
}

// 每个 (sourceId, periodStart) 的累计和 (instance, seq) 水位同事务替换。
// 重试相同快照不会再次累加。磁盘写入不持有记账锁。
func (l *trafficLedger) flush(clean bool) {
	l.disk.Lock()
	defer l.disk.Unlock()
	l.mu.Lock()
	if !l.dirty && (!clean || l.data.Clean) {
		l.mu.Unlock()
		return
	}
	snapshot := l.data
	snapshot.Clean = clean
	snapshot.Current = make(map[string]*ledgerPeriod, len(l.data.Current))
	for k, v := range l.data.Current {
		copy := *v
		snapshot.Current[k] = &copy
	}
	snapshot.History = maps.Clone(l.data.History)
	l.dirty = false
	l.mu.Unlock()
	raw, err := json.Marshal(snapshot)
	if err == nil {
		err = writeLedger(l.path, raw)
	}
	l.mu.Lock()
	if err == nil {
		l.data.Clean = clean
	}
	l.failed = err != nil
	l.dirty = l.dirty || l.failed
	l.mu.Unlock()
}

func writeLedger(path string, raw []byte) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0700); err != nil {
		return err
	}
	f, err := os.CreateTemp(dir, ".monthly-*")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	if _, err = f.Write(raw); err == nil {
		err = f.Sync()
	}
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	return os.Rename(f.Name(), path)
}

type ledgerRequest struct {
	Profile  int64  `json:"profileId"`
	Provider string `json:"providerName"`
	Day      int    `json:"resetDay"`
	Group    string `json:"groupName"`
	Member   string `json:"memberName"`
}

type ledgerResult struct {
	ledgerPeriod
	Complete bool             `json:"complete"`
	Remote   map[string]int64 `json:"remote,omitempty"`
	Version  uint64           `json:"routeVersion"`
	Selected string           `json:"selected,omitempty"`
	Ticket   string           `json:"ticket,omitempty"`
}

func ledgerDay(r ledgerRequest) ledgerResult {
	if r.Day < 1 || r.Day > 28 {
		return ledgerResult{}
	}
	return readLedger(r)
}

func ledgerStats(r ledgerRequest) ledgerResult {
	r.Day = 0
	return readLedger(r)
}

func readLedger(r ledgerRequest) ledgerResult {
	configMu.Lock()
	defer configMu.Unlock()
	l := activeLedger.Load()
	pd := tunnel.ProvidersSnapshot()[r.Provider]
	if l == nil || r.Provider == "" || pd == nil || currentConfig == nil || r.Profile != currentConfig.LedgerProfile {
		return ledgerResult{ledgerPeriod: ledgerPeriod{Gap: "unavailable"}}
	}
	id := sourceID(r.Profile, r.Provider)
	l.mu.Lock()
	result := ledgerResult{ledgerPeriod: *l.period(id, r.Day)}
	if l.failed {
		result.Gap = "storage_error"
	}
	l.mu.Unlock()
	result.Complete = result.Gap == ""
	if v, ok := pd.(interface {
		SubscriptionFor(string) *provider.SubscriptionInfo
	}); ok {
		if h := v.SubscriptionFor(id); h != nil {
			result.Remote = map[string]int64{"upload": h.Upload, "download": h.Download, "total": h.Total, "expire": h.Expire}
		}
	}
	if r.Day != 0 {
		l.flush(false)
		l.mu.Lock()
		if l.failed {
			result.Gap = "storage_error"
			result.Complete = false
		}
		l.mu.Unlock()
	}
	if result.Complete && r.Group != "" && r.Day == 0 {
		issueSelection(r, id, &result)
	}
	return result
}
