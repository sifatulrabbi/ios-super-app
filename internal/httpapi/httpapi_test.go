package httpapi_test

import (
	"bytes"
	"context"
	"crypto"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"log/slog"
	"math/big"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"regexp"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sifatulrabbi/ios-super-app/internal/bootstrap"
	"github.com/sifatulrabbi/ios-super-app/internal/httpapi"
	"github.com/sifatulrabbi/ios-super-app/internal/migrate"
	"github.com/sifatulrabbi/ios-super-app/internal/store/sqlite"
	"github.com/sifatulrabbi/ios-super-app/internal/workos"
)

const nowUnix = 1800000000

var canonicalULID = regexp.MustCompile(`^[0-7][0-9A-HJKMNP-TV-Z]{25}$`)

type testApp struct {
	handler       http.Handler
	db            *sqlite.DB
	key           *rsa.PrivateKey
	issuer        string
	now           time.Time
	logs          *bytes.Buffer
	jwks          *httptest.Server
	jwksHits      *atomic.Int64
	discoveryHits *atomic.Int64
	verifier      *workos.Verifier
}

type stubRefresher struct{ token string }

func (s *stubRefresher) Refresh(_ context.Context, token string) (workos.Tokens, error) {
	s.token = token
	if token == "expired" {
		return workos.Tokens{}, workos.ErrRefreshRejected
	}
	if token == "misconfigured" {
		return workos.Tokens{}, workos.ErrRefreshUnavailable
	}
	return workos.Tokens{AccessToken: "rotated-access", RefreshToken: "rotated-refresh"}, nil
}

func TestRefreshEndpointUsesEnvelopeAndNeverLogsCredentials(t *testing.T) {
	app := newTestApp(t)
	stub := &stubRefresher{}
	app.handler = httpapi.NewWithRefresh(nil, stub, app.db.Ready, slog.New(slog.NewJSONHandler(app.logs, nil)))
	request := httptest.NewRequest(http.MethodPost, "/v1/auth/refresh", strings.NewReader(`{"refresh_token":"sensitive-refresh"}`))
	request.Header.Set("Content-Type", "application/json")
	rec := httptest.NewRecorder()
	app.handler.ServeHTTP(rec, request)
	if rec.Code != http.StatusOK || stub.token != "sensitive-refresh" || rec.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("unexpected response: %d", rec.Code)
	}
	data := responseData(t, rec)["data"].(map[string]any)
	if data["access_token"] != "rotated-access" || data["refresh_token"] != "rotated-refresh" {
		t.Fatalf("wrong tokens")
	}
	if strings.Contains(app.logs.String(), "sensitive-refresh") {
		t.Fatal("refresh token leaked to logs")
	}

	request = httptest.NewRequest(http.MethodPost, "/v1/auth/refresh", strings.NewReader(`{"refresh_token":"expired"}`))
	request.Header.Set("Content-Type", "application/json")
	rec = httptest.NewRecorder()
	app.handler.ServeHTTP(rec, request)
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("expected rejected token, got %d", rec.Code)
	}

	// An unavailable refresh (for example WorkOS refusing our client secret) must stay a retryable 503 so the app keeps the session.
	request = httptest.NewRequest(http.MethodPost, "/v1/auth/refresh", strings.NewReader(`{"refresh_token":"misconfigured"}`))
	request.Header.Set("Content-Type", "application/json")
	rec = httptest.NewRecorder()
	app.handler.ServeHTTP(rec, request)
	if rec.Code != http.StatusServiceUnavailable {
		t.Fatalf("expected retryable unavailable refresh, got %d", rec.Code)
	}
	if body := responseData(t, rec); body["error"].(map[string]any)["code"] != "service_unavailable" {
		t.Fatalf("unexpected error envelope: %v", body)
	}
}

