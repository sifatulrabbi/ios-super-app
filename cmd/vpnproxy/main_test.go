package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/netip"
	"testing"
	"time"

	"github.com/sifatulrabbi/ios-super-app/internal/vpnproxy"
)

type noTunnel struct{}

func (noTunnel) LookupHost(context.Context, string) ([]netip.Addr, error) {
	return nil, errors.New("no tunnel")
}

func (noTunnel) DialTCP(context.Context, netip.AddrPort) (net.Conn, error) {
	return nil, errors.New("no tunnel")
}

func (noTunnel) LastHandshake() (time.Time, error) { return time.Time{}, nil }

// The proxy faces the internet: nobody without a login may keep a connection.
func TestAConnectionWithoutALoginDoesNotLast(t *testing.T) {
	proxy, err := vpnproxy.New(vpnproxy.Config{Key: bytes.Repeat([]byte{7}, 32), Tunnel: noTunnel{}, Clock: time.Now, Logger: slog.New(slog.DiscardHandler)})
	if err != nil {
		t.Fatal(err)
	}
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	server := newServer(proxy)
	go func() { _ = server.Serve(listener) }()
	t.Cleanup(func() { _ = server.Close() })
	for name, request := range map[string]string{
		"nothing sent":          "",
		"half a header":         "GET /status HTTP/1.1\r\nHost: x\r\n",
		"a body never sent":     "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 100\r\n\r\n",
		"a finished request":    "GET / HTTP/1.1\r\nHost: x\r\n\r\n",
		"an unanswered CONNECT": "CONNECT site.example:443 HTTP/1.1\r\nHost: site.example:443\r\n\r\n",
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			c, err := net.Dial("tcp", listener.Addr().String())
			if err != nil {
				t.Fatal(err)
			}
			defer c.Close()
			fmt.Fprint(c, request)
			_ = c.SetReadDeadline(time.Now().Add(14 * time.Second))
			if _, err := io.Copy(io.Discard, c); err != nil {
				var timeout net.Error
				if errors.As(err, &timeout) && timeout.Timeout() {
					t.Fatal("still open after 14 s")
				}
			}
		})
	}
}
