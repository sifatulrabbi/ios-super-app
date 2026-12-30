package cli_test

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"

	"github.com/sifatulrabbi/ios-super-app/internal/ids"
	"github.com/sifatulrabbi/ios-super-app/internal/terminal/bridge"
	"github.com/sifatulrabbi/ios-super-app/internal/terminal/cli"
	"github.com/sifatulrabbi/ios-super-app/internal/terminal/host"
	"github.com/sifatulrabbi/ios-super-app/internal/terminal/ptyproc"
)

// The whole path: command line, Unix socket, host, WebSocket, app, and back.
func TestTheCommandReachesTheAppThroughTheHost(t *testing.T) {
	const token = "test-token"
	tokenHash := sha256.Sum256([]byte(token))
	terminalHost, err := host.New(host.Config{
		TokenSHA256: hex.EncodeToString(tokenHash[:]),
		Start:       ptyproc.Command{Args: []string{"cat"}, Env: os.Environ()}.Start,
		NewID:       func() (string, error) { return ids.New(time.Now()) },
		Logger:      slog.New(slog.DiscardHandler),
	})
	if err != nil {
		t.Fatal(err)
	}
	appServer := httptest.NewServer(terminalHost.Handler())
	defer appServer.Close()
	dir, err := os.MkdirTemp("/tmp", "superapp")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(dir)
	socket := filepath.Join(dir, "bridge.sock")
	listener, err := bridge.Listen(socket)
	if err != nil {
		t.Fatal(err)
	}
	bridgeServer := &http.Server{Handler: bridge.Handler(terminalHost)}
	go func() { _ = bridgeServer.Serve(listener) }()
	defer bridgeServer.Close()

	superapp := func(args ...string) (int, string, string) {
		var stdout, stderr bytes.Buffer
		code := cli.Run(t.Context(), args, cli.Env{App: bridge.NewClient(socket), Stdout: &stdout, Stderr: &stderr, Home: dir, Now: time.Now})
		return code, stdout.String(), stderr.String()
	}
	if code, _, stderr := superapp("browser", "tabs"); code != 1 || !strings.HasPrefix(stderr, "error: app_not_connected: ") {
		t.Fatalf("without an app: exit %d, %s", code, stderr)
	}

	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	conn, _, err := websocket.Dial(ctx, appServer.URL+"/v1/terminal", &websocket.DialOptions{HTTPHeader: http.Header{"Authorization": {"Bearer " + token}}})
	if err != nil {
		t.Fatal(err)
	}
	defer conn.CloseNow()
	go func() {
		for {
			kind, data, err := conn.Read(ctx)
			if err != nil {
				return
			}
			var call struct {
				ID, Capability string
				Input          struct{ Ref int }
			}
			if kind != websocket.MessageText || json.Unmarshal(data, &call) != nil {
				continue
			}
			answer := `"output":{"tabID":"T1","title":"After the click","url":null}`
			if call.Capability != "browser.click.v1" || call.Input.Ref != 4 {
				answer = `"error":{"code":"failed","message":"noSuchElement"}`
			}
			_ = conn.Write(ctx, websocket.MessageText, []byte(`{"type":"result","id":"`+call.ID+`",`+answer+`}`))
		}
	}()
	for !terminalHost.Status().Connected {
		time.Sleep(5 * time.Millisecond)
	}
	if code, stdout, stderr := superapp("browser", "click", "4"); code != 0 || stdout != "title: After the click\ntab: T1\n" {
		t.Fatalf("exit %d, %q, %s", code, stdout, stderr)
	}
	if code, _, stderr := superapp("browser", "click", "5"); code != 1 || stderr != "error: failed: noSuchElement\n" {
		t.Fatalf("exit %d, %s", code, stderr)
	}
}
