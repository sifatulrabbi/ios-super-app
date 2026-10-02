package httpapi_test

import (
	"context"
	"errors"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/sifatulrabbi/ios-super-app/internal/bootstrap"
	"github.com/sifatulrabbi/ios-super-app/internal/httpapi"
	"github.com/sifatulrabbi/ios-super-app/internal/logout"
	"github.com/sifatulrabbi/ios-super-app/internal/workos"
)

// recordingRevoker stands in for WorkOS's session revoke endpoint.
type recordingRevoker struct {
	mu       sync.Mutex
	sessions []string
	fail     error
}

func (r *recordingRevoker) RevokeSession(_ context.Context, sessionID string) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.sessions = append(r.sessions, sessionID)
	return r.fail
}

func (r *recordingRevoker) revoked() []string {
	r.mu.Lock()
	defer r.mu.Unlock()
	return append([]string(nil), r.sessions...)
}

type logoutApp struct {
	*testApp
	revoker *recordingRevoker
}

func newLogoutApp(t *testing.T) *logoutApp {
	t.Helper()
	app := newTestApp(t)
	revoker := &recordingRevoker{}
	service, err := logout.New(app.verifier, app.db, revoker, func() time.Time { return app.now })
	if err != nil {
		t.Fatal(err)
	}
	app.handler = httpapi.New(bootstrap.New(app.verifier, app.db, func() time.Time { return app.now }), app.db.Ready, slog.New(slog.NewJSONHandler(app.logs, nil)), httpapi.WithLogout(service))
	if rec := app.request(t, app.token(t, nil), validBootstrapBody); rec.Code != http.StatusOK {
		t.Fatalf("bootstrap: %d %s", rec.Code, rec.Body.String())
	}
	return &logoutApp{testApp: app, revoker: revoker}
}

func (f *logoutApp) logout(t *testing.T, token, body string) *httptest.ResponseRecorder {
	t.Helper()
	req := httptest.NewRequest(http.MethodPost, "/v1/auth/logout", strings.NewReader(body))
	req.Header.Set("Content-Type", "application/json")
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	rec := httptest.NewRecorder()
	f.handler.ServeHTTP(rec, req)
	return rec
}

func (f *logoutApp) signedOutAt(t *testing.T, installationID string) *string {
	t.Helper()
	return f.signedOutAtFor(t, "user_one", installationID)
}

func (f *logoutApp) signedOutAtFor(t *testing.T, userID, installationID string) *string {
	t.Helper()
	var stamp *string
	if err := f.db.SQL().QueryRow(`SELECT signed_out_at FROM installations WHERE workos_user_id = ? AND installation_id = ?`, userID, installationID).Scan(&stamp); err != nil {
		t.Fatal(err)
	}
	return stamp
}

func logoutData(t *testing.T, rec *httptest.ResponseRecorder) map[string]any {
	t.Helper()
	if rec.Code != http.StatusOK {
		t.Fatalf("status %d: %s", rec.Code, rec.Body.String())
	}
	data, ok := responseData(t, rec)["data"].(map[string]any)
	if !ok {
		t.Fatalf("no data: %s", rec.Body.String())
	}
	return data
}

const logoutBody = `{"installation_id":"` + installA + `"}`

func TestLogoutMarksTheInstallationSignedOutAndRevokesTheSession(t *testing.T) {
	f := newLogoutApp(t)

	rec := f.logout(t, f.token(t, nil), logoutBody)

	data := logoutData(t, rec)
	if data["signed_out"] != true || data["session_revoked"] != true {
		t.Fatalf("data = %v", data)
	}
	if rec.Header().Get("Cache-Control") != "no-store" {
		t.Fatal("logout response may be cached")
	}
	if got := f.revoker.revoked(); len(got) != 1 || got[0] != "session_one" {
		t.Fatalf("revoked %v", got)
	}
	stamp := f.signedOutAt(t, installA)
	if stamp == nil || *stamp != f.now.UTC().Format(time.RFC3339Nano) {
		t.Fatalf("signed_out_at = %v", stamp)
	}
}

