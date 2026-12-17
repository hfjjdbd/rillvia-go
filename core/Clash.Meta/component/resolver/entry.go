package resolver

import (
	"context"
	"net/netip"
	"sync/atomic"
)

// EntryHook is opt-in. Only a concrete proxy dial can carry its identity.
// Never install it as DefaultResolver, SystemResolver or the fake-IP resolver.
type EntryHook func(context.Context, any, string) ([]netip.Addr, error, bool)

var EntryLookup atomic.Pointer[EntryHook]

type entryIdentity struct{}

func WithEntry(ctx context.Context, proxy any) context.Context {
	if EntryLookup.Load() == nil {
		return ctx
	}
	return context.WithValue(ctx, entryIdentity{}, proxy)
}
func lookupEntry(ctx context.Context, host string, family int) ([]netip.Addr, error, bool) {
	hook := EntryLookup.Load()
	if hook == nil || InitiatorFrom(ctx) != InitiatorProxy {
		return nil, nil, false
	}
	p := ctx.Value(entryIdentity{})
	if p == nil {
		return nil, nil, false
	}
	ips, err, ok := (*hook)(ctx, p, host)
	if !ok || err != nil {
		return nil, err, ok
	}
	var out []netip.Addr
	for _, ip := range ips {
		if (family != 6 && ip.Is4()) || (family != 4 && !DisableIPv6 && ip.Is6()) {
			out = append(out, ip)
		}
	}
	if len(out) == 0 {
		return nil, ErrIPVersion, true
	}
	return out, nil, true
}