func newTestApp(t *testing.T) *testApp {
	t.Helper()
	key, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	exponent := big.NewInt(int64(key.E)).Bytes()
	jwksBody, err := json.Marshal(map[string]any{"keys": []any{map[string]any{"kty": "RSA", "kid": "test-key", "use": "sig", "n": base64.RawURLEncoding.EncodeToString(key.N.Bytes()), "e": base64.RawURLEncoding.EncodeToString(exponent)}}})
	if err != nil {
		t.Fatal(err)
	}
	hits := &atomic.Int64{}
	discoveryHits := &atomic.Int64{}
	jwks := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/user_management/client_test/.well-known/openid-configuration":
			discoveryHits.Add(1)
			_ = json.NewEncoder(w).Encode(map[string]string{"issuer": "http://" + r.Host + "/user_management/client_test", "jwks_uri": "http://" + r.Host + "/sso/jwks/client_test"})
		case "/sso/jwks/client_test":
			hits.Add(1)
			_, _ = w.Write(jwksBody)
		default:
			http.NotFound(w, r)
		}
	}))
	t.Cleanup(jwks.Close)
	db, err := sqlite.Open(filepath.Join(t.TempDir(), "test.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = db.Close() })
	if err := migrate.Apply(context.Background(), db.SQL()); err != nil {
		t.Fatal(err)
	}
	now := time.Unix(nowUnix, 0)
	config, err := workos.DiscoverConfig(context.Background(), "client_test", jwks.URL, jwks.Client(), true)
	if err != nil {
		t.Fatal(err)
	}
	config.Clock = func() time.Time { return now }
	verifier, err := workos.NewVerifier(config)
	if err != nil {
		t.Fatal(err)
	}
	logs := &bytes.Buffer{}
	handler := httpapi.New(bootstrap.New(verifier, db, func() time.Time { return now }), db.Ready, slog.New(slog.NewJSONHandler(logs, nil)))
	return &testApp{handler: handler, db: db, key: key, issuer: config.Issuer, now: now, logs: logs, jwks: jwks, jwksHits: hits, discoveryHits: discoveryHits, verifier: verifier}
}

func (a *testApp) token(t *testing.T, overrides map[string]any) string {
	t.Helper()
	claims := map[string]any{"iss": a.issuer, "sub": "user_one", "client_id": "client_test", "sid": "session_one", "iat": a.now.Add(-time.Minute).Unix(), "exp": a.now.Add(time.Hour).Unix()}
	for k, v := range overrides {
		if v == nil {
			delete(claims, k)
		} else {
			claims[k] = v
		}
	}
	header, _ := json.Marshal(map[string]string{"alg": "RS256", "typ": "JWT", "kid": "test-key"})
	payload, _ := json.Marshal(claims)
	body := base64.RawURLEncoding.EncodeToString(header) + "." + base64.RawURLEncoding.EncodeToString(payload)
	hash := sha256.Sum256([]byte(body))
	signature, err := rsa.SignPKCS1v15(rand.Reader, a.key, crypto.SHA256, hash[:])
	if err != nil {
		t.Fatal(err)
	}
	return body + "." + base64.RawURLEncoding.EncodeToString(signature)
}

func (a *testApp) request(t *testing.T, token, body string) *httptest.ResponseRecorder {
	t.Helper()
	req := httptest.NewRequest(http.MethodPost, "/v1/device/bootstrap", strings.NewReader(body))
	req.Header.Set("Content-Type", "application/json")
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	rec := httptest.NewRecorder()
	a.handler.ServeHTTP(rec, req)
	return rec
}

func responseData(t *testing.T, rec *httptest.ResponseRecorder) map[string]any {
	t.Helper()
	var parsed map[string]any
	if err := json.Unmarshal(rec.Body.Bytes(), &parsed); err != nil {
		t.Fatal(err)
	}
	meta, ok := parsed["meta"].(map[string]any)
	if !ok || meta["request_id"] == "" || meta["request_id"] != rec.Header().Get("X-Request-ID") {
		t.Fatalf("missing or inconsistent request id: %s", rec.Body.String())
	}
	return parsed
}

func TestBootstrapCreatesOneAccountScopedInstallationAndRetriesReturnItsID(t *testing.T) {
	app := newTestApp(t)
	body := `{"installation_id":"01ARZ3NDEKTSV4RRFFQ69G5FAV","device":{"platform":"ios","model":"iPhone","os_version":"26.0","app_version":"1.0.0","app_build":"1"}}`
	first := app.request(t, app.token(t, nil), body)
	if first.Code != http.StatusOK {
		t.Fatalf("first: %d %s", first.Code, first.Body.String())
	}
	result := responseData(t, first)
	data, ok := result["data"].(map[string]any)
	if !ok || data["account_id"] != "user_one" || data["device_id"] == "" {
		t.Fatalf("wrong result: %v", result)
	}
	retry := app.request(t, app.token(t, nil), body)
	if retry.Code != http.StatusOK {
		t.Fatalf("retry: %d %s", retry.Code, retry.Body.String())
	}
	if responseData(t, retry)["data"].(map[string]any)["device_id"] != data["device_id"] {
		t.Fatal("retry changed device ID")
	}
	if app.discoveryHits.Load() != 1 {
		t.Fatalf("WorkOS discovery repeated during bootstrap: %d", app.discoveryHits.Load())
	}
	other := app.request(t, app.token(t, map[string]any{"sub": "user_two"}), body)
	if other.Code != http.StatusOK {
		t.Fatalf("other account: %d %s", other.Code, other.Body.String())
	}
	if responseData(t, other)["data"].(map[string]any)["device_id"] == data["device_id"] {
		t.Fatal("two users share a server device ID")
	}
	var accounts, installations int64
	if err := app.db.SQL().QueryRow("SELECT COUNT(*) FROM accounts").Scan(&accounts); err != nil {
		t.Fatal(err)
	}
	if err := app.db.SQL().QueryRow("SELECT COUNT(*) FROM installations").Scan(&installations); err != nil {
		t.Fatal(err)
	}
	if accounts != 2 || installations != 2 {
		t.Fatalf("persisted accounts=%d installations=%d", accounts, installations)
	}
	for _, userID := range []string{"user_one", "user_two"} {
		var bound int
		if err := app.db.SQL().QueryRow("SELECT COUNT(*) FROM installations WHERE workos_user_id=?", userID).Scan(&bound); err != nil {
			t.Fatal(err)
		}
		if bound != 1 {
			t.Fatalf("%s has %d installations", userID, bound)
		}
	}
}

type stubEmails struct {
	email string
	err   error
	asked string
}

func (s *stubEmails) Email(_ context.Context, userID string) (string, error) {
	s.asked = userID
	return s.email, s.err
}

func (a *testApp) useEmails(emails bootstrap.EmailLookup) {
	a.handler = httpapi.New(bootstrap.NewWithEmails(a.verifier, a.db, emails, func() time.Time { return a.now }), a.db.Ready, slog.New(slog.NewJSONHandler(a.logs, nil)))
}

const validBootstrapBody = `{"installation_id":"01ARZ3NDEKTSV4RRFFQ69G5FAV","device":{"platform":"ios","model":"iPhone","os_version":"26.0","app_version":"1.0.0","app_build":"1"}}`

// The email comes from the lookup for the verified subject; an email claim in the token is ignored.
func TestBootstrapReturnsTheLookedUpEmailNotATokenClaim(t *testing.T) {
	app := newTestApp(t)
	emails := &stubEmails{email: "one@example.com"}
	app.useEmails(emails)
	rec := app.request(t, app.token(t, map[string]any{"email": "forged@example.com"}), validBootstrapBody)
	if rec.Code != http.StatusOK {
		t.Fatalf("bootstrap: %d %s", rec.Code, rec.Body.String())
	}
	data := responseData(t, rec)["data"].(map[string]any)
	if data["email"] != "one@example.com" || emails.asked != "user_one" {
		t.Fatalf("wrong email: %v asked=%q", data, emails.asked)
	}
}

func TestBootstrapOmitsEmailWhenUnavailable(t *testing.T) {
	for name, emails := range map[string]bootstrap.EmailLookup{
		"no lookup":     nil,
		"lookup failed": &stubEmails{err: errors.New("upstream down")},
	} {
		t.Run(name, func(t *testing.T) {
			app := newTestApp(t)
			app.useEmails(emails)
			rec := app.request(t, app.token(t, nil), validBootstrapBody)
			if rec.Code != http.StatusOK {
				t.Fatalf("bootstrap: %d %s", rec.Code, rec.Body.String())
			}
			data := responseData(t, rec)["data"].(map[string]any)
			if _, present := data["email"]; present || data["account_id"] != "user_one" {
				t.Fatalf("unexpected data: %v", data)
			}
		})
	}
}

func TestBootstrapAcceptsULIDAndReturnsULIDIdentifiers(t *testing.T) {
	app := newTestApp(t)
	body := `{"installation_id":"01ARZ3NDEKTSV4RRFFQ69G5FAV","device":{"platform":"ios","model":"iPhone","os_version":"26.0","app_version":"1.0.0","app_build":"1"}}`
	rec := app.request(t, app.token(t, nil), body)
	if rec.Code != http.StatusOK {
		t.Fatalf("bootstrap: %d %s", rec.Code, rec.Body.String())
	}
	deviceID := responseData(t, rec)["data"].(map[string]any)["device_id"].(string)
	if !canonicalULID.MatchString(deviceID) || !canonicalULID.MatchString(rec.Header().Get("X-Request-ID")) {
		t.Fatalf("noncanonical IDs: device=%q request=%q", deviceID, rec.Header().Get("X-Request-ID"))
	}
	var storedInstallationID string
	if err := app.db.SQL().QueryRow("SELECT installation_id FROM installations WHERE device_id = ?", deviceID).Scan(&storedInstallationID); err != nil {
		t.Fatal(err)
	}
	if storedInstallationID != "01ARZ3NDEKTSV4RRFFQ69G5FAV" {
		t.Fatalf("stored installation ID = %q", storedInstallationID)
	}
}

func TestBootstrapRetryUpdatesDeviceDetailsWithoutChangingDeviceID(t *testing.T) {
	app := newTestApp(t)
	token := app.token(t, nil)
	firstBody := `{"installation_id":"01ARZ3NDEKTSV4RRFFQ69G5FAV","device":{"platform":"ios","model":"iPhone","os_version":"26.0","app_version":"1.0.0","app_build":"1"}}`
	updatedBody := `{"installation_id":"01ARZ3NDEKTSV4RRFFQ69G5FAV","device":{"platform":"ios","model":"iPhone","os_version":"26.1","app_version":"1.0.1","app_build":"2"}}`
	first := app.request(t, token, firstBody)
	updated := app.request(t, token, updatedBody)
	if first.Code != http.StatusOK || updated.Code != http.StatusOK {
		t.Fatalf("first %d, retry %d", first.Code, updated.Code)
	}
	id := responseData(t, first)["data"].(map[string]any)["device_id"]
	if responseData(t, updated)["data"].(map[string]any)["device_id"] != id {
		t.Fatal("metadata update changed device ID")
	}
	var osVersion, appVersion, appBuild string
	if err := app.db.SQL().QueryRow("SELECT os_version, app_version, app_build FROM installations WHERE device_id=?", id).Scan(&osVersion, &appVersion, &appBuild); err != nil {
		t.Fatal(err)
	}
	if osVersion != "26.1" || appVersion != "1.0.1" || appBuild != "2" {
		t.Fatalf("metadata not updated: %s %s %s", osVersion, appVersion, appBuild)
	}
}

func TestBootstrapTreatsULIDCaseAsSameInstallation(t *testing.T) {
	app := newTestApp(t)
	token := app.token(t, nil)
	lower := `{"installation_id":"01arz3ndektsv4rrffq69g5fav","device":{"platform":"ios","model":"iPhone","os_version":"26.0","app_version":"1.0.0","app_build":"1"}}`
	upper := `{"installation_id":"01ARZ3NDEKTSV4RRFFQ69G5FAV","device":{"platform":"ios","model":"iPhone","os_version":"26.0","app_version":"1.0.0","app_build":"1"}}`
	first := app.request(t, token, lower)
	retry := app.request(t, token, upper)
	if first.Code != http.StatusOK || retry.Code != http.StatusOK {
		t.Fatalf("first %d, retry %d", first.Code, retry.Code)
	}
	if responseData(t, first)["data"].(map[string]any)["device_id"] != responseData(t, retry)["data"].(map[string]any)["device_id"] {
		t.Fatal("ULID case created two devices")
	}
}

func TestBootstrapRejectsUnverifiedTokensWithoutWritingRows(t *testing.T) {
	app := newTestApp(t)
	body := `{"installation_id":"01ARZ3NDEKTSV4RRFFQ69G5FAV","device":{"platform":"ios","model":"iPhone","os_version":"26.0","app_version":"1.0.0","app_build":"1"}}`
	wrongKey, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	original := app.key
	app.key = wrongKey
	forged := app.token(t, nil)
	app.key = original
	cases := map[string]string{
		"missing bearer":    "",
		"invalid signature": forged,
		"expired":           app.token(t, map[string]any{"exp": app.now.Add(-time.Second).Unix()}),
		"wrong issuer":      app.token(t, map[string]any{"iss": "https://attacker.example"}),
		"bare API issuer":   app.token(t, map[string]any{"iss": app.jwks.URL}),
		"wrong client":      app.token(t, map[string]any{"client_id": "client_other"}),
		"missing session":   app.token(t, map[string]any{"sid": nil}),
		"missing subject":   app.token(t, map[string]any{"sub": nil}),
		"missing expiry":    app.token(t, map[string]any{"exp": nil}),
		"missing issued at": app.token(t, map[string]any{"iat": nil}),
		"future issued at":  app.token(t, map[string]any{"iat": app.now.Add(time.Hour).Unix()}),
	}
	for name, token := range cases {
		t.Run(name, func(t *testing.T) {
			rec := app.request(t, token, body)
			if rec.Code != http.StatusUnauthorized {
				t.Fatalf("%d %s", rec.Code, rec.Body.String())
			}
			parsed := responseData(t, rec)
			if parsed["data"] != nil || parsed["error"].(map[string]any)["code"] != "unauthorized" {
				t.Fatalf("%v", parsed)
			}
		})
	}
	var count int64
	if err := app.db.SQL().QueryRow("SELECT COUNT(*) FROM installations").Scan(&count); err != nil {
		t.Fatal(err)
	}
	if count != 0 {
		t.Fatalf("unverified token persisted %d installations", count)
	}
	if strings.Contains(app.logs.String(), forged) || strings.Contains(app.logs.String(), "session_one") {
		t.Fatal("secret in logs")
	}
}

func TestBootstrapRejectsMalformedInputAndDoesNotLogIt(t *testing.T) {
	app := newTestApp(t)
	token := app.token(t, nil)
	cases := map[string]string{
		"malformed JSON":      `{"installation_id":`,
		"bad ULID":            `{"installation_id":"123","device":{"platform":"ios","model":"iPhone","os_version":"26.0","app_version":"1.0.0","app_build":"1"}}`,
		"UUID format":         `{"installation_id":"11111111-1111-4111-8111-111111111111","device":{"platform":"ios","model":"iPhone","os_version":"26.0","app_version":"1.0.0","app_build":"1"}}`,
		"zero ULID":           `{"installation_id":"00000000000000000000000000","device":{"platform":"ios","model":"iPhone","os_version":"26.0","app_version":"1.0.0","app_build":"1"}}`,
		"overflow ULID":       `{"installation_id":"8ZZZZZZZZZZZZZZZZZZZZZZZZZ","device":{"platform":"ios","model":"iPhone","os_version":"26.0","app_version":"1.0.0","app_build":"1"}}`,
		"unknown field":       `{"installation_id":"01ARZ3NDEKTSV4RRFFQ69G5FAV","password":"private-password"}`,
		"missing device":      `{"installation_id":"01ARZ3NDEKTSV4RRFFQ69G5FAV"}`,
		"physical identifier": `{"installation_id":"01ARZ3NDEKTSV4RRFFQ69G5FAV","device":{"platform":"ios","model":"Sifatul's iPhone","os_version":"26.0","app_version":"1.0.0","app_build":"1"}}`,
	}
	for name, body := range cases {
		t.Run(name, func(t *testing.T) {
			rec := app.request(t, token, body)
			if rec.Code != http.StatusBadRequest {
				t.Fatalf("%d %s", rec.Code, rec.Body.String())
			}
			parsed := responseData(t, rec)
			if parsed["error"].(map[string]any)["code"] != "invalid_request" {
				t.Fatalf("%v", parsed)
			}
		})
	}
	if strings.Contains(app.logs.String(), "private-password") || strings.Contains(app.logs.String(), token) {
		t.Fatal("request secrets logged")
	}
	var count int64
	if err := app.db.SQL().QueryRow("SELECT COUNT(*) FROM installations").Scan(&count); err != nil {
		t.Fatal(err)
	}
	if count != 0 {
		t.Fatalf("bad input persisted %d installations", count)
	}
}

func TestBootstrapRejectsOversizedBodyWithStableError(t *testing.T) {
	app := newTestApp(t)
	body := `{"installation_id":"01ARZ3NDEKTSV4RRFFQ69G5FAV","device":{"platform":"ios","model":"iPhone","os_version":"26.0","app_version":"1.0.0","app_build":"1"}}` + strings.Repeat(" ", 17*1024)
	rec := app.request(t, app.token(t, nil), body)
	if rec.Code != http.StatusRequestEntityTooLarge {
		t.Fatalf("%d %s", rec.Code, rec.Body.String())
	}
	if responseData(t, rec)["error"].(map[string]any)["code"] != "payload_too_large" {
		t.Fatal(rec.Body.String())
	}
}

func TestHealthAndReadinessUseCommonEnvelope(t *testing.T) {
	app := newTestApp(t)
	for _, path := range []string{"/healthz", "/readyz"} {
		req := httptest.NewRequest(http.MethodGet, path, nil)
		rec := httptest.NewRecorder()
		app.handler.ServeHTTP(rec, req)
		if rec.Code != http.StatusOK {
			t.Fatalf("%s: %d %s", path, rec.Code, rec.Body.String())
		}
		if responseData(t, rec)["data"] == nil {
			t.Fatalf("%s missing data", path)
		}
	}
}

func TestReadinessFailsWhenDatabaseBecomesUnavailable(t *testing.T) {
	app := newTestApp(t)
	if err := app.db.Close(); err != nil {
		t.Fatal(err)
	}
	req := httptest.NewRequest(http.MethodGet, "/readyz", nil)
	rec := httptest.NewRecorder()
	app.handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusServiceUnavailable {
		t.Fatalf("%d %s", rec.Code, rec.Body.String())
	}
	parsed := responseData(t, rec)
	if parsed["error"].(map[string]any)["code"] != "service_unavailable" {
		t.Fatalf("%v", parsed)
	}
}

func TestBootstrappingDoesNotPersistCredentialsOrPIN(t *testing.T) {
	app := newTestApp(t)
	token := app.token(t, nil)
	body := `{"installation_id":"01ARZ3NDEKTSV4RRFFQ69G5FAV","device":{"platform":"ios","model":"iPhone","os_version":"26.0","app_version":"1.0.0","app_build":"1"}}`
	rec := app.request(t, token, body)
	if rec.Code != http.StatusOK {
		t.Fatalf("%d %s", rec.Code, rec.Body.String())
	}
	if strings.Contains(app.logs.String()+rec.Body.String(), token) {
		t.Fatal("token exposed")
	}
	tables, err := app.db.SQL().Query("SELECT sql FROM sqlite_master WHERE type='table'")
	if err != nil {
		t.Fatal(err)
	}
	defer tables.Close()
	for tables.Next() {
		var ddl string
		if err := tables.Scan(&ddl); err != nil {
			t.Fatal(err)
		}
		for _, forbidden := range []string{"access_token", "refresh_token", "password", "pin"} {
			if strings.Contains(strings.ToLower(ddl), forbidden) {
				t.Fatalf("credential field in schema: %s", ddl)
			}
		}
	}
}

func TestUnknownPathIsNotCopiedIntoLogs(t *testing.T) {
	app := newTestApp(t)
	req := httptest.NewRequest(http.MethodGet, "/private-token-value", nil)
	rec := httptest.NewRecorder()
	app.handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusNotFound {
		t.Fatalf("%d %s", rec.Code, rec.Body.String())
	}
	if strings.Contains(app.logs.String(), "private-token-value") {
		t.Fatal("untrusted path leaked into logs")
	}
}

// The request line names the route so an operator can tell a health probe from a bootstrap, but it logs only
// paths the API serves, never the query string or an unmatched path someone typed.
func TestRequestLogNamesTheRouteWithoutQueryOrUnknownPath(t *testing.T) {
	app := newTestApp(t)
	cases := []struct{ target, want string }{
		{"/readyz?token=query-secret", "/readyz"},
		{"/healthz", "/healthz"},
		{"/v1/device/bootstrap?code=query-secret", "/v1/device/bootstrap"},
		{"/private-path-secret?x=query-secret", "unmatched"},
	}
	for _, c := range cases {
		app.logs.Reset()
		app.handler.ServeHTTP(httptest.NewRecorder(), httptest.NewRequest(http.MethodGet, c.target, nil))
		var line map[string]any
		if err := json.Unmarshal(app.logs.Bytes(), &line); err != nil {
			t.Fatalf("%s: %v in %q", c.target, err, app.logs.String())
		}
		if line["msg"] != "request" || line["path"] != c.want {
			t.Errorf("%s: logged %v, want path %q", c.target, line, c.want)
		}
		if strings.Contains(app.logs.String(), "secret") {
			t.Errorf("%s: query or unknown path leaked: %s", c.target, app.logs.String())
		}
	}
}

func TestForgedTokensDoNotTriggerRepeatedJWKSFetches(t *testing.T) {
	app := newTestApp(t)
	body := `{"installation_id":"01ARZ3NDEKTSV4RRFFQ69G5FAV","device":{"platform":"ios","model":"iPhone","os_version":"26.0","app_version":"1.0.0","app_build":"1"}}`
	app.request(t, app.token(t, nil), body)
	initial := app.jwksHits.Load()
	wrongKey, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	app.key = wrongKey
	for range 3 {
		rec := app.request(t, app.token(t, nil), body)
		if rec.Code != http.StatusUnauthorized {
			t.Fatalf("%d %s", rec.Code, rec.Body.String())
		}
	}
	if app.jwksHits.Load() != initial {
		t.Fatalf("forged requests caused %d extra JWKS fetches", app.jwksHits.Load()-initial)
	}
}

func TestBootstrapFailsClosedWhenJWKSIsUnavailable(t *testing.T) {
	app := newTestApp(t)
	app.jwks.Close()
	body := `{"installation_id":"01ARZ3NDEKTSV4RRFFQ69G5FAV","device":{"platform":"ios","model":"iPhone","os_version":"26.0","app_version":"1.0.0","app_build":"1"}}`
	rec := app.request(t, app.token(t, nil), body)
	if rec.Code != http.StatusServiceUnavailable {
		t.Fatalf("%d %s", rec.Code, rec.Body.String())
	}
	if responseData(t, rec)["error"].(map[string]any)["code"] != "service_unavailable" {
		t.Fatal(rec.Body.String())
	}
	var count int
	if err := app.db.SQL().QueryRow("SELECT COUNT(*) FROM accounts").Scan(&count); err != nil {
		t.Fatal(err)
	}
	if count != 0 {
		t.Fatalf("JWKS outage wrote %d accounts", count)
	}
}
