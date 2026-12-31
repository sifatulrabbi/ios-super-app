package host_test

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"

	"github.com/sifatulrabbi/ios-super-app/internal/ids"
	"github.com/sifatulrabbi/ios-super-app/internal/terminal"
	"github.com/sifatulrabbi/ios-super-app/internal/terminal/host"
	"github.com/sifatulrabbi/ios-super-app/internal/terminal/ptyproc"
)

const (
	testToken = "test-token-test-token-test-token-test-token"
	// As the Makefile makes it: printf %s <token> | openssl dgst -sha256 -r
	testTokenSHA256 = "e22026429bb9be96ff1bd93fceec94614b388a04cbfa8d3619b6fe8b5abe25d4"
)

// logBuffer is a bytes.Buffer that handler goroutines and the test may share.
type logBuffer struct {
	mu     sync.Mutex
	buffer bytes.Buffer
}

func (l *logBuffer) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.buffer.Write(p)
}

func (l *logBuffer) String() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.buffer.String()
}

type fixture struct {
	host *host.Host
	url  string
	logs *logBuffer
}

// newFixture serves a host whose terminal runs the given command on a real pseudo-terminal.
func newFixture(t *testing.T, change func(*host.Config), command ...string) fixture {
	t.Helper()
	logs := &logBuffer{}
	cfg := host.Config{
		TokenSHA256: testTokenSHA256,
		Start:       ptyproc.Command{Args: command, Dir: t.TempDir(), Env: append(os.Environ(), "TERM=xterm-256color")}.Start,
		NewID:       func() (string, error) { return ids.New(time.Now()) },
		Logger:      slog.New(slog.NewJSONHandler(logs, nil)),
	}
	if change != nil {
		change(&cfg)
	}
	h, err := host.New(cfg)
	if err != nil {
		t.Fatal(err)
	}
	server := httptest.NewServer(h.Handler())
	t.Cleanup(func() {
		h.Close(testContext(t))
		server.Close()
	})
	return fixture{host: h, url: server.URL + "/v1/terminal", logs: logs}
}

// testContext outlives t.Context, which is already cancelled when cleanups run.
func testContext(t *testing.T) context.Context {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	t.Cleanup(cancel)
	return ctx
}

// app is a client that behaves like the iPhone app.
type app struct {
	t    *testing.T
	conn *websocket.Conn
	ctx  context.Context
}

func dial(t *testing.T, f fixture) *app {
	t.Helper()
	ctx := testContext(t)
	conn, _, err := websocket.Dial(ctx, f.url, &websocket.DialOptions{
		HTTPHeader:   http.Header{"Authorization": {"Bearer " + testToken}},
		Subprotocols: []string{host.Subprotocol},
	})
	if err != nil {
		t.Fatal(err)
	}
	conn.SetReadLimit(-1)
	t.Cleanup(func() { _ = conn.CloseNow() })
	return &app{t: t, conn: conn, ctx: ctx}
}

func (a *app) send(message string) {
	a.t.Helper()
	if err := a.conn.Write(a.ctx, websocket.MessageText, []byte(message)); err != nil {
		a.t.Fatal(err)
	}
}

func (a *app) typeKeys(keys string) {
	a.t.Helper()
	if err := a.conn.Write(a.ctx, websocket.MessageBinary, []byte(keys)); err != nil {
		a.t.Fatal(err)
	}
}

// waitOutput reads terminal bytes until they contain want.
func (a *app) waitOutput(want string) {
	a.t.Helper()
	var output strings.Builder
	for !strings.Contains(output.String(), want) {
		kind, data, err := a.conn.Read(a.ctx)
		if err != nil {
			a.t.Fatalf("no %q in %q: %v", want, output.String(), err)
		}
		if kind == websocket.MessageBinary {
			output.Write(data)
		}
	}
}

// nextMessage reads the next text frame and skips terminal output.
func (a *app) nextMessage() map[string]any {
	a.t.Helper()
	for {
		kind, data, err := a.conn.Read(a.ctx)
		if err != nil {
			a.t.Fatal(err)
		}
		if kind == websocket.MessageText {
			var message map[string]any
			if err := json.Unmarshal(data, &message); err != nil {
				a.t.Fatal(err)
			}
			return message
		}
	}
}

func (a *app) waitClose() websocket.StatusCode {
	a.t.Helper()
	for {
		if _, _, err := a.conn.Read(a.ctx); err != nil {
			return websocket.CloseStatus(err)
		}
	}
}

