package main

import (
	"context"
	"fmt"
	"net"
	"net/http"
	"time"
)

// healthcheckTimeout bounds one probe; compose's own healthcheck timeout is longer, so the probe reports its
// own error instead of being killed.
const healthcheckTimeout = 3 * time.Second

// runHealthcheck is `api healthcheck`, the container's healthcheck. The runtime image has no curl or wget, so
// the api binary probes its own /readyz instead of the image growing a tool for it.
func runHealthcheck(getenv func(string) string) error {
	ctx, cancel := context.WithTimeout(context.Background(), healthcheckTimeout)
	defer cancel()
	return healthcheck(ctx, &http.Client{Timeout: healthcheckTimeout}, getenv("LISTEN_ADDR"))
}

// healthcheck succeeds only when /readyz on the listen address answers 200.
func healthcheck(ctx context.Context, client *http.Client, listenAddr string) error {
	url, err := probeURL(listenAddr)
	if err != nil {
		return err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return err
	}
	resp, err := client.Do(req)
	if err != nil {
		return fmt.Errorf("readyz unreachable: %w", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("readyz answered %d", resp.StatusCode)
	}
	return nil
}

// probeURL turns LISTEN_ADDR into the /readyz URL to probe from inside the same host or container. A wildcard
// listener (empty host, 0.0.0.0 or ::) is probed on 127.0.0.1; an empty address is the api's own default.
func probeURL(listenAddr string) (string, error) {
	if listenAddr == "" {
		listenAddr = defaultListenAddr
	}
	host, port, err := net.SplitHostPort(listenAddr)
	if err != nil {
		return "", fmt.Errorf("LISTEN_ADDR %q: %w", listenAddr, err)
	}
	if ip := net.ParseIP(host); host == "" || (ip != nil && ip.IsUnspecified()) {
		host = "127.0.0.1"
	}
	return "http://" + net.JoinHostPort(host, port) + "/readyz", nil
}
