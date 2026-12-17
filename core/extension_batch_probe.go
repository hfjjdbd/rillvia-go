package core

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"regexp"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/tunnel"
)

type batchCommand struct {
	Op, JobRef   string
	External     bool
	Targets      []extensionTarget
	Services     []string
	Quality      bool
	Rounds       int
	Concurrency  *int
	NetworkEpoch *uint64
	Since        int
}

// 即使其他宿主调用 IPC，也不默许 URL、凭据或自定义请求字段。
func (r *batchCommand) UnmarshalJSON(data []byte) error {
	type wire batchCommand
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.DisallowUnknownFields()
	if decoder.Decode((*wire)(r)) != nil {
		return errors.New("invalid batch command")
	}
	return nil
}

type batchService struct {
	ID     string `json:"serviceId"`
	Status string `json:"status"`
	Reason string `json:"reasonCode"`
	Region string `json:"region,omitempty"`
}
type batchRow struct {
	Ref      string         `json:"nodeRef"`
	OK       bool           `json:"ok"`
	Stable   bool           `json:"stable"`
	Country  string         `json:"countryCode"`
	Region   string         `json:"region"`
	City     string         `json:"city"`
	Connect  int64          `json:"connect204Ms"`
	Geo      int64          `json:"geoMs"`
	TLS      int64          `json:"tlsMs"`
	Reason   string         `json:"reasonCode"`
	Quality  batchQuality   `json:"quality"`
	Services []batchService `json:"services"`
}
type batchFrame struct {
	ID        string     `json:"jobRef"`
	Seq       int        `json:"seq"`
	Epoch     uint64     `json:"networkEpoch"`
	State     string     `json:"state"`
	Total     int        `json:"total"`
	Completed int        `json:"completed"`
	Passed    int        `json:"passed"`
	Failed    int        `json:"failed"`
	Unstable  int        `json:"unstable"`
	Rows      []batchRow `json:"rows"`
}
type batchJob struct {
	mu              sync.Mutex
	req             batchCommand
	frame           batchFrame
	done            map[string]bool
	pins            map[string]C.Proxy
	valid           func() bool
	call            func(context.Context, probeRequest) *ProbeResult
	ctx             context.Context
	stop            context.CancelFunc
	drain           context.CancelFunc
	pausing         bool
	requests, bytes atomic.Int64
	quality         qualityCache
	services        sync.Map
}
type serviceKey struct{ job, node, service string }
type batchContextKey struct{}
type batchLane struct {
	job    *batchJob
	target extensionTarget
}

var batchJobs sync.Map

// 跨扩展也只占四个后台名额。每个 worker 内串行执行所有子请求。
var backgroundSlots = egressSlots
var anonymousNode = regexp.MustCompile("^node_[a-f0-9]{32}$")
var countryPattern = regexp.MustCompile("^[A-Z]{2}$")

func batchChecker(id string) (serviceChecker, bool) {
	name := id
	switch id {
	case "disney":
		name = "disney-plus"
	case "prime_video":
		name = "prime-video"
	case "google", "github", "youtube", "chatgpt", "claude", "gemini", "netflix", "spotify", "tiktok", "discord", "bilibili":
	default:
		return serviceChecker{}, false
	}
	for _, c := range serviceCheckers {
		if c.name == name {
			return c, true
		}
	}
	return serviceChecker{}, false
}

func newBatchJob(r batchCommand) (*batchJob, error) {
	invalid := errors.New("invalid batch or stale generation")
	epoch, _ := routeStamp()
	if len(r.Targets) == 0 || len(r.Targets) > 4096 || r.Rounds < 1 || r.Rounds > 3 || r.NetworkEpoch != nil && *r.NetworkEpoch != epoch {
		return nil, invalid
	}
	seen := map[string]bool{}
	for _, id := range r.Services {
		if _, ok := batchChecker(id); !ok || seen[id] {
			return nil, invalid
		}
		seen[id] = true
	}
	providers := tunnel.ProvidersSnapshot()
	inline := tunnel.InlineProxiesSnapshot()
	versions := map[string]uint32{}
	sources := map[string]extensionSource{}
	pins := map[string]C.Proxy{}
	for _, t := range r.Targets {
		if !anonymousNode.MatchString(t.Ref) || pins[t.Ref] != nil || (t.Provider != "") != r.External {
			return nil, invalid
		}
		if t.Provider == "" {
			pins[t.Ref] = inline[t.Name]
		} else {
			pd := providers[t.Provider]
			if pd == nil {
				return nil, invalid
			}
			src, ok := sources[t.Provider]
			if !ok {
				versions[t.Provider] = pd.Version()
				src = snapshotSource(pd)
				sources[t.Provider] = src
			}
			if src.generation == "" || src.generation != t.Generation {
				return nil, invalid
			}
			pins[t.Ref] = src.pinned[t.Name]
		}
		if !extensionProxy(pins[t.Ref]) {
			return nil, invalid
		}
	}
	valid := func() bool {
		now, _ := routeStamp()
		if now != epoch {
			return false
		}
		current := tunnel.ProvidersSnapshot()
		for name, v := range versions {
			if current[name] != providers[name] || current[name].Version() != v {
				return false
			}
		}
		return true
	}
	if !valid() {
		return nil, invalid
	}
	ctx, stop := context.WithTimeout(context.Background(), 45*time.Minute)
	return &batchJob{
		req: r, ctx: ctx, stop: stop, pins: pins, valid: valid,
		call: runProbe, done: map[string]bool{},
		frame: batchFrame{ID: r.JobRef, Epoch: epoch, Total: len(r.Targets), State: "queued"},
	}, nil
}

