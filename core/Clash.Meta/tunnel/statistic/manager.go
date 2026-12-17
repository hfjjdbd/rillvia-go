package statistic

import (
	"os"
	"sync"
	"time"

	"github.com/metacubex/mihomo/common/atomic"
	"github.com/metacubex/mihomo/common/xsync"
	"github.com/metacubex/mihomo/component/memory"
)

var DefaultManager *Manager

func init() {
	DefaultManager = &Manager{
		uploadTemp:    atomic.NewInt64(0),
		downloadTemp:  atomic.NewInt64(0),
		uploadBlip:    atomic.NewInt64(0),
		downloadBlip:  atomic.NewInt64(0),
		uploadTotal:   atomic.NewInt64(0),
		downloadTotal: atomic.NewInt64(0),
		pid:           int32(os.Getpid()),
	}

	go DefaultManager.handle()
}

type Manager struct {
	connections        xsync.Map[string, Tracker]
	uploadTemp         atomic.Int64
	downloadTemp       atomic.Int64
	uploadBlip         atomic.Int64
	downloadBlip       atomic.Int64
	uploadTotal        atomic.Int64
	downloadTotal      atomic.Int64
	proxyUploadTemp    atomic.Int64
	proxyDownloadTemp  atomic.Int64
	proxyUploadBlip    atomic.Int64
	proxyDownloadBlip  atomic.Int64
	proxyUploadTotal   atomic.Int64
	proxyDownloadTotal atomic.Int64
	pid                int32
	memory             uint64
}

// OpenTraffic binds only the outbound leaf and classification at Join.
// The cursor stays with the tracker after Leave for racing I/O completions.
type TrafficBinding struct {
	Emit    func(up, down int64)
	Gap     func()
	Release func()
}

var OpenTraffic func(profile int64, provider string, direct, internal bool) *TrafficBinding

// 首包与正式游标共享一次登记，交接时计数不会短暂归零。
type PendingTraffic struct {
	binding *TrafficBinding
	written int64
}

var TrafficStopping func() bool

func BeginPendingTraffic(profile int64, provider string, direct bool) (*PendingTraffic, bool) {
	if OpenTraffic == nil {
		return nil, true
	}
	binding := OpenTraffic(profile, provider, direct, false)
	if binding == nil {
		return nil, TrafficStopping == nil || !TrafficStopping()
	}
	return &PendingTraffic{binding: binding}, true
}

func (p *PendingTraffic) Written(n int) {
	if p != nil {
		p.written = int64(n)
	}
}

// 异常、重试或未 Join 就返回时单独结算已经写出的字节。
func (p *PendingTraffic) End() {
	if p == nil || p.binding == nil {
		return
	}
	if p.written > 0 {
		p.binding.Emit(p.written, 0)
	}
	p.binding.Release()
	p.binding = nil
}

type trafficCursor struct {
	sync.Mutex
	up, down int64
	*TrafficBinding
	pending                 int
	closed, relay, released bool
}

// Close 可与读写并发。解包后的计数回调由整个双向 Relay 持有。
func (c *trafficCursor) begin(relay bool) {
	if c == nil {
		return
	}
	c.Lock()
	if relay {
		c.relay = true
	} else {
		c.pending++
	}
	c.Unlock()
}
func (c *trafficCursor) finish(close, relay bool) {
	if c == nil {
		return
	}
	c.Lock()
	switch {
	case close:
		c.closed = true
	case relay:
		c.relay = false
	default:
		c.pending--
	}
	if c.closed && !c.relay && c.pending == 0 && !c.released {
		c.released = true
		c.Release()
	}
	c.Unlock()
}

// 停止接入后，只有已经取得登记的拨号可以进入转发。
func (i *TrackerInfo) Admitted() bool {
	return i.cursor != nil || TrafficStopping == nil || !TrafficStopping()
}
func (i *TrackerInfo) RelayFinished() { i.cursor.finish(false, true) }

func (i *TrackerInfo) settle() {
	c := i.cursor
	if c == nil {
		return
	}
	c.Lock()
	up, down := i.UploadTotal.Load(), i.DownloadTotal.Load()
	if up < c.up {
		up = c.up
	}
	if down < c.down {
		down = c.down
	}
	if up != c.up || down != c.down {
		c.Emit(up-c.up, down-c.down)
		c.up, c.down = up, down
	}
	c.Unlock()
}