// A retry, or a second tap, is the same logout: it succeeds again and keeps the first sign-out time. WorkOS may refuse
// to revoke a session that is already over, which only shows in session_revoked.
func TestLogoutIsIdempotent(t *testing.T) {
	f := newLogoutApp(t)
	token := f.token(t, nil)
	logoutData(t, f.logout(t, token, logoutBody))
	// The test clock is fixed, so date the first sign-out earlier to tell a kept stamp from a rewritten one.
	const first = "2020-01-01T00:00:00Z"
	if _, err := f.db.SQL().Exec(`UPDATE installations SET signed_out_at = ?`, first); err != nil {
		t.Fatal(err)
	}
	f.revoker.fail = errors.New("session already revoked")

	data := logoutData(t, f.logout(t, token, logoutBody))

	if data["signed_out"] != true || data["session_revoked"] != false {
		t.Fatalf("data = %v", data)
	}
	if got := *f.signedOutAt(t, installA); got != first {
		t.Fatalf("signed_out_at moved from %s to %s", first, got)
	}
}

func TestLogoutStillSucceedsWhenWorkOSCannotRevoke(t *testing.T) {
	f := newLogoutApp(t)
	f.revoker.fail = errors.New("workos unavailable")

	data := logoutData(t, f.logout(t, f.token(t, nil), logoutBody))

	if data["signed_out"] != true || data["session_revoked"] != false {
		t.Fatalf("data = %v", data)
	}
	if f.signedOutAt(t, installA) == nil {
		t.Fatal("installation not marked signed out")
	}
	if !strings.Contains(f.logs.String(), `"session_revoke":"failed"`) {
		t.Fatalf("revoke failure not logged: %s", f.logs.String())
	}
}

// Signing in again on the same installation clears the mark.
func TestBootstrapAfterLogoutClearsTheSignedOutMark(t *testing.T) {
	f := newLogoutApp(t)
	token := f.token(t, nil)
	logoutData(t, f.logout(t, token, logoutBody))

	if rec := f.request(t, token, validBootstrapBody); rec.Code != http.StatusOK {
		t.Fatalf("bootstrap: %d", rec.Code)
	}

	if stamp := f.signedOutAt(t, installA); stamp != nil {
		t.Fatalf("signed_out_at = %s after signing in again", *stamp)
	}
}

func TestLogoutOfAnInstallationTheAccountNeverBootstrappedStillRevokes(t *testing.T) {
	f := newLogoutApp(t)

	data := logoutData(t, f.logout(t, f.token(t, nil), `{"installation_id":"`+installB+`"}`))

	if data["signed_out"] != true || data["session_revoked"] != true {
		t.Fatalf("data = %v", data)
	}
	var installations int
	if err := f.db.SQL().QueryRow(`SELECT COUNT(*) FROM installations`).Scan(&installations); err != nil {
		t.Fatal(err)
	}
	if installations != 1 {
		t.Fatal("logout created an installation")
	}
}

// Two accounts on one installation are two rows: a logout stamps only the token's own account and revokes only its
// session.
func TestLogoutStampsOnlyTheTokensAccountAndRevokesOnlyItsSession(t *testing.T) {
	f := newLogoutApp(t)
	userTwo := f.token(t, map[string]any{"sub": "user_two", "sid": "session_two"})
	if rec := f.request(t, userTwo, validBootstrapBody); rec.Code != http.StatusOK {
		t.Fatalf("bootstrap user_two: %d %s", rec.Code, rec.Body.String())
	}

	logoutData(t, f.logout(t, userTwo, logoutBody))

	if f.signedOutAtFor(t, "user_two", installA) == nil {
		t.Fatal("user_two's installation not stamped")
	}
	if stamp := f.signedOutAtFor(t, "user_one", installA); stamp != nil {
		t.Fatalf("user_one's installation stamped by user_two's logout: %s", *stamp)
	}
	if got := f.revoker.revoked(); len(got) != 1 || got[0] != "session_two" {
		t.Fatalf("revoked %v", got)
	}
}

