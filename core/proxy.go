package core

import (
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"os"
	"strings"
	"sync"
	"time"

	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/adapter/outboundgroup"
	"github.com/metacubex/mihomo/adapter/provider"
	"github.com/metacubex/mihomo/common/convert"
	"github.com/metacubex/mihomo/config"
	"github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/log"
	"github.com/metacubex/mihomo/tunnel"
)

const globalProxyName = "GLOBAL"

var (
	// Selection writes need the mutual exclusion mihomo's Selector.Set lacks.
	// The lock order is configMu -> selectMu.
	selectMu sync.Mutex

	errGroupNotFound    = errors.New("Not found group")
	errGroupInvalidType = errors.New("Group has invalid proxy type")
	errGroupNotSelect   = errors.New("Group is not selectable")
)

type pickableGroup interface {
	outboundgroup.ProxyGroup
	outboundgroup.SelectAble
}

func lookupProxy(name string) constant.Proxy {
	return tunnel.AllProxies()[name]
}

func adapterAs[T any](proxy constant.Proxy) (group T, ok bool) {
	outbound, ok := proxy.(*adapter.Proxy)
	if !ok {
		return group, false
	}
	group, ok = outbound.ProxyAdapter.(T)
	return group, ok
}

func isProxyGroupType(adapterType constant.AdapterType) bool {
	switch adapterType {
	case constant.Selector, constant.URLTest, constant.Fallback, constant.Relay, constant.LoadBalance:
		return true
	default:
		return false
	}
}

func proxyGroupNames(
	nameList []string,
	typeOf func(name string) (constant.AdapterType, bool),
) []string {
	isGroup := func(name string) bool {
		adapterType, ok := typeOf(name)
		return ok && isProxyGroupType(adapterType)
	}

	hasGlobal := false
	names := make([]string, 0, len(nameList)+1)
	for _, name := range nameList {
		if name == globalProxyName {
			hasGlobal = true
		}
		if isGroup(name) {
			names = append(names, name)
		}
	}
	if !hasGlobal && isGroup(globalProxyName) {
		names = append([]string{globalProxyName}, names...)
	}
	return names
}

func handleGetProxies() ProxiesData {
	proxies := tunnel.AllProxies()

	names := proxyGroupNames(config.GetProxyNameList(), func(name string) (constant.AdapterType, bool) {
		p, ok := proxies[name]
		if !ok || p == nil {
			return 0, false
		}
		return p.Type(), true
	})

	views := make(map[string]any, len(proxies))
	for name, proxy := range proxies {
		views[name] = proxyView(proxy)
	}
	return ProxiesData{All: names, Proxies: views}
}

// Proxy.MarshalJSON encodes each node twice, with history the host never reads.
func proxyView(proxy constant.Proxy) any {
	node := nodeView{
		Name:         proxy.Name(),
		Type:         proxy.Type().String(),
		ProviderName: proxy.ProxyInfo().ProviderName,
	}
	if !isProxyGroupType(proxy.Type()) {
		return node
	}
	view, err := groupView(proxy)
	if err != nil {
		log.Warnln("[APP] encode group %s: %v", node.Name, err)
		return node
	}
	return view
}

// No group encodes its own name, so it is appended rather than re-encoded.
func groupView(proxy constant.Proxy) (json.RawMessage, error) {
	data, err := proxy.Adapter().MarshalJSON()
	if err != nil {
		return nil, err
	}
	if isBuiltInGlobal(proxy) {
		view := map[string]any{}
		if err := json.Unmarshal(data, &view); err != nil {
			return nil, err
		}
		view["hidden"] = true
		if data, err = json.Marshal(view); err != nil {
			return nil, err
		}
	}
	if len(data) < 2 || data[0] != '{' || data[len(data)-1] != '}' {
		return nil, fmt.Errorf("encoding is not an object: %.32s", data)
	}
	name, err := json.Marshal(proxy.Name())
	if err != nil {
		return nil, err
	}
	view := make(json.RawMessage, 0, len(data)+len(name)+len(`,"name":`))
	view = append(view, data[:len(data)-1]...)
	if len(data) > 2 {
		view = append(view, ',')
	}
	view = append(view, `"name":`...)
	view = append(view, name...)
	return append(view, '}'), nil
}

// mihomo builds its own GLOBAL over the reserved provider, which no configured
// group can use; a GLOBAL group from the config takes its place.
func isBuiltInGlobal(proxy constant.Proxy) bool {
	group, ok := proxy.Adapter().(outboundgroup.ProxyGroup)
	if !ok || proxy.Name() != globalProxyName {
		return false
	}
	for _, pd := range group.Providers() {
		if pd.Name() == provider.ReservedName {
			return true
		}
	}
	return false
}

func selectableGroup(groupName string) (pickableGroup, error) {
	group := lookupProxy(groupName)
	if group == nil {
		return nil, errGroupNotFound
	}
	adapterProxy, ok := group.(*adapter.Proxy)
	if !ok {
		return nil, errGroupInvalidType
	}
	selector, ok := adapterProxy.ProxyAdapter.(pickableGroup)
	if !ok {
		return nil, errGroupNotSelect
	}
	return selector, nil
}

func handleChangeProxy(params *ChangeProxyParams) *ChangeProxyResult {
	// 手选不排队等待配置切换。校验与提交期间保持同一份配置。
	if expected := params.ExpectedProfileID; expected != nil {
		if !configMu.TryLock() {
			return &ChangeProxyResult{Message: "config busy"}
		}
		defer configMu.Unlock()
		if currentConfig == nil || currentConfig.LedgerProfile != *expected || shutdownResult != nil {
			return &ChangeProxyResult{Message: "stale profile"}
		}
	}
	selectMu.Lock()
	defer selectMu.Unlock()

	selector, err := selectableGroup(params.GroupName)
	if err != nil {
		return &ChangeProxyResult{Message: err.Error()}
	}
	before := selector.Now()
	if params.ProxyName == "" {
		selector.ForceSet(params.ProxyName)
	} else if err := selector.Set(params.ProxyName); err != nil {
		return &ChangeProxyResult{Message: err.Error()}
	}
	changed := selector.Now() != before
	refreshRouteLocked(routeUnchanged)
	return &ChangeProxyResult{Changed: changed}
}

