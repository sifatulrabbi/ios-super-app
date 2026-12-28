package main

import (
	"errors"
	"fmt"
	"strconv"
	"strings"

	"github.com/sifatulrabbi/ios-super-app/internal/httpapi"
	"github.com/sifatulrabbi/ios-super-app/internal/proxytoken"
)

// loadBrowserProxyConfig reads the Browser VPN part of the environment; nil means it is off.
//
//	BROWSER_PROXY_HOST      the proxy's public name; empty turns the VPN off
//	BROWSER_PROXY_PORT      its public port
//	BROWSER_PROXY_KEY       base64 key shared with cmd/vpnproxy
//	BROWSER_PROXY_USER_IDS  comma-separated WorkOS user IDs that may use it
func loadBrowserProxyConfig(getenv func(string) string) (*httpapi.BrowserProxyConfig, error) {
	c := httpapi.BrowserProxyConfig{Host: getenv("BROWSER_PROXY_HOST"), UserIDs: map[string]bool{}}
	if c.Host == "" {
		return nil, nil
	}
	port, err := strconv.ParseUint(getenv("BROWSER_PROXY_PORT"), 10, 16)
	if err != nil || port == 0 {
		return nil, errors.New("BROWSER_PROXY_PORT must be a port number")
	}
	c.Port = int(port)
	if c.Key, err = proxytoken.ParseKey(getenv("BROWSER_PROXY_KEY")); err != nil {
		return nil, fmt.Errorf("BROWSER_PROXY_KEY %w", err)
	}
	for _, id := range strings.Split(getenv("BROWSER_PROXY_USER_IDS"), ",") {
		if id = strings.TrimSpace(id); id != "" {
			c.UserIDs[id] = true
		}
	}
	if len(c.UserIDs) == 0 {
		return nil, errors.New("BROWSER_PROXY_USER_IDS must name at least one WorkOS user")
	}
	return &c, nil
}
