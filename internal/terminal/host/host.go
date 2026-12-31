// Package host serves the terminal WebSocket: it attaches one app at a time to a shell process and forwards
// capability calls from inside the container to that app.
package host

import (
	"context"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"

	"github.com/sifatulrabbi/ios-super-app/internal/terminal"
)

const (
	// Subprotocol is echoed to a client that offers it.
	Subprotocol = "superapp.terminal.v1"
	// StatusReplaced closes a connection when a newer one takes over.
	StatusReplaced websocket.StatusCode = 4000

	maxTextFrame   = 32 << 20
	maxBinaryFrame = 1 << 20
)

// Size is a terminal size in character cells.
type Size struct{ Cols, Rows uint16 }

var defaultSize = Size{Cols: 80, Rows: 24}

// Process is a program on a pseudo-terminal. Read returns io.EOF once the program is gone and its output is
// drained. Close hangs up, and unblocks Read, Write and Wait.
type Process interface {
	io.ReadWriteCloser
	Resize(Size) error
	Wait() (exitCode int)
}

// Config holds the host's dependencies. Zero durations take the protocol's defaults.
type Config struct {
	// TokenSHA256 is the hex SHA-256 of the app's bearer token. The host is never configured with the token
	// itself, because an agent runs beside it as the same user.
	TokenSHA256 string
	Start       func(Size) (Process, error)
	NewID       func() (string, error)
	Logger      *slog.Logger

	FirstResizeWait time.Duration // how long to wait for a size before starting at 80x24 (2 s)
	PingInterval    time.Duration // 20 s; Cloudflare drops a socket that is idle for 100 s
	PingTimeout     time.Duration // 20 s
	WriteTimeout    time.Duration // 2 min; a tunnel with a full buffer can hold up a write for over a minute
}

// Host owns the active connection.
type Host struct {
	cfg         Config
	tokenDigest [sha256.Size]byte

	mu     sync.Mutex
	active *session
	closed bool
}

// New checks the configuration and fills in the default durations.
func New(cfg Config) (*Host, error) {
	digest, err := hex.DecodeString(cfg.TokenSHA256)
	if err != nil || len(digest) != sha256.Size {
		return nil, errors.New("the terminal token's SHA-256 must be 64 hex characters")
	}
	if cfg.Start == nil || cfg.NewID == nil || cfg.Logger == nil {
		return nil, errors.New("Start, NewID and Logger are required")
	}
	setDefault := func(d *time.Duration, value time.Duration) {
		if *d == 0 {
			*d = value
		}
	}
	setDefault(&cfg.FirstResizeWait, 2*time.Second)
	setDefault(&cfg.PingInterval, 20*time.Second)
	setDefault(&cfg.PingTimeout, 20*time.Second)
	setDefault(&cfg.WriteTimeout, 2*time.Minute)
	return &Host{cfg: cfg, tokenDigest: [sha256.Size]byte(digest)}, nil
}

// Handler serves GET /healthz and GET /v1/terminal.
func (h *Host) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) {
		_, _ = io.WriteString(w, "ok")
	})
	mux.HandleFunc("GET /v1/terminal", h.serveTerminal)
	return mux
}

func (h *Host) serveTerminal(w http.ResponseWriter, r *http.Request) {
	if !h.authorized(r.Header.Get("Authorization")) {
		h.cfg.Logger.Warn("terminal connection refused", "reason", "unauthorized")
		w.Header().Set("WWW-Authenticate", "Bearer")
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	var s *session
	conn, err := websocket.Accept(w, r, &websocket.AcceptOptions{
		// Also a pong that comes after its ping timed out. Only s.run reads, so s is set by then.
		OnPongReceived: func(context.Context, []byte) { s.received.Add(1) },
		Subprotocols:   []string{Subprotocol},
		// The origin check protects cookie logins from other websites. Here only the Authorization header
		// counts, which a web page cannot set on a WebSocket, and a tunnel may rewrite Host.
		InsecureSkipVerify: true,
	})
	if err != nil {
		h.cfg.Logger.Warn("terminal connection refused", "reason", "not a WebSocket upgrade")
		return
	}
	conn.SetReadLimit(maxTextFrame)
	s = newSession(h.cfg, conn)
	if !h.attach(s) {
		_ = conn.Close(websocket.StatusGoingAway, "shutting down")
		return
	}
	h.cfg.Logger.Info("app connected")
	started := time.Now()
	s.run()
	h.detach(s)
	h.cfg.Logger.Info("app disconnected", "duration", time.Since(started).Round(time.Second).String())
}

// authorized compares digests, so neither the token's bytes nor its length shows in the timing.
func (h *Host) authorized(header string) bool {
	scheme, token, found := strings.Cut(header, " ")
	digest := sha256.Sum256([]byte(token))
	return found && strings.EqualFold(scheme, "Bearer") && subtle.ConstantTimeCompare(digest[:], h.tokenDigest[:]) == 1
}

// attach makes s the active session and closes the one it replaces.
func (h *Host) attach(s *session) bool {
	h.mu.Lock()
	if h.closed {
		h.mu.Unlock()
		return false
	}
	previous := h.active
	h.active = s
	h.mu.Unlock()
	if previous != nil {
		previous.end(StatusReplaced, "replaced")
	}
	return true
}

func (h *Host) detach(s *session) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.active == s {
		h.active = nil
	}
}

// current is the active session, or nil when there is none or it has already ended.
func (h *Host) current() *session {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.active == nil || h.active.hasEnded() {
		return nil
	}
	return h.active
}

// Call asks the connected app to run a capability and waits for its answer. It fails with ErrNotConnected, with
// ctx's error, or with the app's own *terminal.Error.
func (h *Host) Call(ctx context.Context, capability string, input json.RawMessage) (json.RawMessage, error) {
	s := h.current()
	if s == nil {
		return nil, terminal.ErrNotConnected
	}
	return s.call(ctx, capability, input)
}

// Status reports the connected app and the capabilities from its last hello.
func (h *Host) Status() terminal.Status {
	s := h.current()
	if s == nil {
		return terminal.Status{Capabilities: []string{}}
	}
	return terminal.Status{Connected: true, Capabilities: s.helloCapabilities()}
}

// Close ends the active session and refuses new ones. It waits for the close handshake until ctx is done.
func (h *Host) Close(ctx context.Context) {
	h.mu.Lock()
	h.closed = true
	s := h.active
	h.mu.Unlock()
	if s == nil {
		return
	}
	s.end(websocket.StatusGoingAway, "shutting down")
	select {
	case <-s.connClosed:
	case <-ctx.Done():
	}
}
