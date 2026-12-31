// Package bridge is the HTTP API on a Unix socket through which the superapp command reaches the connected app.
// It holds both ends: the handler terminal-host serves and the client the command uses.
package bridge

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"time"

	"github.com/sifatulrabbi/ios-super-app/internal/terminal"
)

const (
	// EnvVar names the socket's path in the shell's environment.
	EnvVar = "SUPERAPP_BRIDGE"

	defaultTimeout = 60 * time.Second
	maxTimeout     = 300 * time.Second
	// The app hangs up when neither a pong nor a whole message arrives for about 5 s, and one call frame keeps both
	// back until it is through. 64 KiB takes 4 s at 16 KB/s. Answers may be much bigger, because screenshots are.
	maxCall = 64 << 10
	// Read well past maxCall, so a call that is too big gets an answer instead of a broken connection.
	maxBody = 4 << 20
)

// Error codes the bridge adds to the app's own.
const (
	CodeNotConnected    = "app_not_connected"
	CodeTimeout         = "timeout"
	CodeInvalidRequest  = "invalid_request"
	CodeInternal        = "internal_error"
	CodeHostUnavailable = "host_unavailable"
	CodeInterrupted     = "interrupted"
)

// DefaultSocket is where the socket lives when EnvVar is not set.
func DefaultSocket(home string) string { return filepath.Join(home, ".superapp", "bridge.sock") }

// App is the connected app, as the bridge sees it.
type App interface {
	Call(ctx context.Context, capability string, input json.RawMessage) (json.RawMessage, error)
	Status() terminal.Status
}

type callRequest struct {
	Capability     string          `json:"capability"`
	Input          json.RawMessage `json:"input,omitempty"`
	TimeoutSeconds float64         `json:"timeoutSeconds,omitempty"`
}

type callResponse struct {
	Output json.RawMessage `json:"output,omitempty"`
	Error  *terminal.Error `json:"error,omitempty"`
}

// Handler serves POST /call and GET /status.
func Handler(app App) http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /status", func(w http.ResponseWriter, _ *http.Request) {
		respond(w, http.StatusOK, app.Status())
	})
	mux.HandleFunc("POST /call", func(w http.ResponseWriter, r *http.Request) {
		serveCall(app, w, r)
	})
	return mux
}

func serveCall(app App, w http.ResponseWriter, r *http.Request) {
	var request callRequest
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, maxBody)).Decode(&request); err != nil {
		var tooBig *http.MaxBytesError
		if errors.As(err, &tooBig) {
			failTooBig(w, "more than 4 MiB")
			return
		}
		fail(w, http.StatusBadRequest, CodeInvalidRequest, "the body is not a valid call")
		return
	}
	if request.Capability == "" || request.TimeoutSeconds < 0 {
		fail(w, http.StatusBadRequest, CodeInvalidRequest, "capability is required and timeoutSeconds cannot be negative")
		return
	}
	if size := len(request.Capability) + len(request.Input); size > maxCall {
		failTooBig(w, fmt.Sprintf("%d bytes", size))
		return
	}
	if request.Input == nil {
		request.Input = json.RawMessage("{}")
	}
	timeout := callTimeout(request.TimeoutSeconds)
	ctx, cancel := context.WithTimeout(r.Context(), timeout)
	defer cancel()

	output, err := app.Call(ctx, request.Capability, request.Input)
	var appError *terminal.Error
	switch {
	case err == nil:
		respond(w, http.StatusOK, callResponse{Output: output})
	case errors.As(err, &appError):
		respond(w, http.StatusUnprocessableEntity, callResponse{Error: appError})
	case errors.Is(err, terminal.ErrNotConnected):
		fail(w, http.StatusServiceUnavailable, CodeNotConnected, "no app is connected; open the Terminal module in the app and try again")
	case errors.Is(err, context.DeadlineExceeded):
		fail(w, http.StatusGatewayTimeout, CodeTimeout, fmt.Sprintf("the app did not answer within %s", timeout))
	case errors.Is(err, context.Canceled):
		// The caller is gone, so nobody reads an answer.
	default:
		fail(w, http.StatusInternalServerError, CodeInternal, "the call could not be sent")
	}
}

