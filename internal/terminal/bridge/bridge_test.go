package bridge_test

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"github.com/sifatulrabbi/ios-super-app/internal/terminal"
	"github.com/sifatulrabbi/ios-super-app/internal/terminal/bridge"
)

type fakeApp struct {
	status terminal.Status
	call   func(ctx context.Context, capability string, input json.RawMessage) (json.RawMessage, error)
}

func (a fakeApp) Status() terminal.Status { return a.status }

func (a fakeApp) Call(ctx context.Context, capability string, input json.RawMessage) (json.RawMessage, error) {
	return a.call(ctx, capability, input)
}

func answer(output string, err error) fakeApp {
	return fakeApp{call: func(context.Context, string, json.RawMessage) (json.RawMessage, error) {
		return json.RawMessage(output), err
	}}
}

func post(app bridge.App, body string) *httptest.ResponseRecorder {
	recorder := httptest.NewRecorder()
	bridge.Handler(app).ServeHTTP(recorder, httptest.NewRequest(http.MethodPost, "/call", strings.NewReader(body)))
	return recorder
}

func TestCallAnswers(t *testing.T) {
	for name, test := range map[string]struct {
		app    bridge.App
		body   string
		status int
		want   string
	}{
		"output":        {answer(`{"text":"a < b & c"}`, nil), `{"capability":"x"}`, 200, `{"output":{"text":"a < b & c"}}`},
		"null output":   {answer(`null`, nil), `{"capability":"x"}`, 200, `{"output":null}`},
		"app error":     {answer("", &terminal.Error{Code: "failed", Message: "noSuchElement"}), `{"capability":"x"}`, 422, `{"error":{"code":"failed","message":"noSuchElement"}}`},
		"no app":        {answer("", terminal.ErrNotConnected), `{"capability":"x"}`, 503, `"code":"app_not_connected"`},
		"other error":   {answer("", errors.New("secret detail")), `{"capability":"x"}`, 500, `"code":"internal_error"`},
		"no capability": {answer(`{}`, nil), `{"input":{}}`, 400, `"code":"invalid_request"`},
		"bad timeout":   {answer(`{}`, nil), `{"capability":"x","timeoutSeconds":-1}`, 400, `"code":"invalid_request"`},
		"not JSON":      {answer(`{}`, nil), `nope`, 400, `"code":"invalid_request"`},
	} {
		t.Run(name, func(t *testing.T) {
			got := post(test.app, test.body)
			if got.Code != test.status || !strings.Contains(got.Body.String(), test.want) {
				t.Fatalf("got %d %s", got.Code, got.Body)
			}
			if strings.Contains(got.Body.String(), "secret detail") {
				t.Fatal("an internal error's text reached the caller")
			}
		})
	}
}

func TestCallTimeouts(t *testing.T) {
	for name, test := range map[string]struct {
		field string
		want  time.Duration
	}{
		"default":  {"", 60 * time.Second},
		"chosen":   {`,"timeoutSeconds":5`, 5 * time.Second},
		"at most":  {`,"timeoutSeconds":9999`, 300 * time.Second},
		"overflow": {`,"timeoutSeconds":1e300`, 300 * time.Second},
	} {
		t.Run(name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				silent := fakeApp{call: func(ctx context.Context, _ string, _ json.RawMessage) (json.RawMessage, error) {
					<-ctx.Done()
					return nil, ctx.Err()
				}}
				started := time.Now()
				got := post(silent, `{"capability":"x"`+test.field+`}`)
				if got.Code != http.StatusGatewayTimeout || !strings.Contains(got.Body.String(), `"code":"timeout"`) {
					t.Fatalf("got %d %s", got.Code, got.Body)
				}
				if elapsed := time.Since(started); elapsed != test.want {
					t.Fatalf("timed out after %s, want %s", elapsed, test.want)
				}
			})
		})
	}
}

// socketPath is short, because a Unix socket path has a limit near 104 bytes that t.TempDir can pass.
func socketPath(t *testing.T) string {
	t.Helper()
	dir, err := os.MkdirTemp("/tmp", "bridge")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	return filepath.Join(dir, "sub", "bridge.sock")
}

func TestClientOverTheSocket(t *testing.T) {
	path := socketPath(t)
	client := bridge.NewClient(path)
	var callError *terminal.Error
	if _, err := client.Status(t.Context()); !errors.As(err, &callError) || callError.Code != bridge.CodeHostUnavailable {
		t.Fatalf("without a host: %v", err)
	}

	// A socket left by a killed process.
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		t.Fatal(err)
	}
	stale, err := net.ListenUnix("unix", &net.UnixAddr{Name: path, Net: "unix"})
	if err != nil {
		t.Fatal(err)
	}
	stale.SetUnlinkOnClose(false)
	_ = stale.Close()

	listener, err := bridge.Listen(path)
	if err != nil {
		t.Fatal(err)
	}
	if info, err := os.Stat(path); err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("socket mode %v, %v", info.Mode(), err)
	}
	server := &http.Server{Handler: bridge.Handler(fakeApp{
		status: terminal.Status{Connected: true, Capabilities: []string{"echo"}},
		call: func(_ context.Context, capability string, input json.RawMessage) (json.RawMessage, error) {
			if capability != "echo" {
				return nil, &terminal.Error{Code: "not_allowed", Message: capability}
			}
			return input, nil
		},
	})}
	go func() { _ = server.Serve(listener) }()
	t.Cleanup(func() { _ = server.Close() })

	if status, err := client.Status(t.Context()); err != nil || !status.Connected || len(status.Capabilities) != 1 {
		t.Fatalf("status %+v, %v", status, err)
	}
	if output, err := client.Call(t.Context(), "echo", json.RawMessage(`{"a":"<b>"}`)); err != nil || !json.Valid(output) {
		t.Fatalf("output %s, %v", output, err)
	}
	if _, err := client.Call(t.Context(), "other", json.RawMessage(`{}`)); !errors.As(err, &callError) || callError.Code != "not_allowed" {
		t.Fatalf("got %v", err)
	}
}

func TestListenKeepsAFileThatIsNotASocket(t *testing.T) {
	path := filepath.Join(t.TempDir(), "file")
	if err := os.WriteFile(path, []byte("mine"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := bridge.Listen(path); err == nil {
		t.Fatal("Listen replaced a regular file")
	}
}