func waitUntil(t *testing.T, what string, condition func() bool) {
	t.Helper()
	for deadline := time.Now().Add(5 * time.Second); !condition(); time.Sleep(5 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatal("timed out waiting: " + what)
		}
	}
}

type callOutcome struct {
	output json.RawMessage
	err    error
}

func startCall(ctx context.Context, h *host.Host, capability, input string) <-chan callOutcome {
	outcome := make(chan callOutcome, 1)
	go func() {
		output, err := h.Call(ctx, capability, json.RawMessage(input))
		outcome <- callOutcome{output, err}
	}()
	return outcome
}

func TestRefusesBeforeUpgradingWithoutTheToken(t *testing.T) {
	f := newFixture(t, nil, "cat")
	for name, header := range map[string]string{
		"none": "", "wrong": "Bearer wrong-token", "bare": testToken, "other scheme": "Basic " + testToken, "empty": "Bearer ",
		"the hash itself": "Bearer " + testTokenSHA256,
	} {
		t.Run(name, func(t *testing.T) {
			_, response, err := websocket.Dial(testContext(t), f.url, &websocket.DialOptions{HTTPHeader: http.Header{"Authorization": {header}}})
			if err == nil || response == nil || response.StatusCode != http.StatusUnauthorized {
				t.Fatalf("want 401, got response %v, error %v", response, err)
			}
		})
	}
	if logs := f.logs.String(); strings.Contains(logs, testToken) || strings.Contains(logs, "wrong-token") {
		t.Fatal("a token reached the logs")
	}
}

func TestRefusesToStartWithoutAValidTokenHash(t *testing.T) {
	for _, hash := range []string{"", testToken, testTokenSHA256[:62], testTokenSHA256 + "00", "zz" + testTokenSHA256[2:]} {
		_, err := host.New(host.Config{
			TokenSHA256: hash,
			Start:       func(host.Size) (host.Process, error) { return nil, errors.New("unused") },
			NewID:       func() (string, error) { return "", errors.New("unused") },
			Logger:      slog.New(slog.DiscardHandler),
		})
		if err == nil {
			t.Fatalf("hash %q was accepted", hash)
		}
	}
}

func TestHealthzNeedsNoToken(t *testing.T) {
	f := newFixture(t, nil, "cat")
	response, err := http.Get(strings.TrimSuffix(f.url, "/v1/terminal") + "/healthz")
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	body, _ := io.ReadAll(response.Body)
	if response.StatusCode != http.StatusOK || string(body) != "ok" {
		t.Fatalf("got %d %q", response.StatusCode, body)
	}
}

func TestAcceptsAClientWithoutTheSubprotocolAndEchoesAnOfferedOne(t *testing.T) {
	f := newFixture(t, nil, "cat")
	if got := dial(t, f).conn.Subprotocol(); got != host.Subprotocol {
		t.Fatalf("subprotocol %q", got)
	}
	conn, _, err := websocket.Dial(testContext(t), f.url, &websocket.DialOptions{HTTPHeader: http.Header{"Authorization": {"Bearer " + testToken}}})
	if err != nil {
		t.Fatal(err)
	}
	_ = conn.CloseNow()
}

func TestTerminalRoundTripAtTheAppsSize(t *testing.T) {
	f := newFixture(t, nil, "sh", "-c", "stty size; exec cat")
	a := dial(t, f)
	a.send(`{"type":"hello","app":"iossuperapp","capabilities":["browser.open-url.v1"]}`)
	a.send(`{"type":"resize","cols":101,"rows":37}`)
	a.waitOutput("37 101")
	a.typeKeys("marco polo\n")
	a.waitOutput("marco polo")
	if strings.Contains(f.logs.String(), "marco") {
		t.Fatal("terminal contents reached the logs")
	}
}

func TestLaterResizeReachesTheTerminal(t *testing.T) {
	f := newFixture(t, nil, "sh", "-c", "trap 'stty size' WINCH; echo ready; while :; do sleep 0.05; done")
	a := dial(t, f)
	a.send(`{"type":"resize","cols":80,"rows":24}`)
	a.waitOutput("ready")
	a.send(`{"type":"resize","cols":0,"rows":-3}`) // ignored
	a.send(`{"type":"resize","cols":90,"rows":30}`)
	a.waitOutput("30 90")
}

func TestStartsAtTheDefaultSizeWhenNoResizeArrives(t *testing.T) {
	f := newFixture(t, func(c *host.Config) { c.FirstResizeWait = 20 * time.Millisecond }, "sh", "-c", "stty size; exec cat")
	dial(t, f).waitOutput("24 80")
}

