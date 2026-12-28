package vpnproxy

import (
	"bufio"
	"bytes"
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strings"
	"sync"
	"testing"
	"time"
)

var (
	testKey = bytes.Repeat([]byte{7}, MinKeyBytes)
	testNow = time.Unix(1_800_000_000, 0)
)

// fakeTunnel sends every allowed dial to one local server and records what was asked of it.
type fakeTunnel struct {
	mu        sync.Mutex
	server    string
	names     map[string][]string
	refuse    map[string]bool
	handshake time.Time
	hsErr     error
	dialed    []string
	lookups   []string
}

func (f *fakeTunnel) LookupHost(_ context.Context, host string) ([]netip.Addr, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.lookups = append(f.lookups, host)
	var out []netip.Addr
	for _, a := range f.names[host] {
		out = append(out, netip.MustParseAddr(a))
	}
	if out == nil {
		return nil, errors.New("no such host")
	}
	return out, nil
}

func (f *fakeTunnel) DialTCP(ctx context.Context, address netip.AddrPort) (net.Conn, error) {
	f.mu.Lock()
	f.dialed = append(f.dialed, address.String())
	refuse := f.refuse[address.Addr().String()]
	f.mu.Unlock()
	if refuse {
		return nil, errors.New("refused")
	}
	var d net.Dialer
	return d.DialContext(ctx, "tcp", f.server)
}

func (f *fakeTunnel) LastHandshake() (time.Time, error) { return f.handshake, f.hsErr }

func (f *fakeTunnel) seen() (dialed, lookups []string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]string(nil), f.dialed...), append([]string(nil), f.lookups...)
}

func setup(t *testing.T) (*fakeTunnel, string, *bytes.Buffer) {
	t.Helper()
	echo, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = echo.Close() })
	go func() {
		for {
			c, err := echo.Accept()
			if err != nil {
				return
			}
			go func() { _, _ = io.Copy(c, c); _ = c.Close() }()
		}
	}()
	tunnel := &fakeTunnel{server: echo.Addr().String(), handshake: testNow.Add(-time.Minute), refuse: map[string]bool{},
		names: map[string][]string{"site.example": {"93.184.216.34"}}}
	logs := &bytes.Buffer{}
	p, err := New(Config{Key: testKey, Tunnel: tunnel, Region: "United States", Clock: func() time.Time { return testNow }, Logger: slog.New(slog.NewTextHandler(logs, nil))})
	if err != nil {
		t.Fatal(err)
	}
	server := httptest.NewServer(p)
	t.Cleanup(server.Close)
	return tunnel, server.Listener.Addr().String(), logs
}

func connect(t *testing.T, proxy, target, password string) (net.Conn, *bufio.Reader, *http.Response) {
	t.Helper()
	c, err := net.Dial("tcp", proxy)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = c.Close() })
	_ = c.SetDeadline(time.Now().Add(5 * time.Second))
	auth := ""
	if password != "" {
		auth = "Proxy-Authorization: Basic " + base64.StdEncoding.EncodeToString([]byte("phone:"+password)) + "\r\n"
	}
	fmt.Fprintf(c, "CONNECT %s HTTP/1.1\r\nHost: %s\r\n%s\r\n", target, target, auth)
	br := bufio.NewReader(c)
	resp, err := http.ReadResponse(br, &http.Request{Method: http.MethodConnect})
	if err != nil {
		t.Fatal(err)
	}
	return c, br, resp
}

func goodToken() string { return IssueToken(testKey, testNow.Add(time.Hour)) }

func TestConnectRelaysThroughTheTunnel(t *testing.T) {
	tunnel, addr, _ := setup(t)
	c, br, resp := connect(t, addr, "site.example:443", goodToken())
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("status %d", resp.StatusCode)
	}
	fmt.Fprint(c, "hello")
	got := make([]byte, 5)
	if _, err := io.ReadFull(br, got); err != nil || string(got) != "hello" {
		t.Fatalf("got %q, %v", got, err)
	}
	if dialed, _ := tunnel.seen(); len(dialed) != 1 || dialed[0] != "93.184.216.34:443" {
		t.Fatalf("dialed %v", dialed)
	}
}

