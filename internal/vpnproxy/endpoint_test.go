package vpnproxy

import (
	"context"
	"log/slog"
	"net"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/net/dns/dnsmessage"
)

// hostDNS makes the host's own resolver answer every name with the address in the returned value.
func hostDNS(t *testing.T, first [4]byte) *atomic.Value {
	t.Helper()
	server, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	var address atomic.Value
	address.Store(first)
	go func() {
		buf := make([]byte, 1500)
		for {
			n, from, err := server.ReadFrom(buf)
			if err != nil {
				return
			}
			var m dnsmessage.Message
			if m.Unpack(buf[:n]) != nil || len(m.Questions) != 1 {
				continue
			}
			m.Response, m.Additionals = true, nil
			q := m.Questions[0]
			m.Answers = []dnsmessage.Resource{{Header: dnsmessage.ResourceHeader{Name: q.Name, Type: q.Type, Class: q.Class, TTL: 1}, Body: &dnsmessage.AResource{A: address.Load().([4]byte)}}}
			out, _ := m.Pack()
			_, _ = server.WriteTo(out, from)
		}
	}()
	old := net.DefaultResolver
	net.DefaultResolver = &net.Resolver{PreferGo: true, Dial: func(ctx context.Context, _, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, "udp4", server.LocalAddr().String())
	}}
	t.Cleanup(func() { net.DefaultResolver = old; _ = server.Close() })
	return &address
}

func TestATunnelFollowsAServerThatMoved(t *testing.T) {
	text, _ := provider(t)
	address := hostDNS(t, [4]byte{192, 0, 2, 1}) // nobody there
	config, err := ParseWireGuardConfig(strings.Replace(text, "127.0.0.1:", "wg.example.com:", 1))
	if err != nil {
		t.Fatal(err)
	}
	tunnel, err := OpenWireGuard(context.Background(), config, slog.New(slog.DiscardHandler))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(tunnel.Close)
	address.Store([4]byte{127, 0, 0, 1})
	if err := tunnel.FindEndpoint(context.Background()); err != nil {
		t.Fatal(err)
	}
	// WireGuard tries a handshake every 5 s.
	for deadline := time.Now().Add(12 * time.Second); ; time.Sleep(50 * time.Millisecond) {
		if at, err := tunnel.LastHandshake(); err == nil && !at.IsZero() {
			return
		}
		if time.Now().After(deadline) {
			t.Fatal("no handshake with the server's new address")
		}
	}
}
