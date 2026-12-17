//go:build !windows

package core

import (
	"context"
	"net"
	"net/netip"
)

// A platform without an authenticated physical route must never use DefaultDialer.
func physicalRoutes() physicalPath { return physicalPath{} }
func (physicalPath) dial(context.Context, netip.Addr, string) (net.Conn, error) {
	return nil, errPhysical
}