func extensionBatch(r batchCommand) (batchFrame, error) {
	var empty batchFrame
	if r.JobRef == "" || len(r.JobRef) > 96 {
		return empty, errors.New("invalid jobRef")
	}
	if r.Op == "start" {
		j, err := newBatchJob(r)
		if err != nil {
			return empty, err
		}
		if _, found := batchJobs.LoadOrStore(r.JobRef, j); found {
			j.stop()
			return empty, errors.New("duplicate jobRef")
		}
		context.AfterFunc(j.ctx, func() {
			batchJobs.CompareAndDelete(r.JobRef, j)
		})
	}
	v, ok := batchJobs.Load(r.JobRef)
	if !ok {
		return empty, &MethodError{Code: "job_expired", Message: "job expired"}
	}
	j := v.(*batchJob)
	j.mu.Lock()
	defer j.mu.Unlock()
	if j.ctx.Err() != nil && r.Op != "cancel" {
		return empty, &MethodError{Code: "job_expired", Message: "job expired"}
	}
	switch r.Op {
	case "start", "resume":
		expected := "queued"
		if r.Op == "resume" {
			expected = "paused"
		}
		if j.frame.State != expected || !j.valid() || j.ctx.Err() != nil {
			return empty, errors.New("stale batch")
		}
		j.pausing = false
		ctx, drain := context.WithCancel(j.ctx)
		j.drain = drain
		j.emit("scanning", nil)
		go j.execute(ctx)
	case "pause":
		if !j.pausing && (j.frame.State == "scanning" || j.frame.State == "verifying") {
			j.pausing = true
			time.AfterFunc(3*time.Second, j.drain)
		}
	case "cancel":
		j.stop()
		j.frame.State = "cancelled"
		j.frame.Seq++
		j.frame.Rows = nil
		batchJobs.CompareAndDelete(r.JobRef, j)
	case "snapshot":
		if !j.valid() || j.ctx.Err() != nil {
			j.stop()
			j.frame.State = "failed"
			j.frame.Seq++
		}
	default:
		return empty, errors.New("invalid batch op")
	}
	f := j.frame
	if r.Op == "snapshot" && r.Since == f.Seq {
		f.Rows = nil
	} else {
		f.Rows = append([]batchRow{}, f.Rows...)
	}
	return f, nil
}

// 持锁更新快照，事件只携带增量。漏序由宿主重新拉取完整快照。
func (j *batchJob) emit(state string, rows []batchRow) {
	j.frame.Seq++
	j.frame.State = state
	j.frame.Rows = append(j.frame.Rows, rows...)
	f := j.frame
	f.Rows = rows
	sendMessage(ExtensionProgressMessage, f)
}

func (j *batchJob) execute(ctx context.Context) {
	for start := 0; start < len(j.req.Targets); start += 256 {
		page := j.req.Targets[start:min(start+256, len(j.req.Targets))]
		var wg sync.WaitGroup
		next := 0
		for range min(len(page), boundedEgress(j.req.Concurrency, 2, 1, 4)) {
			wg.Go(func() {
				defer func() {
					if recover() != nil {
						j.stop()
					}
				}()
				for {
					select {
					case backgroundSlots <- struct{}{}:
					case <-ctx.Done():
						return
					}
					more := func() bool {
						defer func() { <-backgroundSlots }()
						j.mu.Lock()
						for next < len(page) && j.done[page[next].Ref] {
							next++
						}
						if next == len(page) || j.pausing || ctx.Err() != nil {
							j.mu.Unlock()
							return false
						}
						t := page[next]
						next++
						j.mu.Unlock()
						lane := &batchLane{j, t}
						row := lane.scan(context.WithValue(ctx, batchContextKey{}, lane))
						j.mu.Lock()
						defer j.mu.Unlock()
						if ctx.Err() != nil || !j.valid() {
							if ctx.Err() == nil {
								j.stop()
							}
							return false
						}
						j.done[t.Ref] = true
						j.frame.Completed++
						if !row.OK {
							j.frame.Failed++
						} else if !row.Stable {
							j.frame.Unstable++
						} else {
							j.frame.Passed++
						}
						j.emit("scanning", []batchRow{row})
						return true
					}()
					if !more {
						return
					}
				}
			})
		}
		wg.Wait()
		j.mu.Lock()
		halt := j.pausing || ctx.Err() != nil
		j.mu.Unlock()
		if halt {
			break
		}
	}
	j.mu.Lock()
	defer j.mu.Unlock()
	j.drain()
	if j.frame.State == "cancelled" {
		return
	}
	switch {
	case j.ctx.Err() != nil || !j.valid():
		j.emit("failed", nil)
	case j.frame.Completed == j.frame.Total:
		j.emit("completed", nil)
	case j.pausing:
		j.emit("paused", nil)
	default:
		j.emit("failed", nil)
	}
}

