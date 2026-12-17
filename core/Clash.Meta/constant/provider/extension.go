package provider

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"strings"
	"unicode"

	C "github.com/metacubex/mihomo/constant"
)

// ExtensionMembers returns the very objects covered by the generation digest.
// Never read Proxies again between verification and use.
func ExtensionMembers(pd ProxyProvider) ([]C.Proxy, string) {
	if pd == nil || pd.Type() != Proxy || pd.VehicleType() == Compatible {
		return nil, ""
	}
	version := pd.Version()
	list := pd.Proxies()
	// File and HTTP providers can expose a fallback payload before any load succeeds.
	if len(list) == 0 || (pd.VehicleType() != Inline && version == 0) {
		return nil, ""
	}
	digest := sha256.New()
	enc := json.NewEncoder(digest)
	if content, ok := pd.(interface{ ContentHash() string }); ok {
		_ = enc.Encode(content.ContentHash())
	} else {
		_ = enc.Encode(version)
	}
	seen := map[string]bool{}
	members := make([]C.Proxy, 0, len(list))
	for _, p := range list {
		if p == nil {
			continue
		}
		name := p.Name()
		if seen[name] {
			return nil, ""
		}
		seen[name] = true
		if p.Type() < C.Shadowsocks || strings.TrimSpace(name) == "" || len(name) > 1024 || strings.IndexFunc(name, unicode.IsControl) >= 0 {
			continue
		}
		_ = enc.Encode([]any{name, p.Type(), p.SupportUDP(), p.Addr()})
		members = append(members, p)
	}
	if version != pd.Version() {
		return nil, ""
	}
	return members, hex.EncodeToString(digest.Sum(nil))
}
