package adapter

import (
	"context"
	"sync/atomic"

	C "github.com/metacubex/mihomo/constant"
)

// DirectFallbackHook is opt-in and nil by default. It runs only for TCP dials
// targeting an explicitly host-authorized proxy group instance.
type DirectFallbackHook func(ctx context.Context, proxy *Proxy, metadata *C.Metadata) (C.Conn, error, bool)

var DirectFallbackLookup atomic.Pointer[DirectFallbackHook]