func TestLogoutWithAnotherAccountsInstallationStampsNothing(t *testing.T) {
	f := newLogoutApp(t)
	userTwo := f.token(t, map[string]any{"sub": "user_two", "sid": "session_two"})

	data := logoutData(t, f.logout(t, userTwo, logoutBody))

	if data["signed_out"] != true {
		t.Fatalf("data = %v", data)
	}
	if stamp := f.signedOutAt(t, installA); stamp != nil {
		t.Fatalf("user_one's installation stamped by user_two: %s", *stamp)
	}
	var stamped int
	if err := f.db.SQL().QueryRow(`SELECT COUNT(*) FROM installations WHERE signed_out_at IS NOT NULL`).Scan(&stamped); err != nil {
		t.Fatal(err)
	}
	if stamped != 0 {
		t.Fatalf("%d installations stamped", stamped)
	}
	if !strings.Contains(f.logs.String(), `"installation":"unknown"`) {
		t.Fatalf("unknown installation not logged: %s", f.logs.String())
	}
}

// The revoke's failure reason is logged; it never carries the session ID or WorkOS's response.
func TestLogoutLogsTheRevokeFailureReason(t *testing.T) {
	f := newLogoutApp(t)
	f.revoker.fail = &workos.RevokeError{Reason: workos.RevokeReasonStatus, Status: http.StatusBadRequest}

	data := logoutData(t, f.logout(t, f.token(t, nil), logoutBody))

	if data["session_revoked"] != false {
		t.Fatalf("data = %v", data)
	}
	logs := f.logs.String()
	if !strings.Contains(logs, `"revoke_reason":"status"`) || !strings.Contains(logs, `"workos_status":400`) {
		t.Fatalf("revoke reason not logged: %s", logs)
	}
}

func TestLogoutRequiresAVerifiedTokenWithASession(t *testing.T) {
	f := newLogoutApp(t)
	for name, token := range map[string]string{
		"missing":      "",
		"expired":      f.token(t, map[string]any{"exp": f.now.Add(-time.Second).Unix()}),
		"no session":   f.token(t, map[string]any{"sid": nil}),
		"wrong client": f.token(t, map[string]any{"client_id": "client_other"}),
		"garbage":      "not-a-jwt",
	} {
		t.Run(name, func(t *testing.T) {
			expectError(t, f.logout(t, token, logoutBody), http.StatusUnauthorized, "unauthorized")
		})
	}
	if got := f.revoker.revoked(); len(got) != 0 {
		t.Fatalf("revoked %v without a verified token", got)
	}
	if f.signedOutAt(t, installA) != nil {
		t.Fatal("installation marked signed out without a verified token")
	}
}

func TestLogoutRejectsMalformedRequests(t *testing.T) {
	f := newLogoutApp(t)
	token := f.token(t, nil)
	for name, body := range map[string]string{
		"empty":         ``,
		"no id":         `{}`,
		"bad id":        `{"installation_id":"not-a-ulid"}`,
		"unknown field": `{"installation_id":"` + installA + `","extra":1}`,
		"two values":    logoutBody + logoutBody,
	} {
		t.Run(name, func(t *testing.T) {
			expectError(t, f.logout(t, token, body), http.StatusBadRequest, "invalid_request")
		})
	}
	expectError(t, f.logout(t, token, `{"installation_id":"`+strings.Repeat("A", 9*1024)+`"}`), http.StatusRequestEntityTooLarge, "payload_too_large")

	req := httptest.NewRequest(http.MethodPost, "/v1/auth/logout", strings.NewReader(logoutBody))
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set("Content-Type", "text/plain")
	rec := httptest.NewRecorder()
	f.handler.ServeHTTP(rec, req)
	expectError(t, rec, http.StatusUnsupportedMediaType, "unsupported_media_type")

	rec = httptest.NewRecorder()
	f.handler.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/v1/auth/logout", nil))
	expectError(t, rec, http.StatusMethodNotAllowed, "method_not_allowed")

	if len(f.revoker.revoked()) != 0 {
		t.Fatal("a malformed logout revoked the session")
	}
}

func TestLogoutAcceptsALowercaseInstallationID(t *testing.T) {
	f := newLogoutApp(t)

	logoutData(t, f.logout(t, f.token(t, nil), `{"installation_id":"`+strings.ToLower(installA)+`"}`))

	if f.signedOutAt(t, installA) == nil {
		t.Fatal("lowercase installation ID did not match the stored one")
	}
}

