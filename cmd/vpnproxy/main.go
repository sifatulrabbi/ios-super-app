// Command vpnproxy runs the Browser's VPN proxy (ISA-92). It speaks plain HTTP on a local port; whatever publishes it
// (Tailscale Funnel on the current host) ends TLS with a publicly trusted certificate.
//
//	WIREGUARD_CONFIG   path of the provider's WireGuard file
//	BROWSER_PROXY_KEY  base64 key shared with the api
//	VPN_REGION         the region's name, shown in the app
//	LISTEN_ADDR        default 127.0.0.1:8436
package main

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/sifatulrabbi/ios-super-app/internal/proxytoken"
	"github.com/sifatulrabbi/ios-super-app/internal/vpnproxy"
)

const defaultListenAddr = "127.0.0.1:8436"

func main() {
	if len(os.Args) == 2 && os.Args[1] == "healthcheck" {
		if err := healthcheck(listenAddr()); err != nil {
			fmt.Fprintln(os.Stderr, "unhealthy:", err)
			os.Exit(1)
		}
		return
	}
	logger := slog.New(slog.NewJSONHandler(os.Stdout, nil))
	if err := run(logger); err != nil {
		logger.Error("the VPN proxy stopped", "error", err.Error())
		os.Exit(1)
	}
}

func listenAddr() string {
	if address := os.Getenv("LISTEN_ADDR"); address != "" {
		return address
	}
	return defaultListenAddr
}

func run(logger *slog.Logger) error {
	stop, stopSignals := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stopSignals()
	key, err := proxytoken.ParseKey(os.Getenv("BROWSER_PROXY_KEY"))
	if err != nil {
		return fmt.Errorf("BROWSER_PROXY_KEY %w", err)
	}
	text, err := os.ReadFile(os.Getenv("WIREGUARD_CONFIG"))
	if err != nil {
		return fmt.Errorf("read WIREGUARD_CONFIG: %w", err)
	}
	config, err := vpnproxy.ParseWireGuardConfig(string(text))
	if err != nil {
		return err
	}
	tunnel, err := vpnproxy.OpenWireGuard(stop, config, logger)
	if err != nil {
		return err
	}
	defer tunnel.Close()
	proxy, err := vpnproxy.New(vpnproxy.Config{Key: key, Tunnel: tunnel, Region: os.Getenv("VPN_REGION"), Clock: time.Now, Logger: logger})
	if err != nil {
		return err
	}
	listener, err := net.Listen("tcp", listenAddr())
	if err != nil {
		return err
	}
	go watchTunnel(stop, proxy.Up, tunnel.FindEndpoint, logger)
	server := newServer(proxy)
	go func() {
		<-stop.Done()
		_ = server.Close()
	}()
	logger.Info("listening", "address", listener.Addr().String())
	if err := server.Serve(listener); !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	return nil
}

// newServer bounds what a client without a login can hold: a request is read within 10 s and then the connection ends.
// Only CONNECT needs a lasting connection, and the proxy takes that one over with limits of its own.
func newServer(handler http.Handler) *http.Server {
	server := &http.Server{Handler: handler, ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 10 * time.Second, WriteTimeout: 15 * time.Second, MaxHeaderBytes: 16 * 1024}
	server.SetKeepAlivesEnabled(false)
	return server
}

// downBeforeLookup is how long the tunnel may be down before its endpoint is looked up again, and between lookups.
const downBeforeLookup = 30 * time.Second

// watchTunnel logs when the tunnel comes up or goes down, so a report of "nothing loads" can be read in the log. While it
// stays down it keeps looking the endpoint up again, since the provider may have moved the server, and says so once.
func watchTunnel(ctx context.Context, isUp func() bool, findEndpoint func(context.Context) error, logger *slog.Logger) {
	tick := time.NewTicker(5 * time.Second)
	defer tick.Stop()
	was, reported := false, false
	next := time.Now().Add(downBeforeLookup)
	for {
		select {
		case <-ctx.Done():
			return
		case <-tick.C:
		}
		up := isUp()
		if up != was {
			was, reported = up, false
			next = time.Now().Add(downBeforeLookup)
			logger.Info("tunnel changed", "up", up)
		}
		if up || time.Now().Before(next) {
			continue
		}
		lookup, cancel := context.WithTimeout(ctx, 10*time.Second)
		err := findEndpoint(lookup)
		cancel()
		next = time.Now().Add(downBeforeLookup)
		if reported {
			continue
		}
		reported = true
		logger.Warn("the tunnel is down; check the WireGuard key, the endpoint and outbound UDP")
		if err != nil {
			logger.Warn("could not look the WireGuard endpoint up again", "error", err.Error())
		}
	}
}

// healthcheck is `vpnproxy healthcheck`: the process answers. It doesn't require the tunnel to be up, since restarting
// the container on every provider outage would only add reconnects.
func healthcheck(address string) error {
	_, port, err := net.SplitHostPort(address)
	if err != nil {
		return err
	}
	resp, err := (&http.Client{Timeout: 3 * time.Second}).Get("http://127.0.0.1:" + port + "/status")
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusUnauthorized {
		return fmt.Errorf("/status answered %d without a login", resp.StatusCode)
	}
	return nil
}
