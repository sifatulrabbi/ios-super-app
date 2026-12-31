package host_test

import (
	"bytes"
	"context"
	"net"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"

	"github.com/sifatulrabbi/ios-super-app/internal/terminal/host"
)

// slowUpload sends 4 KiB every 2 ms, like a phone on a weak network.
type slowUpload struct{ net.Conn }

func (c slowUpload) Write(p []byte) (int, error) {
	written := 0
	for written < len(p) {
		n, err := c.Conn.Write(p[written:min(len(p), written+4<<10)])
		written += n
		if err != nil {
			return written, err
		}
		time.Sleep(2 * time.Millisecond)
	}
	return written, nil
}

func dialWithSlowUpload(t *testing.T, f fixture) *app {
	t.Helper()
	ctx := testContext(t)
	client := &http.Client{Transport: &http.Transport{DialContext: func(ctx context.Context, network, address string) (net.Conn, error) {
		conn, err := (&net.Dialer{}).DialContext(ctx, network, address)
		return slowUpload{conn}, err
	}}}
	conn, _, err := websocket.Dial(ctx, f.url, &websocket.DialOptions{
		HTTPClient: client,
		HTTPHeader: http.Header{"Authorization": {"Bearer " + testToken}},
	})
	if err != nil {
		t.Fatal(err)
	}
	conn.SetReadLimit(-1)
	t.Cleanup(func() { _ = conn.CloseNow() })
	return &app{t: t, conn: conn, ctx: ctx}
}

func TestASlowUploadCountsAsAnAnswerToPings(t *testing.T) {
	f := newFixture(t, func(c *host.Config) { c.PingInterval = 50 * time.Millisecond }, "cat")
	a := dialWithSlowUpload(t, f)
	outcome := startCall(a.ctx, f.host, "browser.screenshot.v1", `{}`)
	id := a.nextMessage()["id"].(string)
	a.conn.CloseRead(a.ctx) // reads in the background, which answers pings
	image := strings.Repeat("A", 2<<20)
	a.send(`{"type":"result","id":"` + id + `","output":"` + image + `"}`)
	if got := <-outcome; got.err != nil || string(got.output) != `"`+image+`"` {
		t.Fatalf("got %d bytes, error %v", len(got.output), got.err)
	}
}

// The iPhone app pings the host too, and reconnects when no answer comes.
func TestAnswersTheAppsPings(t *testing.T) {
	f := newFixture(t, nil, "cat")
	a := dial(t, f)
	a.conn.CloseRead(a.ctx) // reads in the background, which receives the pong
	if err := a.conn.Ping(a.ctx); err != nil {
		t.Fatalf("no pong: %v", err)
	}
}

func TestAnAppThatReceivesOutputSlowlyStaysConnected(t *testing.T) {
	f := newFixture(t, func(c *host.Config) { c.PingInterval = 100 * time.Millisecond }, "yes")
	server := httptest.NewUnstartedServer(f.host.Handler())
	server.Listener = slowLink{server.Listener}
	server.Start()
	t.Cleanup(server.Close)
	f.url = server.URL + "/v1/terminal"
	a := dial(t, f)
	a.send(`{"type":"resize","cols":80,"rows":24}`)
	for start := time.Now(); time.Since(start) < 1500*time.Millisecond; {
		if _, _, err := a.conn.Read(a.ctx); err != nil {
			t.Fatalf("dropped after %v: %v", time.Since(start), err)
		}
	}
}

func TestADeadAppIsDroppedWhileOutputTrickles(t *testing.T) {
	f := newFixture(t, func(c *host.Config) {
		c.PingInterval, c.WriteTimeout = 50*time.Millisecond, 100*time.Millisecond
	}, "sh", "-c", "while :; do echo working; sleep 0.01; done")
	a := dial(t, f)
	a.send(`{"type":"resize","cols":80,"rows":24}`) // then it never reads again
	waitUntil(t, "dropped", func() bool { return !f.host.Status().Connected })
}

func TestADeadAppIsDroppedWhileOutputFloods(t *testing.T) {
	f := newFixture(t, func(c *host.Config) {
		c.PingInterval, c.WriteTimeout = 50*time.Millisecond, 100*time.Millisecond
	}, "yes")
	a := dial(t, f)
	a.send(`{"type":"resize","cols":80,"rows":24}`)
	waitUntil(t, "dropped", func() bool { return !f.host.Status().Connected })
}

// slowLink accepts connections whose output waits in a queue that empties slowly, like a tunnel to a weak network.
type slowLink struct{ net.Listener }

func (l slowLink) Accept() (net.Conn, error) {
	conn, err := l.Listener.Accept()
	if err != nil {
		return nil, err
	}
	link := &linkConn{Conn: conn, queue: make(chan []byte, 64), closed: make(chan struct{})} // 64 x 4 KiB
	go link.deliver()
	return link, nil
}

type linkConn struct {
	net.Conn
	queue     chan []byte
	closed    chan struct{}
	closeOnce sync.Once
}

func (c *linkConn) Write(p []byte) (int, error) {
	for chunk := range slices.Chunk(p, 4<<10) {
		select {
		case c.queue <- bytes.Clone(chunk):
		case <-c.closed:
			return 0, net.ErrClosed
		}
	}
	return len(p), nil
}

func (c *linkConn) deliver() {
	for {
		select {
		case chunk := <-c.queue:
			time.Sleep(5 * time.Millisecond)
			_, _ = c.Conn.Write(chunk)
		case <-c.closed:
			return
		}
	}
}

func (c *linkConn) Close() error {
	c.closeOnce.Do(func() { close(c.closed) })
	return c.Conn.Close()
}
