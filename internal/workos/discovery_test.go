package workos

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestDiscoveryUsesApplicationIssuerNotBareAPIOrigin(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/user_management/client_test/.well-known/openid-configuration" {
			t.Errorf("wrong discovery path: %s", r.URL.Path)
		}
		_ = json.NewEncoder(w).Encode(map[string]string{
			"issuer":   "http://" + r.Host + "/user_management/client_test",
			"jwks_uri": "http://" + r.Host + "/sso/jwks/client_test",
		})
	}))
	defer server.Close()

	cfg, err := DiscoverConfig(context.Background(), "client_test", server.URL, server.Client(), true)
	if err != nil {
		t.Fatal(err)
	}
	if cfg.Issuer != server.URL+"/user_management/client_test" || cfg.JWKSURL != server.URL+"/sso/jwks/client_test" || cfg.ClientID != "client_test" {
		t.Fatalf("wrong WorkOS discovery result: issuer=%q jwks=%q client=%q", cfg.Issuer, cfg.JWKSURL, cfg.ClientID)
	}
}

func TestDiscoveryAllowsEnvironmentDefaultApplicationIssuer(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]string{
			"issuer":   "http://" + r.Host + "/user_management/client_default123",
			"jwks_uri": "http://" + r.Host + "/sso/jwks/client_mobile456",
		})
	}))
	defer server.Close()
	cfg, err := DiscoverConfig(context.Background(), "client_mobile456", server.URL, server.Client(), true)
	if err != nil || cfg.Issuer != server.URL+"/user_management/client_default123" {
		t.Fatalf("default issuer rejected: %#v %v", cfg, err)
	}
}

func TestDiscoveryRejectsWrongApplicationAndOversizedOrExtraJSON(t *testing.T) {
	for name, body := range map[string]string{
		"wrong issuer": `{"issuer":"https://attacker.example/user_management/client_test","jwks_uri":"https://api.workos.com/sso/jwks/client_test"}`,
		"wrong JWKS":   `{"issuer":"https://api.workos.com/user_management/client_test","jwks_uri":"https://attacker.example/jwks"}`,
		"extra JSON":   `{"issuer":"x","jwks_uri":"y"}{"extra":true}`,
		"oversized":    strings.Repeat(" ", 16*1024+1),
	} {
		t.Run(name, func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { _, _ = w.Write([]byte(body)) }))
			defer server.Close()
			if _, err := DiscoverConfig(context.Background(), "client_test", server.URL, server.Client(), true); err == nil {
				t.Fatal("accepted unsafe discovery")
			}
		})
	}
}

func TestDiscoveryDoesNotFollowRedirect(t *testing.T) {
	var followed bool
	target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { followed = true }))
	defer target.Close()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { http.Redirect(w, r, target.URL, http.StatusFound) }))
	defer server.Close()
	if _, err := DiscoverConfig(context.Background(), "client_test", server.URL, server.Client(), true); err == nil || followed {
		t.Fatal("redirect was followed or accepted")
	}
}

func TestDiscoveryRejectsInvalidClientAndInsecureProductionOrigin(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { t.Fatal("unsafe request was sent") }))
	defer server.Close()
	if _, err := DiscoverConfig(context.Background(), "../client_other", server.URL, server.Client(), true); err == nil {
		t.Fatal("accepted path traversal in client ID")
	}
	if _, err := DiscoverConfig(context.Background(), "client_test", server.URL, server.Client(), false); err == nil {
		t.Fatal("accepted HTTP origin in production")
	}
}

func TestDiscoveryRejectsNonSuccessAndCanceledRequest(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(http.StatusServiceUnavailable) }))
	defer server.Close()
	if _, err := DiscoverConfig(context.Background(), "client_test", server.URL, server.Client(), true); err == nil {
		t.Fatal("accepted non-success response")
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := DiscoverConfig(ctx, "client_test", server.URL, server.Client(), true); err == nil {
		t.Fatal("accepted canceled discovery")
	}
}

func TestDiscoveryRejectsMissingIssuerOrKeys(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte(`{"issuer":"https://api.workos.com"}`))
	}))
	defer server.Close()
	if _, err := DiscoverConfig(context.Background(), "client_test", server.URL, server.Client(), true); err == nil {
		t.Fatal("accepted incomplete discovery")
	}
}
