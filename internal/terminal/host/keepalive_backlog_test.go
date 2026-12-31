package host_test

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"

	"github.com/coder/websocket"

	"github.com/sifatulrabbi/ios-super-app/internal/terminal/host"
)

// slowApp is an app behind a link with a send buffer. The default durations run on the bubble's fake clock.
type slowApp struct {
	host   *host.Host
	conn   *websocket.Conn
	toApp  *bufferedLink
	toHost *bufferedLink
	calls  func() []string // the capabilities of the calls that arrived
}

// withSlowApp connects an app that reads everything and, if pings is set, pings every 30 s like the iPhone app.
func withSlowApp(t *testing.T, newProcess func() host.Process, buffer, bytesPerSecond int, pings bool, check func(*testing.T, slowApp)) {
	synctest.Test(t, func(t *testing.T) {
		var calls atomic.Int64
		process := newProcess() // here, because the fake clock waits only for the bubble's own channels
		h, err := host.New(host.Config{
			TokenSHA256: testTokenSHA256,
			Start:       func(host.Size) (host.Process, error) { return process, nil },
			NewID:       func() (string, error) { return strconv.FormatInt(calls.Add(1), 10), nil },
			Logger:      slog.New(slog.DiscardHandler),
		})
		if err != nil {
			t.Fatal(err)
		}
		appEnd, hostEnd := net.Pipe()
		toApp, toHost := newBufferedLink(hostEnd, buffer, bytesPerSecond), newBufferedLink(appEnd, 1<<20, bytesPerSecond)
		listener := &singleListener{conn: make(chan net.Conn, 1), closed: make(chan struct{})}
		listener.conn <- toApp
		server := &http.Server{Handler: h.Handler()}
		go func() { _ = server.Serve(listener) }()
		conn, _, err := websocket.Dial(context.Background(), "http://host/v1/terminal", &websocket.DialOptions{
			HTTPClient: &http.Client{Transport: &http.Transport{DialContext: func(context.Context, string, string) (net.Conn, error) { return toHost, nil }}},
			HTTPHeader: http.Header{"Authorization": {"Bearer " + testToken}},
		})
		if err != nil {
			t.Fatal(err)
		}
		conn.SetReadLimit(-1)
		var mu sync.Mutex
		var arrived []string
		go func() {
			for {
				kind, data, err := conn.Read(context.Background())
				if err != nil {
					return
				}
				var call struct{ Capability string }
				if kind == websocket.MessageText && json.Unmarshal(data, &call) == nil {
					mu.Lock()
					arrived = append(arrived, call.Capability)
					mu.Unlock()
				}
			}
		}()
		if pings {
			go func() {
				for conn.Ping(context.Background()) == nil {
					time.Sleep(30 * time.Second)
				}
			}()
		}
		time.Sleep(3 * time.Second)

		check(t, slowApp{host: h, conn: conn, toApp: toApp, toHost: toHost, calls: func() []string {
			mu.Lock()
			defer mu.Unlock()
			return slices.Clone(arrived)
		}})

		_ = toApp.Close()
		_ = toHost.Close()
		_ = conn.CloseNow()
		_ = server.Close()
		time.Sleep(6 * time.Minute) // lets every goroutine in the bubble finish
	})
}

// The app's own ping needs an answer while a write waits for a full buffer, and that can take over a minute.
func TestASlowAppThatPingsStaysConnectedThroughNonstopOutput(t *testing.T) {
	for name, link := range map[string]struct{ buffer, bytesPerSecond int }{
		"behind a tunnel's 4 MB buffer": {4 << 20, 20 << 10},
		"behind the host's own buffer":  {256 << 10, 12 << 10},
		"behind a tunnel, at 100 KB/s":  {4 << 20, 100 << 10},
	} {
		t.Run(name, func(t *testing.T) {
			flood := func() host.Process {
				return &fakeProcess{output: make([]byte, 4<<10), closed: make(chan struct{})}
			}
			withSlowApp(t, flood, link.buffer, link.bytesPerSecond, true, func(t *testing.T, app slowApp) {
				time.Sleep(15 * time.Minute)
				if !app.host.Status().Connected {
					t.Error("the host dropped an app that was still receiving output")
				}
			})
		})
	}
}