// The client's end of data reaches the site, and what the site still sends reaches the client.
func TestAHalfClosedClientStillGetsTheRest(t *testing.T) {
	_, addr, _ := setup(t)
	c, br, _ := connect(t, addr, "site.example:443", goodToken())
	fmt.Fprint(c, "last words")
	_ = c.(*net.TCPConn).CloseWrite()
	got, err := io.ReadAll(br)
	if err != nil || string(got) != "last words" {
		t.Fatalf("got %q, %v", got, err)
	}
}

func TestABadLoginIsChallengedAndNothingIsDialed(t *testing.T) {
	for name, password := range map[string]string{
		"none":      "",
		"garbage":   "nope",
		"other key": IssueToken(bytes.Repeat([]byte{8}, MinKeyBytes), testNow.Add(time.Hour)),
		"expired":   IssueToken(testKey, testNow),
	} {
		t.Run(name, func(t *testing.T) {
			tunnel, addr, _ := setup(t)
			_, _, resp := connect(t, addr, "site.example:443", password)
			if resp.StatusCode != http.StatusProxyAuthRequired || !strings.HasPrefix(resp.Header.Get("Proxy-Authenticate"), "Basic ") {
				t.Fatalf("status %d, challenge %q", resp.StatusCode, resp.Header.Get("Proxy-Authenticate"))
			}
			if dialed, lookups := tunnel.seen(); len(dialed)+len(lookups) != 0 {
				t.Fatalf("dialed %v, looked up %v", dialed, lookups)
			}
		})
	}
}

// WebKit answers the 407 on the same connection.
func TestTheChallengeKeepsTheConnectionOpen(t *testing.T) {
	_, addr, _ := setup(t)
	c, br, resp := connect(t, addr, "site.example:443", "")
	_, _ = io.Copy(io.Discard, resp.Body)
	fmt.Fprintf(c, "CONNECT site.example:443 HTTP/1.1\r\nHost: site.example:443\r\nProxy-Authorization: Basic %s\r\n\r\n", base64.StdEncoding.EncodeToString([]byte("phone:"+goodToken())))
	second, err := http.ReadResponse(br, &http.Request{Method: http.MethodConnect})
	if err != nil || second.StatusCode != http.StatusOK {
		t.Fatalf("second answer %v, %v", second, err)
	}
}

func TestATunnelThatIsDownRefusesAndDialsNothing(t *testing.T) {
	for name, down := range map[string]func(*fakeTunnel){
		"never connected": func(f *fakeTunnel) { f.handshake = time.Time{} },
		"stale":           func(f *fakeTunnel) { f.handshake = testNow.Add(-StaleAfter - time.Second) },
		"unreadable":      func(f *fakeTunnel) { f.hsErr = errors.New("closed") },
	} {
		t.Run(name, func(t *testing.T) {
			tunnel, addr, _ := setup(t)
			down(tunnel)
			_, _, resp := connect(t, addr, "site.example:443", goodToken())
			if resp.StatusCode != http.StatusServiceUnavailable {
				t.Fatalf("status %d", resp.StatusCode)
			}
			if dialed, lookups := tunnel.seen(); len(dialed)+len(lookups) != 0 {
				t.Fatalf("dialed %v, looked up %v", dialed, lookups)
			}
		})
	}
}

func TestOnlyPublicIPv4IsReachable(t *testing.T) {
	for _, target := range []string{"127.0.0.1:80", "10.14.0.1:53", "192.168.1.1:80", "172.16.0.1:80", "169.254.169.254:80", "100.100.100.100:80", "0.0.0.0:80", "255.255.255.255:80", "224.0.0.1:80", "[::1]:80", "[::ffff:127.0.0.1]:80", "[2606:4700::1111]:443", "inside.example:443"} {
		t.Run(target, func(t *testing.T) {
			tunnel, addr, _ := setup(t)
			tunnel.names["inside.example"] = []string{"192.168.1.10", "127.0.0.1"}
			_, _, resp := connect(t, addr, target, goodToken())
			if resp.StatusCode != http.StatusForbidden {
				t.Fatalf("status %d", resp.StatusCode)
			}
			if dialed, _ := tunnel.seen(); len(dialed) != 0 {
				t.Fatalf("dialed %v", dialed)
			}
		})
	}
}