func (m *Manager) Join(c Tracker, pending ...*PendingTraffic) {
	if OpenTraffic != nil {
		var direct, internal bool
		switch t := c.(type) {
		case *tcpTracker:
			direct, internal = t.direct, !t.pushToManager
		case *udpTracker:
			direct, internal = t.direct, !t.pushToManager
		}
		i := c.Info()
		var profile int64
		if i.Metadata != nil {
			profile = i.Metadata.LedgerProfile
		}
		var binding *TrafficBinding
		if len(pending) > 0 && pending[0] != nil {
			binding = pending[0].binding
			pending[0].binding = nil
		} else {
			binding = OpenTraffic(profile, i.ProviderChain.Last(), direct, internal)
		}
		if binding != nil {
			i.cursor = &trafficCursor{TrafficBinding: binding}
			i.settle()
		}
	}
	if DefaultRequestNotify != nil {
		DefaultRequestNotify(c)
	}
	m.connections.Store(c.ID(), c)
}

func (m *Manager) Leave(c Tracker) {
	c.Info().settle()
	c.Info().cursor.finish(true, false)
	m.connections.Delete(c.ID())
}

func (m *Manager) Get(id string) (c Tracker) {
	if value, ok := m.connections.Load(id); ok {
		c = value
	}
	return
}

func (m *Manager) Range(f func(c Tracker) bool) {
	m.connections.Range(func(key string, value Tracker) bool {
		return f(value)
	})
}

func (m *Manager) PushUploaded(direct bool, size int64) {
	if !direct {
		m.proxyUploadTemp.Add(size)
		m.proxyUploadTotal.Add(size)
	}
	m.uploadTemp.Add(size)
	m.uploadTotal.Add(size)
}

func (m *Manager) PushDownloaded(direct bool, size int64) {
	if !direct {
		m.proxyDownloadTemp.Add(size)
		m.proxyDownloadTotal.Add(size)
	}
	m.downloadTemp.Add(size)
	m.downloadTotal.Add(size)
}

func (m *Manager) Now() (up int64, down int64) {
	return m.uploadBlip.Load(), m.downloadBlip.Load()
}

func (m *Manager) Total() (up, down int64) {
	return m.uploadTotal.Load(), m.downloadTotal.Load()
}

func (m *Manager) Memory() uint64 {
	m.updateMemory()
	return m.memory
}

func (m *Manager) Snapshot() *Snapshot {
	var connections []*TrackerInfo
	m.Range(func(c Tracker) bool {
		connections = append(connections, c.Info())
		return true
	})
	return &Snapshot{
		UploadTotal:   m.uploadTotal.Load(),
		DownloadTotal: m.downloadTotal.Load(),
		Connections:   connections,
		Memory:        m.memory,
	}
}

func (m *Manager) updateMemory() {
	stat, err := memory.GetMemoryInfo(m.pid)
	if err != nil {
		return
	}
	m.memory = stat.RSS
}

func (m *Manager) ResetStatistic() {
	m.uploadTemp.Store(0)
	m.uploadBlip.Store(0)
	m.uploadTotal.Store(0)
	m.downloadTemp.Store(0)
	m.downloadBlip.Store(0)
	m.downloadTotal.Store(0)

	m.proxyUploadTemp.Store(0)
	m.proxyUploadBlip.Store(0)
	m.proxyUploadTotal.Store(0)
	m.proxyDownloadTemp.Store(0)
	m.proxyDownloadBlip.Store(0)
	m.proxyDownloadTotal.Store(0)

}

func (m *Manager) handle() {
	ticker := time.NewTicker(time.Second)

	for range ticker.C {
		m.Range(func(c Tracker) bool { c.Info().settle(); return true })
		m.uploadBlip.Store(m.uploadTemp.Swap(0))
		m.downloadBlip.Store(m.downloadTemp.Swap(0))
		m.proxyUploadBlip.Store(m.proxyUploadTemp.Swap(0))
		m.proxyDownloadBlip.Store(m.proxyDownloadTemp.Swap(0))
	}
}

type Snapshot struct {
	DownloadTotal int64          `json:"downloadTotal"`
	UploadTotal   int64          `json:"uploadTotal"`
	Connections   []*TrackerInfo `json:"connections"`
	Memory        uint64         `json:"memory"`
}