// When a long output ends, up to 205 s of it can still be on the way, and every pong waits behind it.
func TestASlowAppStaysConnectedWhileTheRestOfTheOutputArrives(t *testing.T) {
	for _, size := range []int{5 << 20, 8 << 20, 13 << 20} {
		t.Run(strconv.Itoa(size>>20)+" MB", func(t *testing.T) {
			withSlowApp(t, newBurst(size), 4<<20, 20<<10, false, func(t *testing.T, app slowApp) {
				time.Sleep(20 * time.Minute)
				if !app.host.Status().Connected {
					t.Error("the host dropped an app that was still receiving output")
				}
			})
		})
	}
}

// A write's timeout must not run while the write waits for earlier ones.
func TestASlowAppStaysConnectedThroughManyCallsAtOnce(t *testing.T) {
	withSlowApp(t, newBurst(0), 256<<10, 20<<10, false, func(t *testing.T, app slowApp) {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
		defer cancel()
		for range 4 {
			go func() {
				_, _ = app.host.Call(ctx, "any", json.RawMessage(`"`+strings.Repeat("a", 1<<20)+`"`))
			}()
		}
		time.Sleep(6 * time.Minute)
		if !app.host.Status().Connected {
			t.Error("the host dropped an app that was still receiving calls")
		}
	})
}

// An app must not act on a call after its caller gave up.
func TestACallWhoseCallerGaveUpWhileItWaitedIsNotSent(t *testing.T) {
	withSlowApp(t, newBurst(0), 256<<10, 20<<10, false, func(t *testing.T, app slowApp) {
		first, cancelFirst := context.WithTimeout(context.Background(), 5*time.Minute)
		defer cancelFirst()
		go func() { _, _ = app.host.Call(first, "first", json.RawMessage(`"`+strings.Repeat("a", 1<<20)+`"`)) }()
		time.Sleep(time.Second) // the first call now fills the connection for most of a minute
		second, cancelSecond := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancelSecond()
		if _, err := app.host.Call(second, "second", json.RawMessage(`{}`)); !errors.Is(err, context.DeadlineExceeded) {
			t.Errorf("got %v", err)
		}
		time.Sleep(5 * time.Minute)
		if got := app.calls(); !slices.Equal(got, []string{"first"}) {
			t.Errorf("the app got the calls %q", got)
		}
		if !app.host.Status().Connected {
			t.Error("the host dropped the app")
		}
	})
}

// Time for output on its way must not keep a dead app forever.
func TestADeadAppIsDroppedInTime(t *testing.T) {
	for name, c := range map[string]struct {
		output          int
		delivery, limit time.Duration // the links stall after delivery
	}{
		"nothing on its way": {0, 0, 2 * time.Minute},
		"5 MB that arrived":  {5 << 20, 5 * time.Minute, 2 * time.Minute}, // 256 s at 20 KB/s
		"3 MB on its way":    {3 << 20, 0, 6 * time.Minute},
		"30 MB on its way":   {30 << 20, 0, 8 * time.Minute}, // in a tunnel that takes everything
	} {
		t.Run(name, func(t *testing.T) {
			withSlowApp(t, newBurst(c.output), 40<<20, 20<<10, true, func(t *testing.T, app slowApp) {
				time.Sleep(c.delivery)
				if !app.host.Status().Connected {
					t.Error("dropped before the links stalled")
				}
				app.toApp.stall()
				app.toHost.stall()
				time.Sleep(c.limit)
				if app.host.Status().Connected {
					t.Errorf("still connected after %v", c.limit)
				}
			})
		})
	}
}

// burst writes some output and is silent from then on.
type burst struct {
	*fakeProcess
	left int
}

func newBurst(size int) func() host.Process {
	return func() host.Process {
		return &burst{fakeProcess: &fakeProcess{closed: make(chan struct{})}, left: size}
	}
}

func (p *burst) Read(b []byte) (int, error) {
	if p.left == 0 {
		<-p.closed
		return 0, io.EOF
	}
	n := min(4<<10, p.left)
	p.left -= n
	return n, nil
}

// stall takes what is written but delivers nothing from now on, like a network that went away.
func (l *bufferedLink) stall() {
	l.mu.Lock()
	l.bytesPerSecond = 0
	l.mu.Unlock()
}
