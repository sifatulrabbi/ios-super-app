// Package vpnproxy is the Browser's VPN proxy (ISA-92): an HTTP CONNECT proxy whose only way out is a Tunnel. It has
// no other dialer, so when the tunnel is down traffic stops instead of leaving through the host's own network.
package vpnproxy

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"math"
	"net"
	"net/http"
	"net/netip"
	"strconv"
	"time"

	"github.com/sifatulrabbi/ios-super-app/internal/proxytoken"
)

// StaleAfter is how old the last WireGuard handshake may be. A tunnel with keepalives shakes hands about every two
// minutes, so an older one means the tunnel is down.
const StaleAfter = 180 * time.Second

const (
	dialTimeout    = 15 * time.Second
	loginTimeout   = 10 * time.Second
	maxHeaderBytes = 16 * 1024
	challenge      = "Proxy-Authenticate: Basic realm=\"browser-vpn\"\r\n"
)

// Tunnel is the proxy's only way to the internet, names included.
type Tunnel interface {
	LookupHost(ctx context.Context, host string) ([]netip.Addr, error)
	DialTCP(ctx context.Context, address netip.AddrPort) (net.Conn, error)
	// LastHandshake is zero before the first one.
	LastHandshake() (time.Time, error)
}

type Config struct {
	Key    []byte
	Tunnel Tunnel
	// Region is shown to the user; it says nothing about how traffic is routed.
	Region string
	Clock  func() time.Time
	Logger *slog.Logger
}

// Proxy answers CONNECT and GET /status. It never logs a destination, a name, or a token.
type Proxy struct{ Config }

func New(c Config) (*Proxy, error) {
	if len(c.Key) < proxytoken.MinKeyBytes {
		return nil, errors.New("proxy key is too short")
	}
	if c.Tunnel == nil || c.Clock == nil || c.Logger == nil {
		return nil, errors.New("proxy needs a tunnel, a clock and a logger")
	}
	return &Proxy{c}, nil
}

func (p *Proxy) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	switch {
	case r.Method == http.MethodConnect:
		p.connect(w, r)
	case r.Method == http.MethodGet && r.URL.Host == "" && r.URL.Path == "/status":
		p.status(w, r)
	default:
		http.Error(w, "not found", http.StatusNotFound)
	}
}

