package main

import (
	"context"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestProbeURLTargetsLoopbackForWildcardListeners(t *testing.T) {
	cases := map[string]string{
		"":                "http://127.0.0.1:8435/readyz",
		"0.0.0.0:8435":    "http://127.0.0.1:8435/readyz",
		":9000":           "http://127.0.0.1:9000/readyz",
		"[::]:8435":       "http://127.0.0.1:8435/readyz",
		"127.0.0.1:18435": "http://127.0.0.1:18435/readyz",
		"[::1]:8435":      "http://[::1]:8435/readyz",
	}
	for listen, want := range cases {
		got, err := probeURL(listen)
		if err != nil || got != want {
			t.Errorf("probeURL(%q) = %q, %v; want %q", listen, got, err, want)
		}
	}
	if _, err := probeURL("no-port"); err == nil {
		t.Error("probeURL accepted an address without a port")
	}
}

func TestHealthcheckPassesOnlyWhenReadyzAnswers200(t *testing.T) {
	status := http.StatusOK
	var path string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		path = r.URL.Path
		w.WriteHeader(status)
	}))
	defer server.Close()
	listen := strings.TrimPrefix(server.URL, "http://")
	if err := healthcheck(context.Background(), server.Client(), listen); err != nil {
		t.Fatalf("ready server: %v", err)
	}
	if path != "/readyz" {
		t.Fatalf("probed %q, want /readyz", path)
	}
	status = http.StatusServiceUnavailable
	if err := healthcheck(context.Background(), server.Client(), listen); err == nil || !strings.Contains(err.Error(), "503") {
		t.Fatalf("not-ready server: %v", err)
	}
}

func TestHealthcheckFailsWhenNothingListens(t *testing.T) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	addr := listener.Addr().String()
	_ = listener.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	if err := healthcheck(ctx, http.DefaultClient, addr); err == nil {
		t.Fatal("healthcheck passed with no server")
	}
}