func callTimeout(seconds float64) time.Duration {
	switch {
	case seconds == 0:
		return defaultTimeout
	case seconds >= maxTimeout.Seconds():
		return maxTimeout
	default:
		return time.Duration(seconds * float64(time.Second))
	}
}

func failTooBig(w http.ResponseWriter, size string) {
	fail(w, http.StatusRequestEntityTooLarge, CodeInvalidRequest, fmt.Sprintf("the call is too big: %s, and the limit is %d bytes (64 KiB)", size, maxCall))
}

func fail(w http.ResponseWriter, status int, code, message string) {
	respond(w, status, callResponse{Error: &terminal.Error{Code: code, Message: message}})
}

func respond(w http.ResponseWriter, status int, body any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	if data, err := terminal.EncodeJSON(body); err == nil {
		_, _ = w.Write(data)
	}
}

// Listen opens the socket for this user only. A socket left by an earlier run is replaced.
func Listen(path string) (net.Listener, error) {
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return nil, err
	}
	if info, err := os.Lstat(path); err == nil {
		if info.Mode()&os.ModeSocket == 0 {
			return nil, fmt.Errorf("%s exists and is not a socket", path)
		}
		if err := os.Remove(path); err != nil {
			return nil, err
		}
	}
	listener, err := net.Listen("unix", path)
	if err != nil {
		return nil, err
	}
	if err := os.Chmod(path, 0o600); err != nil {
		_ = listener.Close()
		return nil, err
	}
	return listener, nil
}

// Client calls the bridge.
type Client struct {
	path string
	http *http.Client
}

// NewClient makes a client for the socket at path. It connects on the first call.
func NewClient(path string) *Client {
	dialer := net.Dialer{Timeout: 5 * time.Second}
	return &Client{path: path, http: &http.Client{Transport: &http.Transport{
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			return dialer.DialContext(ctx, "unix", path)
		},
	}}}
}

// Call runs a capability in the app. A failed call returns a *terminal.Error.
func (c *Client) Call(ctx context.Context, capability string, input json.RawMessage) (json.RawMessage, error) {
	body, err := terminal.EncodeJSON(callRequest{Capability: capability, Input: input})
	if err != nil {
		return nil, err
	}
	var response callResponse
	if err := c.do(ctx, http.MethodPost, "/call", body, &response); err != nil {
		return nil, err
	}
	if response.Error != nil {
		return nil, response.Error
	}
	return response.Output, nil
}

// Status asks whether an app is connected.
func (c *Client) Status(ctx context.Context) (terminal.Status, error) {
	var status terminal.Status
	err := c.do(ctx, http.MethodGet, "/status", nil, &status)
	return status, err
}

func (c *Client) do(ctx context.Context, method, path string, body []byte, into any) error {
	request, err := http.NewRequestWithContext(ctx, method, "http://bridge"+path, bytes.NewReader(body))
	if err != nil {
		return err
	}
	response, err := c.http.Do(request)
	if err != nil {
		return failure(ctx, fmt.Sprintf("terminal-host does not answer at %s", c.path))
	}
	defer response.Body.Close()
	data, err := io.ReadAll(response.Body)
	if err == nil {
		err = json.Unmarshal(data, into)
	}
	if err != nil {
		return failure(ctx, fmt.Sprintf("terminal-host sent an unreadable answer (HTTP %d)", response.StatusCode))
	}
	return nil
}

// failure blames the host, unless the caller stopped waiting.
func failure(ctx context.Context, message string) error {
	if ctx.Err() != nil {
		return &terminal.Error{Code: CodeInterrupted, Message: "stopped waiting; the app may still finish the action"}
	}
	return &terminal.Error{Code: CodeHostUnavailable, Message: message}
}