func TestIgnoresUnknownAndMalformedText(t *testing.T) {
	f := newFixture(t, nil, "cat")
	a := dial(t, f)
	for _, message := range []string{`{"type":"from-the-future","x":1}`, `not json`, `[]`, `{"type":"result","id":"unknown","output":{}}`} {
		a.send(message)
	}
	a.send(`{"type":"resize","cols":80,"rows":24}`)
	a.typeKeys("still here\n")
	a.waitOutput("still here")
}

func TestReportsTheExitCodeAndClosesNormally(t *testing.T) {
	f := newFixture(t, nil, "sh", "-c", "echo bye; exit 7")
	a := dial(t, f)
	a.send(`{"type":"resize","cols":80,"rows":24}`)
	a.waitOutput("bye")
	if message := a.nextMessage(); message["type"] != "exit" || message["code"] != float64(7) {
		t.Fatalf("got %v", message)
	}
	if code := a.waitClose(); code != websocket.StatusNormalClosure {
		t.Fatalf("closed with %d", code)
	}
	waitUntil(t, "disconnected", func() bool { return !f.host.Status().Connected })
}

func TestClosesWithAnErrorWhenTheTerminalCannotStart(t *testing.T) {
	f := newFixture(t, nil, "/does/not/exist")
	a := dial(t, f)
	a.send(`{"type":"resize","cols":80,"rows":24}`)
	if code := a.waitClose(); code != websocket.StatusInternalError {
		t.Fatalf("closed with %d", code)
	}
}

func TestANewConnectionReplacesTheOldOne(t *testing.T) {
	f := newFixture(t, nil, "cat")
	first := dial(t, f)
	first.send(`{"type":"hello","capabilities":["first"]}`)
	first.send(`{"type":"resize","cols":80,"rows":24}`)
	waitUntil(t, "first hello", func() bool { return len(f.host.Status().Capabilities) == 1 })
	pending := startCall(testContext(t), f.host, "first", `{}`)
	first.nextMessage()

	second := dial(t, f)
	second.send(`{"type":"hello","capabilities":["second","third"]}`)
	second.send(`{"type":"resize","cols":80,"rows":24}`)
	if code := first.waitClose(); code != host.StatusReplaced {
		t.Fatalf("the first connection closed with %d", code)
	}
	if outcome := <-pending; !errors.Is(outcome.err, terminal.ErrNotConnected) {
		t.Fatalf("the first app's pending call got %v", outcome.err)
	}
	second.typeKeys("second\n")
	second.waitOutput("second")
	if status := f.host.Status(); !status.Connected || len(status.Capabilities) != 2 {
		t.Fatalf("status %+v", status)
	}
}

func TestClosesOnABinaryFrameOverTheLimit(t *testing.T) {
	f := newFixture(t, nil, "cat")
	a := dial(t, f)
	a.typeKeys(strings.Repeat("x", 1<<20+1))
	if code := a.waitClose(); code != websocket.StatusMessageTooBig {
		t.Fatalf("closed with %d", code)
	}
}

func TestPingsAndDropsASilentApp(t *testing.T) {
	quick := func(c *host.Config) { c.PingInterval = 20 * time.Millisecond }
	f := newFixture(t, quick, "cat")
	dial(t, f) // it never reads, so it never answers a ping
	waitUntil(t, "connected", func() bool { return f.host.Status().Connected })
	waitUntil(t, "dropped", func() bool { return !f.host.Status().Connected })

	answering := dial(t, f)
	answering.conn.CloseRead(answering.ctx) // reads in the background, which answers pings
	time.Sleep(200 * time.Millisecond)
	if !f.host.Status().Connected {
		t.Fatal("an app that answers pings was dropped")
	}
}

func TestCallReachesTheAppAndReturnsItsOutput(t *testing.T) {
	f := newFixture(t, nil, "cat")
	a := dial(t, f)
	a.send(`{"type":"hello","capabilities":["browser.open-url.v1"]}`)
	waitUntil(t, "hello", func() bool { return len(f.host.Status().Capabilities) == 1 })
	outcome := startCall(testContext(t), f.host, "browser.open-url.v1", `{"url":"https://example.com"}`)
	call := a.nextMessage()
	id, _ := call["id"].(string)
	if normalized, err := ids.Normalize(id); err != nil || normalized != id {
		t.Fatalf("the call id %q is not a canonical ULID", id)
	}
	if call["type"] != "call" || call["capability"] != "browser.open-url.v1" || call["input"].(map[string]any)["url"] != "https://example.com" {
		t.Fatalf("got %v", call)
	}
	// Bigger than the binary limit, like a screenshot.
	big := strings.Repeat("A", 3<<20)
	a.send(`{"type":"result","id":"` + id + `","output":{"data":"` + big + `"}}`)
	if got := <-outcome; got.err != nil || string(got.output) != `{"data":"`+big+`"}` {
		t.Fatalf("got %d bytes, error %v", len(got.output), got.err)
	}
}