func TestLogoutNeverLogsTheTokenSessionOrIdentifiers(t *testing.T) {
	f := newLogoutApp(t)
	token := f.token(t, map[string]any{"sid": "session_secretvalue"})
	f.logs.Reset()

	logoutData(t, f.logout(t, token, logoutBody))
	f.revoker.fail = errors.New("upstream said session_secretvalue is gone")
	logoutData(t, f.logout(t, token, logoutBody))

	logs := f.logs.String()
	for _, secret := range []string{token, "session_secretvalue", "user_one", installA} {
		if strings.Contains(logs, secret) {
			t.Fatalf("logs contain %q: %s", secret, logs)
		}
	}
	if !strings.Contains(logs, `"msg":"logout"`) {
		t.Fatalf("no logout outcome logged: %s", logs)
	}
}

// failingStore stands in for a database that cannot write the stamp.
type failingStore struct{}

func (failingStore) MarkSignedOut(context.Context, string, string, time.Time) (bool, error) {
	return false, errors.New("disk I/O error near user_one")
}

// A stamp that cannot be written is a 500, but the session the person asked to end is still revoked, and the one log
// line names only the error's type.
func TestLogoutStoreFailureIsAnInternalErrorButStillRevokes(t *testing.T) {
	app := newTestApp(t)
	revoker := &recordingRevoker{}
	service, err := logout.New(app.verifier, failingStore{}, revoker, func() time.Time { return app.now })
	if err != nil {
		t.Fatal(err)
	}
	f := &logoutApp{testApp: app, revoker: revoker}
	f.handler = httpapi.New(nil, app.db.Ready, slog.New(slog.NewJSONHandler(app.logs, nil)), httpapi.WithLogout(service))

	expectError(t, f.logout(t, app.token(t, nil), logoutBody), http.StatusInternalServerError, "internal_error")

	if got := revoker.revoked(); len(got) != 1 {
		t.Fatalf("revoked %v", got)
	}
	logs := app.logs.String()
	if strings.Count(logs, `"msg":"logout"`) != 1 || !strings.Contains(logs, `"outcome":"internal_error"`) || !strings.Contains(logs, `"error_class":"*errors.errorString"`) {
		t.Fatalf("unexpected logs: %s", logs)
	}
	for _, secret := range []string{"user_one", "disk I/O", "session_one", installA} {
		if strings.Contains(logs, secret) {
			t.Fatalf("logs contain %q: %s", secret, logs)
		}
	}
}

func TestVerifySessionReturnsTheTokensSessionID(t *testing.T) {
	app := newTestApp(t)

	userID, sessionID, err := app.verifier.VerifySession(context.Background(), app.token(t, map[string]any{"sid": "session_01HQSXZGF8FHF7A9ZZFCW4387R"}))

	if err != nil || userID != "user_one" || sessionID != "session_01HQSXZGF8FHF7A9ZZFCW4387R" {
		t.Fatalf("got %q %q %v", userID, sessionID, err)
	}
}

func TestLogoutReportsUnavailableWhenNotConfigured(t *testing.T) {
	app := newTestApp(t)
	req := httptest.NewRequest(http.MethodPost, "/v1/auth/logout", strings.NewReader(logoutBody))
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Authorization", "Bearer "+app.token(t, nil))
	rec := httptest.NewRecorder()

	app.handler.ServeHTTP(rec, req)

	expectError(t, rec, http.StatusServiceUnavailable, "service_unavailable")
}

func TestLogoutReportsAVerificationOutageAsUnavailable(t *testing.T) {
	// A verifier that never fetched the signing keys, with the key endpoint down.
	app := newTestApp(t)
	app.jwks.Close()
	revoker := &recordingRevoker{}
	service, err := logout.New(app.verifier, app.db, revoker, func() time.Time { return app.now })
	if err != nil {
		t.Fatal(err)
	}
	f := &logoutApp{testApp: app, revoker: revoker}
	f.handler = httpapi.New(nil, app.db.Ready, slog.New(slog.NewJSONHandler(app.logs, nil)), httpapi.WithLogout(service))

	expectError(t, f.logout(t, app.token(t, nil), logoutBody), http.StatusServiceUnavailable, "service_unavailable")
	if len(revoker.revoked()) != 0 {
		t.Fatal("revoked without verifying the token")
	}
}
