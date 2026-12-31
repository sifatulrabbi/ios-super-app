package host_test

import (
	"context"
	"io"
	"log/slog"
	"net"
	"net/http"
	"sync"
	"testing"
	"testing/synctest"
	"time"

	"github.com/coder/websocket"

	"github.com/sifatulrabbi/ios-super-app/internal/terminal/host"
)

// Linux lets a send buffer grow to 4 MB, and a tunnel in front of the host can have such a buffer too. A write then
// waits until a third of it is free, over a minute at 20 KB/s. A ping waits its turn behind that write, and its pong
// comes back only after everything written before the ping has arrived, minutes later.
func TestAnAppOnASlowNetworkWithABigSendBufferStaysConnected(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		process := &fakeProcess{output: make([]byte, 4<<10), closed: make(chan struct{})}
		h, err := host.New(host.Config{ // the default durations, on the bubble's fake clock
			TokenSHA256: testTokenSHA256,
			Start:       func(host.Size) (host.Process, error) { return process, nil },
			NewID:       func() (string, error) { return "unused", nil },
			Logger:      slog.New(slog.DiscardHandler),
		})
		if err != nil {
			t.Fatal(err)
		}
		appEnd, hostEnd := net.Pipe()
		link := newBufferedLink(hostEnd, 4<<20, 20<<10)
		listener := &singleListener{conn: make(chan net.Conn, 1), closed: make(chan struct{})}
		listener.conn <- link
		server := &http.Server{Handler: h.Handler()}
		go func() { _ = server.Serve(listener) }()
		conn, _, err := websocket.Dial(context.Background(), "http://host/v1/terminal", &websocket.DialOptions{
			HTTPClient: &http.Client{Transport: &http.Transport{DialContext: func(context.Context, string, string) (net.Conn, error) { return appEnd, nil }}},
			HTTPHeader: http.Header{"Authorization": {"Bearer " + testToken}},
		})
		if err != nil {
			t.Fatal(err)
		}
		go func() {
			for {
				if _, _, err := conn.Read(context.Background()); err != nil {
					return
				}
			}
		}()

		time.Sleep(15 * time.Minute)
		if !h.Status().Connected {
			t.Error("the host dropped an app that was still receiving output")
		}

		_ = link.Close()
		_ = conn.CloseNow()
		_ = server.Close()
		time.Sleep(time.Minute) // lets every goroutine in the bubble finish
	})
}

// While input waits for a program that does not read, nothing reads the connection either, so only failing pings
// can show that the app is gone.
func TestADeadAppIsDroppedWhileItsInputWaits(t *testing.T) {
	f := newFixture(t, func(c *host.Config) {
		c.PingInterval = 50 * time.Millisecond
		c.Start = func(host.Size) (host.Process, error) { return &fakeProcess{closed: make(chan struct{})}, nil }
	})
	var socket *net.TCPConn
	client := &http.Client{Transport: &http.Transport{DialContext: func(ctx context.Context, network, address string) (net.Conn, error) {
		conn, err := (&net.Dialer{}).DialContext(ctx, network, address)
		socket, _ = conn.(*net.TCPConn)
		return conn, err
	}}}
	ctx := testContext(t)
	conn, _, err := websocket.Dial(ctx, f.url, &websocket.DialOptions{
		HTTPClient: client,
		HTTPHeader: http.Header{"Authorization": {"Bearer " + testToken}},
	})
	if err != nil {
		t.Fatal(err)
	}
	a := &app{t: t, conn: conn, ctx: ctx}
	a.send(`{"type":"resize","cols":80,"rows":24}`)
	for range 100 { // more than the host queues
		a.typeKeys("x")
	}
	time.Sleep(50 * time.Millisecond)
	_ = socket.SetLinger(0) // resets the connection
	_ = socket.Close()
	waitUntil(t, "dropped", func() bool { return !f.host.Status().Connected })
}

// fakeProcess repeats its output without end, or stays silent when it has none, and never reads its input.
type fakeProcess struct {
	output    []byte
	closed    chan struct{}
	closeOnce sync.Once
}

func (p *fakeProcess) Read(b []byte) (int, error) {
	if len(p.output) == 0 {
		<-p.closed
	}
	select {
	case <-p.closed:
		return 0, io.EOF
	default:
		return copy(b, p.output), nil
	}
}

func (p *fakeProcess) Write([]byte) (int, error) { <-p.closed; return 0, io.ErrClosedPipe }
func (p *fakeProcess) Resize(host.Size) error    { return nil }
func (p *fakeProcess) Wait() int                 { <-p.closed; return 0 }
func (p *fakeProcess) Close() error              { p.closeOnce.Do(func() { close(p.closed) }); return nil }

// bufferedLink sends at a fixed rate from a buffer. Like a Linux socket, a full buffer accepts more only once a
// third of it is free.
type bufferedLink struct {
	net.Conn
	limit, bytesPerSecond int

	mu     sync.Mutex
	change *sync.Cond
	buffer []byte
	closed bool
}

func newBufferedLink(conn net.Conn, limit, bytesPerSecond int) *bufferedLink {
	l := &bufferedLink{Conn: conn, limit: limit, bytesPerSecond: bytesPerSecond}
	l.change = sync.NewCond(&l.mu)
	go l.deliver()
	return l
}

func (l *bufferedLink) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	written := 0
	for written < len(p) {
		if len(l.buffer) == l.limit {
			for len(l.buffer) > l.limit*2/3 && !l.closed {
				l.change.Wait()
			}
		}
		if l.closed {
			return written, net.ErrClosed
		}
		n := min(l.limit-len(l.buffer), len(p)-written)
		l.buffer = append(l.buffer, p[written:written+n]...)
		written += n
	}
	return written, nil
}

func (l *bufferedLink) deliver() {
	for {
		time.Sleep(100 * time.Millisecond)
		l.mu.Lock()
		if l.closed {
			l.mu.Unlock()
			return
		}
		n := min(len(l.buffer), l.bytesPerSecond/10)
		chunk := l.buffer[:n:n]
		l.buffer = l.buffer[n:]
		l.change.Broadcast()
		l.mu.Unlock()
		if len(chunk) > 0 { // net.Pipe passes empty writes on, and a reader gives up after 100 of them
			_, _ = l.Conn.Write(chunk)
		}
	}
}

func (l *bufferedLink) Close() error {
	l.mu.Lock()
	l.closed = true
	l.change.Broadcast()
	l.mu.Unlock()
	return l.Conn.Close()
}

// singleListener accepts one connection and then waits.
type singleListener struct {
	conn      chan net.Conn
	closed    chan struct{}
	closeOnce sync.Once
}

func (l *singleListener) Accept() (net.Conn, error) {
	select {
	case conn := <-l.conn:
		return conn, nil
	case <-l.closed:
		return nil, net.ErrClosed
	}
}

func (l *singleListener) Close() error   { l.closeOnce.Do(func() { close(l.closed) }); return nil }
func (l *singleListener) Addr() net.Addr { return &net.TCPAddr{} }
