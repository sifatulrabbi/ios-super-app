package httpapi_test

import (
	"bytes"
	"encoding/json"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/sifatulrabbi/ios-super-app/internal/bootstrap"
	"github.com/sifatulrabbi/ios-super-app/internal/httpapi"
	"github.com/sifatulrabbi/ios-super-app/internal/proxytoken"
)

func TestBrowserProxyToken(t *testing.T) {
	key := bytes.Repeat([]byte{7}, proxytoken.MinKeyBytes)
	call := func(app *testApp, method, token string) (*httptest.ResponseRecorder, map[string]any) {
		req := httptest.NewRequest(method, "/v1/browser-proxy/token", nil)
		if token != "" {
			req.Header.Set("Authorization", "Bearer "+token)
		}
		rec := httptest.NewRecorder()
		app.handler.ServeHTTP(rec, req)
		var body map[string]any
		if err := json.Unmarshal(rec.Body.Bytes(), &body); err != nil {
			t.Fatal(err)
		}
		return rec, body
	}
	code := func(body map[string]any) any { e, _ := body["error"].(map[string]any); return e["code"] }
	with := func(t *testing.T, users ...string) *testApp {
		app := newTestApp(t)
		clock := func() time.Time { return app.now }
		allowed := map[string]bool{}
		for _, u := range users {
			allowed[u] = true
		}
		app.handler = httpapi.New(bootstrap.New(app.verifier, app.db, clock), app.db.Ready, slog.New(slog.NewJSONHandler(app.logs, nil)),
			httpapi.WithBrowserProxy(app.verifier, httpapi.BrowserProxyConfig{Host: "proxy.example", Port: 443, Key: key, UserIDs: allowed}, clock))
		return app
	}

	t.Run("an allowed user gets a login the proxy accepts", func(t *testing.T) {
		app := with(t, "user_one")
		rec, body := call(app, http.MethodPost, app.token(t, nil))
		if rec.Code != http.StatusOK || rec.Header().Get("Cache-Control") != "no-store" {
			t.Fatalf("%d %s", rec.Code, rec.Body)
		}
		data := body["data"].(map[string]any)
		password := data["password"].(string)
		expires, err := proxytoken.Verify(key, password, app.now)
		if err != nil || data["expires_at"] != expires.UTC().Format(time.RFC3339) || data["host"] != "proxy.example" || data["port"] != 443.0 || data["username"] != "phone" {
			t.Fatalf("%v, %v", data, err)
		}
		if strings.Contains(app.logs.String(), password) {
			t.Fatal("the token is in the log")
		}
	})
	t.Run("anyone else is refused", func(t *testing.T) {
		app := with(t, "user_other")
		if rec, body := call(app, http.MethodPost, app.token(t, nil)); rec.Code != http.StatusForbidden || code(body) != "browser_proxy_not_allowed" || body["data"] != nil {
			t.Fatalf("%d %s", rec.Code, rec.Body)
		}
	})
	t.Run("it needs a valid sign-in", func(t *testing.T) {
		app := with(t, "user_one")
		for _, token := range []string{"", "nope"} {
			if rec, _ := call(app, http.MethodPost, token); rec.Code != http.StatusUnauthorized {
				t.Errorf("%q: %d", token, rec.Code)
			}
		}
		if rec, _ := call(app, http.MethodGet, app.token(t, nil)); rec.Code != http.StatusMethodNotAllowed {
			t.Errorf("GET: %d", rec.Code)
		}
	})
	t.Run("off by default", func(t *testing.T) {
		app := newTestApp(t)
		if rec, body := call(app, http.MethodPost, app.token(t, nil)); rec.Code != http.StatusServiceUnavailable || code(body) != "browser_proxy_unavailable" {
			t.Fatalf("%d %s", rec.Code, rec.Body)
		}
	})
}
