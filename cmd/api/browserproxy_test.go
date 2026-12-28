package main

import (
	"bytes"
	"encoding/base64"
	"maps"
	"testing"
)

func TestLoadBrowserProxyConfig(t *testing.T) {
	good := map[string]string{"BROWSER_PROXY_HOST": "proxy.example", "BROWSER_PROXY_PORT": "443", "BROWSER_PROXY_KEY": base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{7}, 32)), "BROWSER_PROXY_USER_IDS": "user_a, user_b,"}
	load := func(changes map[string]string) (bool, error) {
		env := maps.Clone(good)
		maps.Copy(env, changes)
		c, err := loadBrowserProxyConfig(func(k string) string { return env[k] })
		return c != nil, err
	}
	c, err := loadBrowserProxyConfig(func(k string) string { return good[k] })
	if err != nil || c.Port != 443 || len(c.UserIDs) != 2 || !c.UserIDs["user_b"] {
		t.Fatalf("%+v, %v", c, err)
	}
	if on, err := load(map[string]string{"BROWSER_PROXY_HOST": "", "BROWSER_PROXY_KEY": ""}); on || err != nil {
		t.Fatalf("off: %v, %v", on, err)
	}
	for name, value := range map[string]string{"BROWSER_PROXY_PORT": "0", "BROWSER_PROXY_KEY": "", "BROWSER_PROXY_USER_IDS": " , "} {
		if _, err := load(map[string]string{name: value}); err == nil {
			t.Errorf("%s=%q accepted", name, value)
		}
	}
}