func (p *Proxy) status(w http.ResponseWriter, r *http.Request) {
	_, password, _ := r.BasicAuth()
	if _, err := proxytoken.Verify(p.Key, password, p.Clock()); err != nil {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	status := "unavailable"
	if p.Up() {
		status = "connected"
	}
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	_ = json.NewEncoder(w).Encode(map[string]string{"status": status, "region": p.Region})
}

// Up says whether the tunnel shook hands recently.
func (p *Proxy) Up() bool {
	last, err := p.Tunnel.LastHandshake()
	return err == nil && !last.IsZero() && p.Clock().Sub(last) <= StaleAfter
}

// connect takes the connection over at once. net/http closes a connection after refusing a CONNECT, but WebKit sends its
// login only after a 407 and on the same connection, so a close would cost a TLS handshake on every new tunnel.
func (p *Proxy) connect(w http.ResponseWriter, r *http.Request) {
	client, buffered, err := http.NewResponseController(w).Hijack()
	if err != nil {
		p.Logger.Error("proxy could not take over a connection")
		w.WriteHeader(http.StatusInternalServerError)
		return
	}
	defer client.Close()
	limit := &io.LimitedReader{R: buffered.Reader, N: maxHeaderBytes}
	fromClient := bufio.NewReader(limit)
	expires, err := proxytoken.Verify(p.Key, proxyPassword(r), p.Clock())
	if err != nil {
		if !reply(client, http.StatusProxyAuthRequired, challenge) {
			return
		}
		_ = client.SetReadDeadline(time.Now().Add(loginTimeout))
		if r, err = http.ReadRequest(fromClient); err != nil || r.Method != http.MethodConnect {
			return
		}
		if expires, err = proxytoken.Verify(p.Key, proxyPassword(r), p.Clock()); err != nil {
			reply(client, http.StatusProxyAuthRequired, challenge+"Connection: close\r\n")
			return
		}
	}
	// The header limit and the server's deadlines end here; neither may cut a long download short.
	limit.N = math.MaxInt64
	_ = client.SetDeadline(time.Time{})
	p.open(client, fromClient, r.Host, expires)
}

func (p *Proxy) open(client net.Conn, fromClient io.Reader, target string, expires time.Time) {
	if !p.Up() {
		p.refuse(client, http.StatusServiceUnavailable, "tunnel_down")
		return
	}
	upstream, status, reason := p.dial(context.Background(), target)
	if reason != "" {
		p.refuse(client, status, reason)
		return
	}
	defer upstream.Close()
	if _, err := io.WriteString(client, "HTTP/1.1 200 Connection established\r\n\r\n"); err != nil {
		return
	}
	// A tunnel never outlives the token that opened it.
	expiry := time.AfterFunc(expires.Sub(p.Clock()), func() {
		_ = client.Close()
		_ = upstream.Close()
	})
	defer expiry.Stop()
	relay(client, fromClient, upstream)
}

func (p *Proxy) refuse(client net.Conn, status int, reason string) {
	p.Logger.Warn("proxy request refused", "reason", reason)
	reply(client, status, "Connection: close\r\n")
}

func reply(client net.Conn, status int, headers string) bool {
	_, err := fmt.Fprintf(client, "HTTP/1.1 %d %s\r\n%sContent-Length: 0\r\n\r\n", status, http.StatusText(status), headers)
	return err == nil
}

// dial resolves in the tunnel and connects to the first public IPv4 address that answers. The address checked is the
// address dialed, so a name can't pass the check and then point somewhere private.
func (p *Proxy) dial(ctx context.Context, target string) (net.Conn, int, string) {
	host, rawPort, err := net.SplitHostPort(target)
	if err != nil || host == "" {
		return nil, http.StatusBadRequest, "bad_target"
	}
	port, err := strconv.ParseUint(rawPort, 10, 16)
	if err != nil || port == 0 {
		return nil, http.StatusBadRequest, "bad_target"
	}
	ctx, cancel := context.WithTimeout(ctx, dialTimeout)
	defer cancel()
	var addresses []netip.Addr
	if literal, err := netip.ParseAddr(host); err == nil {
		addresses = []netip.Addr{literal}
	} else if addresses, err = p.Tunnel.LookupHost(ctx, host); err != nil {
		return nil, http.StatusBadGateway, "lookup_failed"
	}
	var public []netip.Addr
	for _, address := range addresses {
		if address = address.Unmap(); allowed(address) {
			public = append(public, address)
		}
	}
	if len(public) == 0 {
		return nil, http.StatusForbidden, "destination_not_allowed"
	}
	deadline, _ := ctx.Deadline()
	for i, address := range public {
		// An equal share of the time left, so an address that never answers leaves some for the next.
		attempt, cancel := context.WithTimeout(ctx, time.Until(deadline)/time.Duration(len(public)-i))
		conn, err := p.Tunnel.DialTCP(attempt, netip.AddrPortFrom(address, uint16(port)))
		cancel()
		if err == nil {
			return conn, 0, ""
		}
	}
	return nil, http.StatusBadGateway, "dial_failed"
}

// Ranges that are neither private nor loopback to netip, yet aren't the public internet: "this network", carrier NAT
// (Tailscale's range too), IETF protocol assignments, benchmarking, and reserved.
var blocked = []netip.Prefix{
	netip.MustParsePrefix("0.0.0.0/8"),
	netip.MustParsePrefix("100.64.0.0/10"),
	netip.MustParsePrefix("192.0.0.0/24"),
	netip.MustParsePrefix("198.18.0.0/15"),
	netip.MustParsePrefix("240.0.0.0/4"),
}

// allowed is public unicast IPv4 only: Surfshark's WireGuard is IPv4, and its private side is not ours to reach.
func allowed(address netip.Addr) bool {
	if !address.Is4() || !address.IsGlobalUnicast() || address.IsPrivate() {
		return false
	}
	for _, prefix := range blocked {
		if prefix.Contains(address) {
			return false
		}
	}
	return true
}

func proxyPassword(r *http.Request) string {
	// http.Request parses Basic only from Authorization.
	_, password, _ := (&http.Request{Header: http.Header{"Authorization": r.Header["Proxy-Authorization"]}}).BasicAuth()
	return password
}

// relay copies both ways until both sides are done, passing each side's end of data on.
func relay(client net.Conn, fromClient io.Reader, upstream net.Conn) {
	done := make(chan struct{})
	go func() {
		defer close(done)
		_, err := io.Copy(upstream, fromClient)
		finish(upstream, err)
	}()
	_, err := io.Copy(client, upstream)
	finish(client, err)
	<-done
}

// finish half-closes after a clean end, so the other direction can still drain; anything else closes.
func finish(conn net.Conn, err error) {
	if half, ok := conn.(interface{ CloseWrite() error }); ok && err == nil && half.CloseWrite() == nil {
		return
	}
	_ = conn.Close()
}
