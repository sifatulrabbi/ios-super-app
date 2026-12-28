package vpnproxy

import (
	"bytes"
	"encoding/base64"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/http/httptest"
	"sync"
	"testing"
	"time"
)

// The header limit is for the login only: an upload of any size goes through.
func TestAnUploadLargerThanTheHeaderLimitArrivesWhole(t *testing.T) {
	_, addr, _ := setup(t)
	c, br, resp := connect(t, addr, "site.example:443", goodToken())
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("status %d", resp.StatusCode)
	}
	sent := bytes.Repeat([]byte("x"), 8*maxHeaderBytes)
	go func() { _, _ = c.Write(sent) }()
	got := make([]byte, len(sent))
	if n, err := io.ReadFull(br, got); err != nil {
		t.Fatalf("got %d of %d bytes: %v", n, len(sent), err)
	}
}

type deadlineConn struct {
	*net.TCPConn
	mu   *sync.Mutex
	read *time.Time
}

func (c deadlineConn) SetDeadline(t time.Time) error { c.note(t); return c.TCPConn.SetDeadline(t) }
func (c deadlineConn) SetReadDeadline(t time.Time) error {
	c.note(t)
	return c.TCPConn.SetReadDeadline(t)
}
func (c deadlineConn) note(t time.Time) {
	c.mu.Lock()
	defer c.mu.Unlock()
	*c.read = t
}

type deadlineListener struct {
	net.Listener
	mu   sync.Mutex
	read time.Time
}

func (l *deadlineListener) Accept() (net.Conn, error) {
	c, err := l.Listener.Accept()
	if err != nil {
		return nil, err
	}
	return deadlineConn{c.(*net.TCPConn), &l.mu, &l.read}, nil
}

// The time allowed to answer the 407 must not cut the tunnel that follows.
func TestATunnelOpenedAfterTheChallengeHasNoReadDeadline(t *testing.T) {
	tunnel, _, _ := setup(t)
	p, err := New(Config{Key: testKey, Tunnel: tunnel, Clock: func() time.Time { return testNow }, Logger: slog.New(slog.DiscardHandler)})
	if err != nil {
		t.Fatal(err)
	}
	server := httptest.NewUnstartedServer(p)
	listener := &deadlineListener{Listener: server.Listener}
	server.Listener = listener
	server.Start()
	t.Cleanup(server.Close)

	c, br, resp := connect(t, listener.Addr().String(), "site.example:443", "")
	_, _ = io.Copy(io.Discard, resp.Body)
	fmt.Fprintf(c, "CONNECT site.example:443 HTTP/1.1\r\nHost: site.example:443\r\nProxy-Authorization: Basic %s\r\n\r\n", base64.StdEncoding.EncodeToString([]byte("phone:"+goodToken())))
	second, err := http.ReadResponse(br, &http.Request{Method: http.MethodConnect})
	if err != nil || second.StatusCode != http.StatusOK {
		t.Fatalf("second answer %v, %v", second, err)
	}
	listener.mu.Lock()
	defer listener.mu.Unlock()
	if !listener.read.IsZero() {
		t.Fatalf("the tunnel still has a read deadline %v", listener.read)
	}
}