func (l *batchLane) send(ctx context.Context, r probeRequest) *ProbeResult {
	j := l.job
	if ctx.Err() != nil {
		return nil
	}
	if !strings.HasPrefix(r.url, "https://") || !j.valid() || j.requests.Add(1) > 60000 {
		j.stop()
		return nil
	}
	r.noRedirect = true
	r.pinned = j.pins[l.target.Ref]
	r.proxyName = l.target.Name
	if r.pinned == nil || (l.target.Provider == "" && tunnel.InlineProxiesSnapshot()[l.target.Name] != r.pinned) {
		j.stop()
		return nil
	}
	// 预留最大响应预算，读完退回未用部分。
	const limit = 512 << 20
	reserve := r.maxBody + int64(len(r.body))
	if j.bytes.Add(reserve) > limit {
		j.stop()
		return nil
	}
	result := j.call(ctx, r)
	if result != nil {
		j.bytes.Add(int64(len(result.Body)) - r.maxBody)
	}
	if !j.valid() {
		j.stop()
		return nil
	}
	return result
}

func (l *batchLane) get(ctx context.Context, url string) *ProbeResult {
	return l.send(ctx, probeRequest{url: url, timeout: 6 * time.Second, maxBody: 64 << 10, headers: map[string]string{"User-Agent": browserUserAgent}})
}

func (l *batchLane) scan(ctx context.Context) batchRow {
	j := l.job
	row := batchRow{Ref: l.target.Ref, Reason: "not_204", Services: []batchService{}, Quality: unknownQuality()}
	previous := map[[3]string]bool{}
	var exit string
	for i := 1; i <= j.req.Rounds; i++ {
		last := i == j.req.Rounds
		res := l.get(ctx, "https://www.gstatic.com/generate_204")
		if res == nil || res.Error != "" || res.StatusCode != 204 {
			if i == 1 || last {
				row.Reason = "not_204"
				return row
			}
			continue
		}
		row.Connect = res.Delay
		row.TLS = res.tlsMs
		geo := l.get(ctx, "https://get.geojs.io/v1/ip/geo.json")
		if geo == nil || geo.Error != "" || geo.StatusCode != 200 {
			row.Reason = "geo_failed"
			continue
		}
		g, ok := parseEgress(geo.Body, geo.Delay)
		if !ok {
			row.Reason = "geo_failed"
			continue
		}
		trace := l.get(ctx, "https://www.cloudflare.com/cdn-cgi/trace")
		if trace == nil || trace.StatusCode != 200 || trace.Error != "" || traceValue(trace.Body, "loc") != g.Code {
			row.Reason = "trace_mismatch"
			continue
		}
		key := [3]string{g.Code, g.Region, g.City}
		if !last {
			previous[key] = true
			continue
		}
		row.Geo = g.Latency
		row.Country = g.Code
		row.Region = g.Region
		row.City = g.City
		exit = g.IP
		row.OK = true
		row.Stable = i == 1 || previous[key]
		row.Reason = "ok"
		if !row.Stable {
			row.Reason = "unstable"
		}
	}
	if !row.OK {
		return row
	}
	if j.req.Quality || len(j.req.Services) > 0 {
		j.mu.Lock()
		if ctx.Err() == nil {
			j.emit("verifying", nil)
		}
		j.mu.Unlock()
	}
	if j.req.Quality {
		row.Quality = j.quality.lookup(ctx, l, exit)
	}
	// job、node 各有独立上下文，服务串行创建子上下文，不占用交互式 claimService。
	for _, id := range j.req.Services {
		if ctx.Err() != nil {
			break
		}
		c, _ := batchChecker(id)
		child, cancel := context.WithTimeout(ctx, 30*time.Second)
		key := serviceKey{j.req.JobRef, l.target.Ref, id}
		if old, exists := j.services.Swap(key, &cancel); exists {
			(*old.(*context.CancelFunc))()
		}
		item := runServiceCheck(child, c, l.target.Name, 5*time.Second)
		j.services.CompareAndDelete(key, &cancel)
		cancel()
		s := batchService{ID: id, Status: "unknown", Reason: item.Status}
		switch item.Status {
		case serviceAvailable:
			s.Status = "ok"
		case serviceRestricted, serviceDisallowedIsp, serviceUnsupportedRegion, serviceOriginalsOnly, serviceComingSoon:
			s.Status = "restricted"
		case serviceUnavailable, serviceBlocked:
			s.Status = "blocked"
		}
		if countryPattern.MatchString(item.Region) {
			s.Region = item.Region
		}
		row.Services = append(row.Services, s)
	}
	return row
}
