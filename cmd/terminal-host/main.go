// Command terminal-host runs inside the terminal container. It serves the app's terminal WebSocket and the
// Unix-socket API behind the superapp command.
//
//	TERMINAL_TOKEN_SHA256  required, the hex SHA-256 of the bearer token the app sends (make terminal-up sets it)
//	LISTEN_ADDR            default 127.0.0.1:8436
//	SUPERAPP_BRIDGE        the socket's path, default ~/.superapp/bridge.sock
//
// An agent in the shell runs as the same user and reads untrusted web pages, so it must not learn the token:
// the environment has only its hash, and protectMemory hides the copy that each connection brings.
package main

import (
	"context"
	"errors"
	"log/slog"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"github.com/sifatulrabbi/ios-super-app/internal/ids"
	"github.com/sifatulrabbi/ios-super-app/internal/terminal/bridge"
	"github.com/sifatulrabbi/ios-super-app/internal/terminal/host"
	"github.com/sifatulrabbi/ios-super-app/internal/terminal/ptyproc"
)

const defaultListenAddr = "127.0.0.1:8436"

func main() {
	logger := slog.New(slog.NewJSONHandler(os.Stdout, nil))
	if err := run(logger); err != nil {
		logger.Error("terminal-host stopped", "error", err)
		os.Exit(1)
	}
}

func run(logger *slog.Logger) error {
	if err := protectMemory(); err != nil {
		return err
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return err
	}
	socket := os.Getenv(bridge.EnvVar)
	if socket == "" {
		socket = bridge.DefaultSocket(home)
	}
	listenAddr := os.Getenv("LISTEN_ADDR")
	if listenAddr == "" {
		listenAddr = defaultListenAddr
	}

	// -A attaches to the running session, so a reconnect finds the same shell and whatever runs in it.
	shell := ptyproc.Command{
		Args: []string{"tmux", "new-session", "-A", "-s", "main"},
		Dir:  filepath.Join(home, "workspace"),
		Env:  shellEnv(os.Environ(), socket),
	}
	terminalHost, err := host.New(host.Config{
		TokenSHA256: os.Getenv("TERMINAL_TOKEN_SHA256"),
		Start:       shell.Start,
		NewID:       func() (string, error) { return ids.New(time.Now()) },
		Logger:      logger,
	})
	if err != nil {
		return err
	}

	bridgeListener, err := bridge.Listen(socket)
	if err != nil {
		return err
	}
	defer bridgeListener.Close()
	listener, err := net.Listen("tcp", listenAddr)
	if err != nil {
		return err
	}
	defer listener.Close()
	servers := []*http.Server{
		{Handler: bridge.Handler(terminalHost), ReadHeaderTimeout: 5 * time.Second},
		appServer(terminalHost.Handler()),
	}
	failed := make(chan error, len(servers))
	go func() { failed <- servers[0].Serve(bridgeListener) }()
	go func() { failed <- servers[1].Serve(listener) }()
	logger.Info("listening", "address", listener.Addr().String(), "bridge", socket)

	stop, stopSignals := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stopSignals()
	select {
	case err := <-failed:
		return err
	case <-stop.Done():
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	terminalHost.Close(ctx)
	var shutdownErrors []error
	for _, server := range servers {
		shutdownErrors = append(shutdownErrors, server.Shutdown(ctx))
	}
	return errors.Join(shutdownErrors...)
}

// sendBuffer caps the output that waits in the kernel for one connection. Left alone, Linux grows it to 4 MB, which
// on a 20 KB/s network is over three minutes of old output in front of every key press and ping.
const sendBuffer = 128 << 10

// appServer faces the network. ReadTimeout cuts off a client that never sends the body it announced; it no longer
// applies once a WebSocket has taken over the connection.
func appServer(handler http.Handler) *http.Server {
	return &http.Server{
		Handler: handler, ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 5 * time.Second,
		IdleTimeout: 60 * time.Second, MaxHeaderBytes: 16 * 1024,
		ConnContext: func(ctx context.Context, conn net.Conn) context.Context {
			if tcp, ok := conn.(*net.TCPConn); ok {
				_ = tcp.SetWriteBuffer(sendBuffer) // without it the connection still works, with more lag
			}
			return ctx
		},
	}
}

// shellEnv is our environment with the shell's terminal type and the bridge's path.
func shellEnv(environ []string, socket string) []string {
	env := make([]string, 0, len(environ)+2)
	for _, entry := range environ {
		switch name, _, _ := strings.Cut(entry, "="); name {
		case "TERM", bridge.EnvVar:
		default:
			env = append(env, entry)
		}
	}
	return append(env, "TERM=xterm-256color", bridge.EnvVar+"="+socket)
}