func TestTheNextAddressIsTriedAndPrivateOnesAreSkipped(t *testing.T) {
	tunnel, addr, _ := setup(t)
	tunnel.names["many.example"] = []string{"10.0.0.1", "93.184.216.34", "1.1.1.1"}
	tunnel.refuse["93.184.216.34"] = true
	_, _, resp := connect(t, addr, "many.example:443", goodToken())
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("status %d", resp.StatusCode)
	}
	if dialed, _ := tunnel.seen(); strings.Join(dialed, " ") != "93.184.216.34:443 1.1.1.1:443" {
		t.Fatalf("dialed %v", dialed)
	}
}

func TestFailuresAreAnswered(t *testing.T) {
	tunnel, addr, logs := setup(t)
	tunnel.refuse["93.184.216.34"] = true
	for target, want := range map[string]int{"site.example:443": http.StatusBadGateway, "missing.example:443": http.StatusBadGateway, "site.example:0": http.StatusBadRequest} {
		if _, _, resp := connect(t, addr, target, goodToken()); resp.StatusCode != want {
			t.Errorf("%s: status %d, want %d", target, resp.StatusCode, want)
		}
	}
	for _, private := range []string{"site.example", "missing.example", "93.184.216.34", goodToken()} {
		if strings.Contains(logs.String(), private) {
			t.Errorf("the log names %q", private)
		}
	}
}

func TestATunnelClosesWhenItsTokenExpires(t *testing.T) {
	_, addr, _ := setup(t)
	_, br, resp := connect(t, addr, "site.example:443", IssueToken(testKey, testNow.Add(time.Second)))
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("status %d", resp.StatusCode)
	}
	if _, err := br.ReadByte(); err == nil || errors.Is(err, context.DeadlineExceeded) || strings.Contains(err.Error(), "timeout") {
		t.Fatalf("still open: %v", err)
	}
}

func TestStatus(t *testing.T) {
	tunnel, addr, _ := setup(t)
	get := func(password string) (int, string) {
		req, _ := http.NewRequest(http.MethodGet, "http://"+addr+"/status", nil)
		req.SetBasicAuth("phone", password)
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		body, _ := io.ReadAll(resp.Body)
		return resp.StatusCode, strings.TrimSpace(string(body))
	}
	if code, body := get(goodToken()); code != 200 || body != `{"region":"United States","status":"connected"}` {
		t.Errorf("up: %d %s", code, body)
	}
	if code, _ := get("nope"); code != http.StatusUnauthorized {
		t.Errorf("bad token: %d", code)
	}
	tunnel.handshake = time.Time{}
	if code, body := get(goodToken()); code != 200 || body != `{"region":"United States","status":"unavailable"}` {
		t.Errorf("down: %d %s", code, body)
	}
}

// A plain proxy request must never be fetched for the client.
func TestAbsoluteURLRequestsAreNotForwarded(t *testing.T) {
	tunnel, addr, _ := setup(t)
	c, err := net.Dial("tcp", addr)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	fmt.Fprint(c, "GET http://site.example/status HTTP/1.1\r\nHost: site.example\r\n\r\n")
	resp, err := http.ReadResponse(bufio.NewReader(c), nil)
	if err != nil || resp.StatusCode != http.StatusNotFound {
		t.Fatalf("%v, %v", resp, err)
	}
	if dialed, lookups := tunnel.seen(); len(dialed)+len(lookups) != 0 {
		t.Fatalf("dialed %v, looked up %v", dialed, lookups)
	}
}

func TestTokenRejectsAChangedExpiry(t *testing.T) {
	parts := strings.Split(goodToken(), ".")
	parts[1] = "9999999999"
	if _, err := VerifyToken(testKey, strings.Join(parts, "."), testNow); !errors.Is(err, ErrTokenInvalid) {
		t.Fatalf("got %v", err)
	}
	if expires, err := VerifyToken(testKey, goodToken(), testNow); err != nil || !expires.Equal(testNow.Add(time.Hour)) {
		t.Fatalf("got %v, %v", expires, err)
	}
}

func TestAShortKeyIsRefused(t *testing.T) {
	if _, err := New(Config{Key: []byte("short"), Tunnel: &fakeTunnel{}, Clock: time.Now, Logger: slog.Default()}); err == nil {
		t.Fatal("accepted")
	}
}
