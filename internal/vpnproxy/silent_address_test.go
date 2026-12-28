package vpnproxy

import (
	"context"
	"net"
	"net/netip"
	"testing"
	"testing/synctest"
	"time"
)

// silentTunnel has one address that never answers a dial.
type silentTunnel struct {
	*fakeTunnel
	silent string
}

func (s silentTunnel) DialTCP(ctx context.Context, address netip.AddrPort) (net.Conn, error) {
	if address.Addr().String() == s.silent {
		<-ctx.Done()
		return nil, ctx.Err()
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	here, there := net.Pipe()
	_ = there.Close()
	return here, nil
}

// A site with one dead server still opens: an address that never answers leaves time for the next one.
func TestASilentAddressLeavesTimeForTheNext(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		tunnel := silentTunnel{&fakeTunnel{names: map[string][]string{"many.example": {"93.184.216.34", "1.1.1.1"}}}, "93.184.216.34"}
		p := &Proxy{Config{Tunnel: tunnel}}
		began := time.Now()
		c, status, reason := p.dial(context.Background(), "many.example:443")
		if c == nil {
			t.Fatalf("status %d (%s) after %s, want the second address", status, reason, time.Since(began))
		}
		_ = c.Close()
		if took := time.Since(began); took >= dialTimeout {
			t.Errorf("took %s", took)
		}
	})
}
