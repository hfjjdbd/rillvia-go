package outboundgroup

import (
	"context"
	"encoding/json"
	"errors"
	"sync"

	C "github.com/metacubex/mihomo/constant"
	P "github.com/metacubex/mihomo/constant/provider"
)

type SelectorOption struct {
	DefaultSelected string `group:"default-selected,omitempty"`
}

type Selector struct {
	*GroupBase
	disableUDP bool
	mu         sync.RWMutex
	selected   string
	testUrl    string
}

// DialContext implements C.ProxyAdapter
func (s *Selector) DialContext(ctx context.Context, metadata *C.Metadata) (C.Conn, error) {
	c, err := s.selectedProxy(true).DialContext(ctx, metadata)
	if err == nil {
		c.AppendToChains(s)
	}
	return c, err
}

// ListenPacketContext implements C.ProxyAdapter
func (s *Selector) ListenPacketContext(ctx context.Context, metadata *C.Metadata) (C.PacketConn, error) {
	pc, err := s.selectedProxy(true).ListenPacketContext(ctx, metadata)
	if err == nil {
		pc.AppendToChains(s)
	}
	return pc, err
}

// SupportUDP implements C.ProxyAdapter
func (s *Selector) SupportUDP() bool {
	if s.disableUDP {
		return false
	}

	return s.selectedProxy(false).SupportUDP()
}

// IsL3Protocol implements C.ProxyAdapter
func (s *Selector) IsL3Protocol(metadata *C.Metadata) bool {
	return s.selectedProxy(false).IsL3Protocol(metadata)
}

// MarshalJSON implements C.ProxyAdapter
func (s *Selector) MarshalJSON() ([]byte, error) {
	all := []string{}
	for _, proxy := range s.GetProxies(false) {
		all = append(all, proxy.Name())
	}
	// When testurl is the default value
	// do not append a value to ensure that the web dashboard follows the settings of the dashboard
	var url string
	if s.testUrl != C.DefaultTestURL {
		url = s.testUrl
	}

	return json.Marshal(map[string]any{
		"type":          s.Type().String(),
		"now":           s.Now(),
		"all":           all,
		"testUrl":       url,
		"hidden":        s.Hidden(),
		"icon":          s.Icon(),
		"emptyFallback": s.EmptyFallback().Name(),
	})
}

func (s *Selector) Now() string {
	return s.selectedProxy(false).Name()
}

func (s *Selector) Set(name string) error {
	for _, proxy := range s.GetProxies(false) {
		if proxy.Name() == name {
			s.mu.Lock()
			s.selected = name
			s.mu.Unlock()
			return nil
		}
	}

	return errors.New("proxy not exist")
}

// 调用方在持有来源成员读锁期间完成验证和提交。
func (s *Selector) UniqueMember(name string) C.Proxy {
	var candidate C.Proxy
	for _, p := range s.Proxies() {
		if p.Name() != name {
			continue
		}
		if candidate != nil || p.Type() < C.Relay {
			return nil
		}
		candidate = p
	}
	return candidate
}
func (s *Selector) SelectUnique(before string, target C.Proxy) bool {
	proxies := s.Proxies()
	s.mu.Lock()
	defer s.mu.Unlock()
	current := proxies[0]
	matches := 0
	for _, p := range proxies {
		if p.Name() == s.selected && current.Name() != s.selected {
			current = p
		}
		if p.Name() == target.Name() {
			if p != target || p.Type() < C.Relay {
				return false
			}
			matches++
		}
	}
	if matches != 1 || current.Name() != before {
		return false
	}
	s.selected = target.Name()
	return true
}

func (s *Selector) ForceSet(name string) {
	s.mu.Lock()
	s.selected = name
	s.mu.Unlock()
}

// Unwrap implements C.ProxyAdapter
func (s *Selector) Unwrap(metadata *C.Metadata, touch bool) C.Proxy {
	return s.selectedProxy(touch)
}

func (s *Selector) selectedProxy(touch bool) C.Proxy {
	proxies := s.GetProxies(touch)
	s.mu.RLock()
	selected := s.selected
	s.mu.RUnlock()
	for _, proxy := range proxies {
		if proxy.Name() == selected {
			return proxy
		}
	}

	return proxies[0]
}

func (s *Selector) Providers() []P.ProxyProvider {
	return s.providers
}

func (s *Selector) Proxies() []C.Proxy {
	return s.GetProxies(false)
}

func NewSelector(option GroupCommonOption, selectorOption SelectorOption, emptyFallback C.Proxy, providers []P.ProxyProvider) (*Selector, error) {
	return &Selector{
		GroupBase: NewGroupBase(GroupBaseOption{
			Generation:     option.Generation,
			Name:           option.Name,
			Type:           C.Selector,
			Hidden:         option.Hidden,
			Icon:           option.Icon,
			Filter:         option.Filter,
			ExcludeFilter:  option.ExcludeFilter,
			ExcludeType:    option.ExcludeType,
			TestTimeout:    option.TestTimeout,
			MaxFailedTimes: option.MaxFailedTimes,
			EmptyFallback:  emptyFallback,
			Providers:      providers,
			UsePosition:    option.UsePosition,
		}),
		selected:   selectorOption.DefaultSelected,
		disableUDP: option.DisableUDP,
		testUrl:    option.URL,
	}, nil
}
