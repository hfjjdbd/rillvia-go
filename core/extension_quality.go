package core

import (
	"context"
	"encoding/json"
	"strings"
	"sync"
	"time"
)

type batchQuality struct {
	Type       string `json:"type"`
	Risk       string `json:"risk"`
	Confidence int    `json:"confidence"`
	At         int64  `json:"sourceTime"`
}

func unknownQuality() batchQuality { return batchQuality{Type: "unknown", Risk: "unknown"} }

var qualityTemplates = []string{
	"https://ident.me/json",
	"https://api.ipquery.io/%s?format=json",
	"https://iplocate.io/api/lookup/%s",
	"https://proxycheck.io/v3/%s",
	"https://api.ipapi.is/?q=%s",
	"https://api.ip2location.io/?ip=%s",
}

type qualityEntry struct {
	ready chan struct{}
	value batchQuality
}
type qualityCache struct {
	mu      sync.Mutex
	entries map[string]*qualityEntry
}

var qualityQuota struct {
	sync.Mutex
	next [6]time.Time
}

func reserveQuality(ctx context.Context, i int) bool {
	for {
		qualityQuota.Lock()
		wait := time.Until(qualityQuota.next[i])
		if wait <= 0 {
			qualityQuota.next[i] = time.Now().Add(time.Second)
		}
		qualityQuota.Unlock()
		if wait <= 0 {
			return true
		}
		if wait > time.Second {
			return false
		}
		select {
		case <-ctx.Done():
			return false
		case <-time.After(wait):
		}
	}
}

func backoffQuality(i int) {
	qualityQuota.Lock()
	defer qualityQuota.Unlock()
	qualityQuota.next[i] = time.Now().Add(time.Minute)
}

func (q *qualityCache) lookup(ctx context.Context, l *batchLane, ip string) batchQuality {
	q.mu.Lock()
	if q.entries == nil {
		q.entries = map[string]*qualityEntry{}
	}
	if e := q.entries[ip]; e != nil {
		q.mu.Unlock()
		select {
		case <-e.ready:
			return e.value
		case <-ctx.Done():
			return unknownQuality()
		}
	}
	if len(q.entries) >= 120 {
		q.mu.Unlock()
		return unknownQuality()
	}
	e := &qualityEntry{ready: make(chan struct{}), value: unknownQuality()}
	q.entries[ip] = e
	q.mu.Unlock()
	defer func() {
		if ctx.Err() != nil {
			q.mu.Lock()
			delete(q.entries, ip)
			q.mu.Unlock()
		}
		close(e.ready)
	}()
	e.value.At = time.Now().UnixMilli()
	value := e.value
	votes := 0
	for i, t := range qualityTemplates {
		if !reserveQuality(ctx, i) {
			return e.value
		}
		r := l.get(ctx, strings.Replace(t, "%s", ip, 1))
		if r == nil || r.Error != "" {
			continue
		}
		if r.StatusCode == 429 {
			backoffQuality(i)
			return e.value
		}
		if r.StatusCode != 200 {
			continue
		}
		tp, risk, denied := qualityVote(ip, r.Body)
		if denied {
			backoffQuality(i)
			return e.value
		}
		if tp != "" {
			if value.Type != "unknown" && value.Type != tp {
				return e.value
			}
			value.Type = tp
			votes++
		}
		if risk != "" {
			if value.Risk != "unknown" && value.Risk != risk {
				return e.value
			}
			value.Risk = risk
		}
	}
	value.Confidence = min(100, votes*25)
	e.value = value
	return value
}

func qualityVote(ip, body string) (string, string, bool) {
	var data map[string]any
	if json.Unmarshal([]byte(body), &data) != nil || data == nil {
		return "", "", false
	}
	if data["status"] == "denied" {
		return "", "", true
	}
	if obj, ok := data[ip].(map[string]any); ok {
		data = obj
	}
	if s, ok := data["ip"].(string); ok && s != ip {
		return "", "", false
	}
	objects := []map[string]any{data}
	for _, k := range []string{"risk", "privacy", "company", "asn", "network", "detections"} {
		if m, ok := data[k].(map[string]any); ok {
			objects = append(objects, m)
		}
	}
	tp, risk := "", ""
	for _, m := range objects {
		if s, ok := m["type"].(string); ok && tp == "" {
			switch strings.ToLower(s) {
			case "isp", "residential":
				tp = "residential"
			case "business", "corporate":
				tp = "business"
			case "hosting", "datacenter":
				tp = "hosting"
			case "mobile", "wireless":
				tp = "mobile"
			}
		}
		if m["is_mobile"] == true {
			tp = "mobile"
		}
		if m["is_datacenter"] == true || m["is_hosting"] == true || m["hosting"] == true {
			tp = "hosting"
		}
		for _, k := range []string{"proxy", "vpn", "tor", "is_proxy", "is_vpn", "is_tor", "is_abuser"} {
			if flag, ok := m[k].(bool); ok {
				if flag {
					risk = "high"
				} else if risk == "" {
					risk = "low"
				}
			}
		}
	}
	return tp, risk, false
}