func patchSelectGroup(mapping map[string]string) {
	selectMu.Lock()
	defer selectMu.Unlock()
	proxies := tunnel.AllProxies()
	for name, selected := range mapping {
		if selector, ok := adapterAs[outboundgroup.SelectAble](proxies[name]); ok {
			selector.ForceSet(selected)
		}
	}
}

// Tailscale and EasyTier register a DNS client under the proxy name when built
// and drop that name's entry on Close, so a probe under the real name would
// take the resolver from a running proxy of the same name.
const validationNameSuffix = "\x00validate"

// The per-proxy parser the config load runs; checks across proxies, such as
// duplicate names, are left to the load itself.
func handleValidateProxies(params ProxiesParams) []ValidationIssue {
	issues := []ValidationIssue{}
	for i, mapping := range params.Proxies {
		name, _ := mapping["name"].(string)
		probe := mapping
		switch mapping["type"] {
		case "tailscale", "easytier":
			probe = maps.Clone(mapping)
			probe["name"] = name + validationNameSuffix
		}
		proxy, err := adapter.ParseProxy(probe)
		if err != nil {
			issues = append(issues, ValidationIssue{Index: i, Message: strings.ReplaceAll(err.Error(), validationNameSuffix, "")})
			continue
		}
		_ = proxy.Close()
	}
	return issues
}

// The share-link list a proxy provider also accepts, plain or base64.
func handleConvertProxies(params PathParams) ([]map[string]any, error) {
	buf, err := os.ReadFile(params.Path)
	if err != nil {
		return nil, err
	}
	return convert.ConvertsV2Ray(buf)
}

// 宿主复核授权后才申请短期一次性票据，脚本看不到票据及实际选中项。
type selectionLease struct {
	selector                    *outboundgroup.Selector
	target                      constant.Proxy
	group, member, selected, id string
	period                      int64
	version                     uint64
	expires                     time.Time
}

var selectionLeases = map[string]selectionLease{}

type selectionRequest struct {
	Group    string  `json:"groupName"`
	Member   string  `json:"memberName"`
	Version  *uint64 `json:"expectedRouteVersion"`
	Selected *string `json:"expectedSelected"`
	Ticket   string  `json:"ticket"`
}

func allowedName(s string) bool {
	switch strings.ToUpper(strings.TrimSpace(s)) {
	case "", "GLOBAL", "DIRECT", "REJECT", "REJECT-DROP", "PASS", "PASS-RULE", "COMPATIBLE", "DNS", "REMATCH":
		return false
	}
	return true
}

func extensionSelector(group, member string) *outboundgroup.Selector {
	if !allowedName(group) || !allowedName(member) {
		return nil
	}
	s, ok := adapterAs[*outboundgroup.Selector](lookupProxy(group))
	if !ok || s.Hidden() {
		return nil
	}
	if s.UniqueMember(member) != nil {
		return s
	}
	return nil
}

func issueSelection(r ledgerRequest, id string, result *ledgerResult) {
	selectMu.Lock()
	defer selectMu.Unlock()
	defer provider.LockMembership()()
	s := extensionSelector(r.Group, r.Member)
	if s == nil {
		return
	}
	refreshRouteLocked(routeUnchanged)
	now := time.Now()
	for key, v := range selectionLeases {
		if now.After(v.expires) {
			delete(selectionLeases, key)
		}
	}
	if len(selectionLeases) >= 128 {
		return
	}
	result.Selected = s.Now()
	_, result.Version = routeStamp()
	result.Ticket = rand.Text()
	selectionLeases[result.Ticket] = selectionLease{s, s.UniqueMember(r.Member), r.Group, r.Member, result.Selected, id, result.Start, result.Version, now.Add(10 * time.Second)}
}

func extensionSelect(r selectionRequest) map[string]string {
	configMu.Lock()
	defer configMu.Unlock()
	selectMu.Lock()
	defer selectMu.Unlock()
	denied := map[string]string{"status": "denied"}
	lease, ok := selectionLeases[r.Ticket]
	delete(selectionLeases, r.Ticket)
	if !ok || time.Now().After(lease.expires) || lease.group != r.Group || lease.member != r.Member || r.Version == nil || *r.Version != lease.version {
		return denied
	}
	defer provider.LockMembership()()
	s := extensionSelector(r.Group, r.Member)
	if s == nil || s != lease.selector || s.UniqueMember(r.Member) != lease.target {
		return denied
	}
	refreshRouteLocked(routeUnchanged)
	_, version := routeStamp()
	before := s.Now()
	if version != lease.version || before != lease.selected || r.Selected != nil && before != *r.Selected {
		return map[string]string{"status": "stale_route"}
	}
	l := activeLedger.Load()
	if l == nil {
		return denied
	}
	l.mu.Lock()
	p := l.period(lease.id, 0)
	complete := !l.failed && p.Gap == "" && p.Start == lease.period
	l.mu.Unlock()
	if !complete {
		return map[string]string{"status": "ledger_incomplete"}
	}
	if before == r.Member {
		return map[string]string{"status": "unchanged"}
	}
	if !s.SelectUnique(before, lease.target) {
		return denied
	}
	refreshRouteLocked(routeUnchanged)
	return map[string]string{"status": "switched"}
}