// Escaped, each of these takes six bytes, and a call within the limit could grow past what a slow connection carries.
func TestACallIsSentWithoutHTMLEscaping(t *testing.T) {
	f := newFixture(t, nil, "cat")
	a := dial(t, f)
	waitUntil(t, "connected", func() bool { return f.host.Status().Connected })
	const input = `{"text":"<b>a&b</b>"}`
	startCall(testContext(t), f.host, "browser.type-text.v1", input)
	for {
		kind, data, err := a.conn.Read(a.ctx)
		if err != nil {
			t.Fatal(err)
		}
		if kind != websocket.MessageText {
			continue
		}
		if !strings.Contains(string(data), input) {
			t.Fatalf("the app got %s", data)
		}
		return
	}
}

func TestConcurrentCallsGetTheirOwnAnswers(t *testing.T) {
	f := newFixture(t, nil, "cat")
	a := dial(t, f)
	waitUntil(t, "connected", func() bool { return f.host.Status().Connected })
	outcomes := map[string]<-chan callOutcome{}
	for _, name := range []string{"one", "two", "three"} {
		outcomes[name] = startCall(testContext(t), f.host, name, `{}`)
	}
	var calls []map[string]any
	for range outcomes {
		calls = append(calls, a.nextMessage())
	}
	for i := len(calls) - 1; i >= 0; i-- { // answered in another order than asked
		a.send(`{"type":"result","id":"` + calls[i]["id"].(string) + `","output":"` + calls[i]["capability"].(string) + `"}`)
	}
	for name, outcome := range outcomes {
		if got := <-outcome; got.err != nil || string(got.output) != `"`+name+`"` {
			t.Fatalf("%s got %s, %v", name, got.output, got.err)
		}
	}
}

func TestCallReturnsTheAppsError(t *testing.T) {
	f := newFixture(t, nil, "cat")
	a := dial(t, f)
	waitUntil(t, "connected", func() bool { return f.host.Status().Connected })
	outcome := startCall(testContext(t), f.host, "browser.click.v1", `{}`)
	id := a.nextMessage()["id"].(string)
	a.send(`{"type":"result","id":"` + id + `","error":{"code":"failed","message":"noSuchElement"}}`)
	var appError *terminal.Error
	if got := <-outcome; !errors.As(got.err, &appError) || appError.Code != "failed" || appError.Message != "noSuchElement" {
		t.Fatalf("got %v", got.err)
	}
}

func TestCallTimesOutAndIgnoresTheLateAnswer(t *testing.T) {
	f := newFixture(t, nil, "cat")
	a := dial(t, f)
	waitUntil(t, "connected", func() bool { return f.host.Status().Connected })
	ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer cancel()
	outcome := startCall(ctx, f.host, "slow", `{}`)
	id := a.nextMessage()["id"].(string)
	if got := <-outcome; !errors.Is(got.err, context.DeadlineExceeded) {
		t.Fatalf("got %v", got.err)
	}
	a.send(`{"type":"result","id":"` + id + `","output":{}}`)
	next := startCall(testContext(t), f.host, "next", `{}`)
	a.send(`{"type":"result","id":"` + a.nextMessage()["id"].(string) + `","output":{"ok":true}}`)
	if got := <-next; got.err != nil || string(got.output) != `{"ok":true}` {
		t.Fatalf("got %s, %v", got.output, got.err)
	}
}

func TestCallFailsWithoutAnAppAndWhenItDisconnects(t *testing.T) {
	f := newFixture(t, nil, "cat")
	if _, err := f.host.Call(testContext(t), "any", json.RawMessage(`{}`)); !errors.Is(err, terminal.ErrNotConnected) {
		t.Fatalf("got %v", err)
	}
	a := dial(t, f)
	waitUntil(t, "connected", func() bool { return f.host.Status().Connected })
	outcome := startCall(testContext(t), f.host, "any", `{}`)
	a.nextMessage()
	_ = a.conn.CloseNow()
	if got := <-outcome; !errors.Is(got.err, terminal.ErrNotConnected) {
		t.Fatalf("got %v", got.err)
	}
}
