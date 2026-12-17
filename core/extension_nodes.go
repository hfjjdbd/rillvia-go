package core

import (
	"errors"
	"strings"
	"unicode"

	C "github.com/metacubex/mihomo/constant"
	P "github.com/metacubex/mihomo/constant/provider"
	"github.com/metacubex/mihomo/tunnel"
)

type extensionNodeRequest struct {
	Provider string `json:"providerName"`
	Cursor   int    `json:"cursor"`
	Limit    *int   `json:"limit"`
}

// Key 只在 Core 与受信宿主之间使用，不能转发到脚本。
type extensionNode struct {
	Key  string `json:"key"`
	Type string `json:"type"`
	UDP  bool   `json:"udp"`
}
type extensionPage struct {
	Ready      bool            `json:"ready"`
	Generation string          `json:"generation"`
	Total      int             `json:"total"`
	Next       *int            `json:"nextCursor"`
	Nodes      []extensionNode `json:"nodes"`
}
type extensionTarget struct {
	Provider   string `json:"providerName"`
	Name       string `json:"proxyName"`
	Generation string `json:"generation"`
	Ref        string `json:"nodeRef"`
}
type extensionSource struct {
	generation string
	nodes      []extensionNode
	pinned     map[string]C.Proxy
}

func extensionProxy(p C.Proxy) bool {
	return p != nil && p.Type() >= C.Shadowsocks && !isProxyGroupType(p.Type()) &&
		strings.TrimSpace(p.Name()) != "" && len(p.Name()) <= 1024 && strings.IndexFunc(p.Name(), unicode.IsControl) < 0
}

func snapshotSource(pd P.ProxyProvider) extensionSource {
	list, generation := P.ExtensionMembers(pd)
	src := extensionSource{generation: generation, pinned: map[string]C.Proxy{}}
	for _, p := range list {
		src.nodes = append(src.nodes, extensionNode{p.Name(), p.Type().String(), p.SupportUDP()})
		src.pinned[p.Name()] = p
	}
	return src
}

func listExtensionNodes(req extensionNodeRequest) extensionPage {
	src := snapshotSource(tunnel.ProvidersSnapshot()[req.Provider])
	total := len(src.nodes)
	start := min(max(req.Cursor, 0), total)
	end := min(start+boundedEgress(req.Limit, 128, 1, 256), total)
	page := extensionPage{Ready: src.generation != "", Generation: src.generation, Total: total, Nodes: append([]extensionNode{}, src.nodes[start:end]...)}
	if end < total {
		page.Next = &end
	}
	return page
}

func pinExtensionTargets(targets []extensionTarget) (map[string]C.Proxy, error) {
	providers := tunnel.ProvidersSnapshot()
	sources := map[string]extensionSource{}
	pins := map[string]C.Proxy{}
	for _, t := range targets {
		src, ok := sources[t.Provider]
		if !ok {
			src = snapshotSource(providers[t.Provider])
			sources[t.Provider] = src
		}
		if src.generation == "" || src.generation != t.Generation || src.pinned[t.Name] == nil || t.Ref == "" || pins[t.Ref] != nil {
			return nil, errors.New("invalid or stale extension target")
		}
		pins[t.Ref] = src.pinned[t.Name]
	}
	return pins, nil
}
