package httpapi_test

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/hex"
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
	"github.com/sifatulrabbi/ios-super-app/internal/ids"
	"github.com/sifatulrabbi/ios-super-app/internal/recovery"
)

const (
	installA = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
	installB = "01ARZ3NDEKTSV4RRFFQ69G5FAW"
)

type delivered struct{ accountID, challengeID string }

// captureDelivery records what Start hands to the delivery port; the operator then issues the code.
type captureDelivery struct {
	mu    sync.Mutex
	calls []delivered
	err   error
}

func (d *captureDelivery) Deliver(_ context.Context, accountID, challengeID string) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.calls = append(d.calls, delivered{accountID, challengeID})
	return d.err
}

func (d *captureDelivery) last(t *testing.T) delivered {
	t.Helper()
	d.mu.Lock()
	defer d.mu.Unlock()
	if len(d.calls) == 0 {
		t.Fatal("nothing delivered")
	}
	return d.calls[len(d.calls)-1]
}

func (d *captureDelivery) count() int {
	d.mu.Lock()
	defer d.mu.Unlock()
	return len(d.calls)
}

type mutableClock struct {
	mu  sync.Mutex
	now time.Time
}

func (c *mutableClock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.now
}

func (c *mutableClock) advance(d time.Duration) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.now = c.now.Add(d)
}

type recoveryApp struct {
	*testApp
	delivery *captureDelivery
	operator *recovery.Operator
	clock    *mutableClock
	key      []byte
}

func newRecoveryApp(t *testing.T) *recoveryApp {
	t.Helper()
	app := newTestApp(t)
	f := &recoveryApp{testApp: app, delivery: &captureDelivery{}, clock: &mutableClock{now: app.now}, key: bytes.Repeat([]byte{0x5a}, 32)}
	service, err := recovery.New(recovery.Config{Verifier: app.verifier, Delivery: f.delivery, Store: app.db, Key: f.key, Clock: f.clock.Now})
	if err != nil {
		t.Fatal(err)
	}
	if f.operator, err = recovery.NewOperator(app.db, f.key, f.clock.Now); err != nil {
		t.Fatal(err)
	}
	app.handler = httpapi.New(bootstrap.New(app.verifier, app.db, func() time.Time { return app.now }), app.db.Ready, slog.New(slog.NewJSONHandler(app.logs, nil)), httpapi.WithRecovery(service))
	f.bootstrap(t, app.token(t, nil), installA)
	return f
}

func (f *recoveryApp) bootstrap(t *testing.T, token, installationID string) {
	t.Helper()
	body := strings.Replace(validBootstrapBody, installA, installationID, 1)
	if rec := f.request(t, token, body); rec.Code != http.StatusOK {
		t.Fatalf("bootstrap: %d %s", rec.Code, rec.Body.String())
	}
}

func (f *recoveryApp) post(t *testing.T, path, token, body string) *httptest.ResponseRecorder {
	t.Helper()
	req := httptest.NewRequest(http.MethodPost, path, strings.NewReader(body))
	req.Header.Set("Content-Type", "application/json")
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	rec := httptest.NewRecorder()
	f.handler.ServeHTTP(rec, req)
	return rec
}

func (f *recoveryApp) start(t *testing.T, token, installationID string) *httptest.ResponseRecorder {
	t.Helper()
	return f.post(t, "/v1/pin-recovery/start", token, `{"installation_id":"`+installationID+`"}`)
}

// startOK starts a challenge, has the operator issue a code for it, and returns its ID and the code.
func (f *recoveryApp) startOK(t *testing.T, token, installationID string) (string, string) {
	t.Helper()
	rec := f.start(t, token, installationID)
	if rec.Code != http.StatusOK {
		t.Fatalf("start: %d %s", rec.Code, rec.Body.String())
	}
	data := responseData(t, rec)["data"].(map[string]any)
	id, _ := data["challenge_id"].(string)
	if !canonicalULID.MatchString(id) {
		t.Fatalf("challenge_id = %v", data["challenge_id"])
	}
	return id, f.issue(t, f.delivery.last(t).accountID, installationID, id)
}

// issue plays the operator: it issues a code for the account's pending challenge on the installation, which must
// be challengeID.
func (f *recoveryApp) issue(t *testing.T, accountID, installationID, challengeID string) string {
	t.Helper()
	normalized, err := ids.Normalize(installationID)
	if err != nil {
		t.Fatal(err)
	}
	issued, err := f.operator.Issue(context.Background(), accountID, normalized)
	if err != nil {
		t.Fatalf("issue: %v", err)
	}
	if issued.ChallengeID != challengeID {
		t.Fatalf("issued for %s, want %s", issued.ChallengeID, challengeID)
	}
	return issued.Code
}

func (f *recoveryApp) verify(t *testing.T, token, installationID, challengeID, code string) *httptest.ResponseRecorder {
	t.Helper()
	return f.post(t, "/v1/pin-recovery/verify", token, `{"installation_id":"`+installationID+`","challenge_id":"`+challengeID+`","code":"`+code+`"}`)
}

func (f *recoveryApp) count(t *testing.T, query string, args ...any) int {
	t.Helper()
	var n int
	if err := f.db.SQL().QueryRow(query, args...).Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}

func errorCode(t *testing.T, rec *httptest.ResponseRecorder) string {
	t.Helper()
	parsed := responseData(t, rec)
	if parsed["data"] != nil {
		t.Fatalf("error response carries data: %s", rec.Body.String())
	}
	e, ok := parsed["error"].(map[string]any)
	if !ok {
		t.Fatalf("no error: %s", rec.Body.String())
	}
	return e["code"].(string)
}

func wrongCode(code string) string {
	if code == "000000" {
		return "000001"
	}
	return "000000"
}

func expectError(t *testing.T, rec *httptest.ResponseRecorder, status int, code string) {
	t.Helper()
	if rec.Code != status {
		t.Fatalf("status %d, want %d: %s", rec.Code, status, rec.Body.String())
	}
	if got := errorCode(t, rec); got != code {
		t.Fatalf("code %q, want %q", got, code)
	}
}

func TestRecoveryStartRecordsAChallengeForTheOperatorAndVerifyConsumesTheIssuedCodeOnce(t *testing.T) {
	f := newRecoveryApp(t)
	token := f.token(t, nil)
	rec := f.start(t, token, strings.ToLower(installA))
	if rec.Code != http.StatusOK || rec.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("start: %d %s", rec.Code, rec.Body.String())
	}
	data := responseData(t, rec)["data"].(map[string]any)
	if data["expires_at"] != f.now.Add(10*time.Minute).UTC().Format(time.RFC3339) || len(data) != 2 {
		t.Fatalf("start data: %v", data)
	}
	challengeID := data["challenge_id"].(string)
	if got := f.delivery.last(t); got != (delivered{"user_one", challengeID}) {
		t.Fatalf("delivered %+v", got)
	}
	// Before the operator issues a code, no code opens the challenge.
	expectError(t, f.verify(t, token, installA, challengeID, "123456"), http.StatusUnprocessableEntity, "recovery_invalid_code")
	code := f.issue(t, "user_one", installA, challengeID)
	if !regexpSixDigits(code) {
		t.Fatalf("issued code %q", code)
	}

	ok := f.verify(t, token, installA, challengeID, code)
	if ok.Code != http.StatusOK || ok.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("verify: %d %s", ok.Code, ok.Body.String())
	}
	if verified := responseData(t, ok)["data"].(map[string]any)["verified"]; verified != true {
		t.Fatalf("verify data: %s", ok.Body.String())
	}
	expectError(t, f.verify(t, token, installA, challengeID, code), http.StatusNotFound, "recovery_no_challenge")
}

func regexpSixDigits(code string) bool {
	if len(code) != 6 {
		return false
	}
	for _, r := range code {
		if r < '0' || r > '9' {
			return false
		}
	}
	return true
}

func TestRecoveryRequiresAVerifiedTokenAndAnInstallationBoundToItsAccount(t *testing.T) {
	f := newRecoveryApp(t)
	f.bootstrap(t, f.token(t, map[string]any{"sub": "user_two"}), installB)
	cases := map[string]struct {
		token          string
		installationID string
		status         int
		code           string
	}{
		"missing bearer":              {"", installA, http.StatusUnauthorized, "unauthorized"},
		"expired token":               {f.token(t, map[string]any{"exp": f.now.Add(-time.Second).Unix()}), installA, http.StatusUnauthorized, "unauthorized"},
		"wrong client":                {f.token(t, map[string]any{"client_id": "client_other"}), installA, http.StatusUnauthorized, "unauthorized"},
		"never bootstrapped":          {f.token(t, nil), "01ARZ3NDEKTSV4RRFFQ69G5FAX", http.StatusForbidden, "installation_not_bound"},
		"another account's install":   {f.token(t, nil), installB, http.StatusForbidden, "installation_not_bound"},
		"unknown user, known install": {f.token(t, map[string]any{"sub": "user_three"}), installA, http.StatusForbidden, "installation_not_bound"},
	}
	for name, c := range cases {
		t.Run("start "+name, func(t *testing.T) {
			expectError(t, f.start(t, c.token, c.installationID), c.status, c.code)
		})
		t.Run("verify "+name, func(t *testing.T) {
			expectError(t, f.verify(t, c.token, c.installationID, "01ARZ3NDEKTSV4RRFFQ69G5FAV", "123456"), c.status, c.code)
		})
	}
	if f.delivery.count() != 0 || f.count(t, "SELECT COUNT(*) FROM recovery_challenges") != 0 {
		t.Fatal("a rejected request created or delivered a challenge")
	}
}

func TestRecoveryChallengeBelongsToItsAccountAndInstallation(t *testing.T) {
	f := newRecoveryApp(t)
	tokenTwo := f.token(t, map[string]any{"sub": "user_two"})
	f.bootstrap(t, tokenTwo, installA)
	f.bootstrap(t, f.token(t, nil), installB)
	challengeID, code := f.startOK(t, f.token(t, nil), installA)
	expectError(t, f.verify(t, tokenTwo, installA, challengeID, code), http.StatusNotFound, "recovery_no_challenge")
	expectError(t, f.verify(t, f.token(t, nil), installB, challengeID, code), http.StatusNotFound, "recovery_no_challenge")
	if rec := f.verify(t, f.token(t, nil), installA, challengeID, code); rec.Code != http.StatusOK {
		t.Fatalf("owner verify: %d %s", rec.Code, rec.Body.String())
	}
}

// A failed delivery voids the challenge, so the operator cannot issue a code for it, but it still counts toward
// the limits. Manual delivery never fails; this guards the port for a future provider.
func TestRecoveryStartDeliveryFailureVoidsTheChallengeAndCountsIt(t *testing.T) {
	f := newRecoveryApp(t)
	f.delivery.err = errors.New("provider down")
	expectError(t, f.start(t, f.token(t, nil), installA), http.StatusInternalServerError, "internal_error")
	if f.count(t, "SELECT COUNT(*) FROM recovery_challenges WHERE voided_at_ms IS NOT NULL") != 1 {
		t.Fatal("undelivered challenge not voided")
	}
	if _, err := f.operator.Issue(context.Background(), "user_one", ""); !errors.Is(err, recovery.ErrNoPendingChallenge) {
		t.Fatalf("issued a code for an undelivered challenge: %v", err)
	}
	if strings.Contains(f.logs.String(), "provider down") {
		t.Fatal("the delivery error message leaked into logs")
	}
	f.delivery.err = nil
	f.startOK(t, f.token(t, nil), installA)
	f.startOK(t, f.token(t, nil), installA)
	expectError(t, f.start(t, f.token(t, nil), installA), http.StatusTooManyRequests, "recovery_rate_limited")
}

func TestRecoveryStartIsLimitedToThreePerHourPerAccount(t *testing.T) {
	f := newRecoveryApp(t)
	token := f.token(t, nil)
	f.bootstrap(t, token, installB)
	f.startOK(t, token, installA)
	f.clock.advance(10 * time.Minute)
	f.startOK(t, token, installA)
	f.startOK(t, token, installB)
	f.clock.advance(5 * time.Minute)
	limited := f.start(t, token, installB)
	expectError(t, limited, http.StatusTooManyRequests, "recovery_rate_limited")
	if limited.Header().Get("Retry-After") != "2700" {
		t.Fatalf("Retry-After = %q", limited.Header().Get("Retry-After"))
	}
	if f.delivery.count() != 3 || f.count(t, "SELECT COUNT(*) FROM recovery_challenges") != 3 {
		t.Fatal("rate-limited start created or delivered a challenge")
	}
	// Another account has its own budget.
	tokenTwo := f.token(t, map[string]any{"sub": "user_two"})
	f.bootstrap(t, tokenTwo, installA)
	f.startOK(t, tokenTwo, installA)
	// The first start leaves the window exactly one hour after it was made.
	f.clock.advance(45*time.Minute - time.Second)
	expectError(t, f.start(t, token, installA), http.StatusTooManyRequests, "recovery_rate_limited")
	f.clock.advance(time.Second)
	f.startOK(t, token, installA)
}

func TestRecoveryStartIsLimitedToSixPerDayPerAccount(t *testing.T) {
	f := newRecoveryApp(t)
	token := f.token(t, nil)
	// One start an hour never reaches the hourly limit, so only the daily cap applies.
	for i := range 6 {
		if i > 0 {
			f.clock.advance(time.Hour)
		}
		f.startOK(t, token, installA)
	}
	f.clock.advance(time.Hour)
	limited := f.start(t, token, installA)
	expectError(t, limited, http.StatusTooManyRequests, "recovery_rate_limited")
	if got := limited.Header().Get("Retry-After"); got != "64800" {
		t.Fatalf("Retry-After = %q, want 18h", got)
	}
	// The first start leaves the 24-hour window exactly one day after it was made.
	f.clock.advance(18*time.Hour - time.Second)
	limited = f.start(t, token, installA)
	expectError(t, limited, http.StatusTooManyRequests, "recovery_rate_limited")
	if got := limited.Header().Get("Retry-After"); got != "1" {
		t.Fatalf("Retry-After = %q, want 1", got)
	}
	f.clock.advance(time.Second)
	f.startOK(t, token, installA)
	if f.delivery.count() != 7 {
		t.Fatalf("delivered %d challenges", f.delivery.count())
	}
}

// When both limits are reached, Retry-After waits for the later one.
func TestRecoveryRetryAfterWaitsForTheLaterOfBothLimits(t *testing.T) {
	f := newRecoveryApp(t)
	token := f.token(t, nil)
	for _, gap := range []time.Duration{0, time.Hour, time.Hour, 17 * time.Hour, 10 * time.Minute, 10 * time.Minute} {
		f.clock.advance(gap)
		f.startOK(t, token, installA)
	}
	// Starts at t0, 1h, 2h, 19h, 19h10m, 19h20m. At 19h30m the hourly limit clears at 20h and the daily one at 24h.
	f.clock.advance(10 * time.Minute)
	limited := f.start(t, token, installA)
	expectError(t, limited, http.StatusTooManyRequests, "recovery_rate_limited")
	if got := limited.Header().Get("Retry-After"); got != "16200" {
		t.Fatalf("Retry-After = %q, want 4h30m", got)
	}
}

func TestRecoveryStartDeletesChallengesOlderThanSevenDays(t *testing.T) {
	f := newRecoveryApp(t)
	token := f.token(t, nil)
	oldest, _ := f.startOK(t, token, installA)
	f.clock.advance(7 * 24 * time.Hour)
	kept, _ := f.startOK(t, token, installA)
	if f.count(t, "SELECT COUNT(*) FROM recovery_challenges WHERE challenge_id = ?", oldest) != 1 {
		t.Fatal("a challenge exactly seven days old was deleted")
	}
	f.clock.advance(time.Second)
	f.startOK(t, token, installA)
	if f.count(t, "SELECT COUNT(*) FROM recovery_challenges WHERE challenge_id = ?", oldest) != 0 {
		t.Fatal("a challenge older than seven days survived a start")
	}
	if f.count(t, "SELECT COUNT(*) FROM recovery_challenges WHERE challenge_id = ?", kept) != 1 {
		t.Fatal("a recent challenge was deleted")
	}
}

// An unexpected failure logs only the error's class, never its message, the code, or token.
func TestRecoveryInternalErrorLogsOnlyTheErrorClass(t *testing.T) {
	f := newRecoveryApp(t)
	token := f.token(t, nil)
	if err := f.db.Close(); err != nil {
		t.Fatal(err)
	}
	for _, rec := range []*httptest.ResponseRecorder{f.start(t, token, installA), f.verify(t, token, installA, installA, "123456")} {
		expectError(t, rec, http.StatusInternalServerError, "internal_error")
	}
	logs := f.logs.String()
	if strings.Count(logs, `"outcome":"internal_error","error_class":"`) != 2 {
		t.Fatalf("error class not logged: %s", logs)
	}
	for _, secret := range []string{"database is closed", token, "123456"} {
		if strings.Contains(logs, secret) {
			t.Fatalf("%q leaked into logs", secret)
		}
	}
}

func TestRecoveryNewChallengeVoidsTheOlderOneForTheSameInstallation(t *testing.T) {
	f := newRecoveryApp(t)
	token := f.token(t, nil)
	f.bootstrap(t, token, installB)
	firstID, firstCode := f.startOK(t, token, installA)
	otherID, otherCode := f.startOK(t, token, installB)
	secondID, secondCode := f.startOK(t, token, installA)
	expectError(t, f.verify(t, token, installA, firstID, firstCode), http.StatusNotFound, "recovery_no_challenge")
	if rec := f.verify(t, token, installA, secondID, secondCode); rec.Code != http.StatusOK {
		t.Fatalf("newest challenge: %d %s", rec.Code, rec.Body.String())
	}
	if rec := f.verify(t, token, installB, otherID, otherCode); rec.Code != http.StatusOK {
		t.Fatalf("other installation's challenge: %d %s", rec.Code, rec.Body.String())
	}
}

func TestRecoveryCodeExpiresAfterTenMinutes(t *testing.T) {
	for name, c := range map[string]struct {
		after  time.Duration
		status int
		code   string
	}{
		"just before expiry": {10*time.Minute - time.Millisecond, http.StatusOK, ""},
		"at expiry":          {10 * time.Minute, http.StatusGone, "recovery_expired"},
		"long after":         {2 * time.Hour, http.StatusGone, "recovery_expired"},
	} {
		t.Run(name, func(t *testing.T) {
			f := newRecoveryApp(t)
			token := f.token(t, nil)
			challengeID, code := f.startOK(t, token, installA)
			f.clock.advance(c.after)
			rec := f.verify(t, token, installA, challengeID, code)
			if c.status == http.StatusOK {
				if rec.Code != http.StatusOK {
					t.Fatalf("%d %s", rec.Code, rec.Body.String())
				}
				return
			}
			expectError(t, rec, c.status, c.code)
			if f.count(t, "SELECT attempts FROM recovery_challenges") != 0 {
				t.Fatal("expired challenge counted an attempt")
			}
		})
	}
}

func TestRecoveryAllowsFiveAttempts(t *testing.T) {
	t.Run("fifth wrong code exhausts the challenge", func(t *testing.T) {
		f := newRecoveryApp(t)
		token := f.token(t, nil)
		challengeID, code := f.startOK(t, token, installA)
		for range 4 {
			expectError(t, f.verify(t, token, installA, challengeID, wrongCode(code)), http.StatusUnprocessableEntity, "recovery_invalid_code")
		}
		expectError(t, f.verify(t, token, installA, challengeID, wrongCode(code)), http.StatusGone, "recovery_attempts_exhausted")
		expectError(t, f.verify(t, token, installA, challengeID, code), http.StatusGone, "recovery_attempts_exhausted")
		if f.count(t, "SELECT attempts FROM recovery_challenges") != 5 {
			t.Fatal("attempts not capped at five")
		}
	})
	t.Run("right code on the fifth attempt", func(t *testing.T) {
		f := newRecoveryApp(t)
		token := f.token(t, nil)
		challengeID, code := f.startOK(t, token, installA)
		for range 4 {
			expectError(t, f.verify(t, token, installA, challengeID, wrongCode(code)), http.StatusUnprocessableEntity, "recovery_invalid_code")
		}
		if rec := f.verify(t, token, installA, challengeID, code); rec.Code != http.StatusOK {
			t.Fatalf("%d %s", rec.Code, rec.Body.String())
		}
	})
}

// Concurrent guesses must not get more than five tries between them.
func TestRecoveryConcurrentWrongCodesGetFiveAttemptsInTotal(t *testing.T) {
	f := newRecoveryApp(t)
	token := f.token(t, nil)
	challengeID, code := f.startOK(t, token, installA)
	codes := concurrently(t, 20, func() *httptest.ResponseRecorder {
		return f.verify(t, token, installA, challengeID, wrongCode(code))
	})
	if codes["recovery_invalid_code"] != 4 || codes["recovery_attempts_exhausted"] != 16 {
		t.Fatalf("outcomes: %v", codes)
	}
	if f.count(t, "SELECT attempts FROM recovery_challenges") != 5 {
		t.Fatal("attempts exceeded five")
	}
}

func TestRecoveryConcurrentRightCodesSucceedOnce(t *testing.T) {
	f := newRecoveryApp(t)
	token := f.token(t, nil)
	challengeID, code := f.startOK(t, token, installA)
	codes := concurrently(t, 5, func() *httptest.ResponseRecorder {
		return f.verify(t, token, installA, challengeID, code)
	})
	if codes["ok"] != 1 || codes["recovery_no_challenge"] != 4 {
		t.Fatalf("outcomes: %v", codes)
	}
}

func concurrently(t *testing.T, n int, call func() *httptest.ResponseRecorder) map[string]int {
	t.Helper()
	results := make(chan *httptest.ResponseRecorder, n)
	var ready, wg sync.WaitGroup
	ready.Add(1)
	for range n {
		wg.Go(func() {
			ready.Wait()
			results <- call()
		})
	}
	ready.Done()
	wg.Wait()
	close(results)
	codes := map[string]int{}
	for rec := range results {
		if rec.Code == http.StatusOK {
			codes["ok"]++
			continue
		}
		codes[errorCode(t, rec)]++
	}
	return codes
}

func TestRecoveryRejectsMalformedRequestsWithoutSpendingAnAttempt(t *testing.T) {
	f := newRecoveryApp(t)
	token := f.token(t, nil)
	challengeID, _ := f.startOK(t, token, installA)
	verifyBody := func(installationID, id, code string) string {
		return `{"installation_id":"` + installationID + `","challenge_id":"` + id + `","code":"` + code + `"}`
	}
	cases := map[string]struct{ path, body string }{
		"start malformed JSON":    {"/v1/pin-recovery/start", `{"installation_id":`},
		"start bad installation":  {"/v1/pin-recovery/start", `{"installation_id":"123"}`},
		"start unknown field":     {"/v1/pin-recovery/start", `{"installation_id":"` + installA + `","email":"attacker@example.com"}`},
		"start trailing value":    {"/v1/pin-recovery/start", `{"installation_id":"` + installA + `"} {}`},
		"verify five digits":      {"/v1/pin-recovery/verify", verifyBody(installA, challengeID, "12345")},
		"verify seven digits":     {"/v1/pin-recovery/verify", verifyBody(installA, challengeID, "1234567")},
		"verify letters":          {"/v1/pin-recovery/verify", verifyBody(installA, challengeID, "12a456")},
		"verify unicode digits":   {"/v1/pin-recovery/verify", verifyBody(installA, challengeID, "١٢٣٤٥٦")},
		"verify bad challenge id": {"/v1/pin-recovery/verify", verifyBody(installA, "nope", "123456")},
		"verify missing code":     {"/v1/pin-recovery/verify", `{"installation_id":"` + installA + `","challenge_id":"` + challengeID + `"}`},
	}
	for name, c := range cases {
		t.Run(name, func(t *testing.T) {
			expectError(t, f.post(t, c.path, token, c.body), http.StatusBadRequest, "invalid_request")
		})
	}
	if f.count(t, "SELECT attempts FROM recovery_challenges") != 0 || f.count(t, "SELECT COUNT(*) FROM recovery_challenges") != 1 {
		t.Fatal("malformed request spent an attempt or created a challenge")
	}
	for _, path := range []string{"/v1/pin-recovery/start", "/v1/pin-recovery/verify"} {
		req := httptest.NewRequest(http.MethodGet, path, nil)
		rec := httptest.NewRecorder()
		f.handler.ServeHTTP(rec, req)
		expectError(t, rec, http.StatusMethodNotAllowed, "method_not_allowed")
		req = httptest.NewRequest(http.MethodPost, path, strings.NewReader(`{}`))
		req.Header.Set("Authorization", "Bearer "+token)
		req.Header.Set("Content-Type", "text/plain")
		rec = httptest.NewRecorder()
		f.handler.ServeHTTP(rec, req)
		expectError(t, rec, http.StatusUnsupportedMediaType, "unsupported_media_type")
	}
	expectError(t, f.post(t, "/v1/pin-recovery/start", token, `{"installation_id":"`+installA+`"}`+strings.Repeat(" ", 9*1024)), http.StatusRequestEntityTooLarge, "payload_too_large")
}

func TestRecoveryNeverLogsOrStoresTheCodeOrKey(t *testing.T) {
	f := newRecoveryApp(t)
	token := f.token(t, nil)
	challengeID, code := f.startOK(t, token, installA)
	f.verify(t, token, installA, challengeID, wrongCode(code))
	f.verify(t, token, installA, challengeID, code)
	var verifier []byte
	if err := f.db.SQL().QueryRow("SELECT code_verifier FROM recovery_challenges").Scan(&verifier); err != nil {
		t.Fatal(err)
	}
	if len(verifier) != 32 || bytes.Contains(verifier, []byte(code)) {
		t.Fatalf("stored verifier is not a MAC: %x", verifier)
	}
	logs := f.logs.String()
	for name, secret := range map[string]string{
		"code":           code,
		"key (base64)":   base64.StdEncoding.EncodeToString(f.key),
		"key (raw)":      string(f.key),
		"verifier (hex)": hex.EncodeToString(verifier),
		"verifier (b64)": base64.StdEncoding.EncodeToString(verifier),
		"bearer token":   token,
	} {
		if strings.Contains(logs, secret) {
			t.Fatalf("%s leaked into logs", name)
		}
	}
	if !strings.Contains(logs, `"outcome":"verified"`) {
		t.Fatalf("recovery outcome not logged: %s", logs)
	}
}

func TestRecoveryRoutesReportUnavailableWhenNotConfigured(t *testing.T) {
	app := newTestApp(t)
	for _, path := range []string{"/v1/pin-recovery/start", "/v1/pin-recovery/verify"} {
		req := httptest.NewRequest(http.MethodPost, path, strings.NewReader(`{}`))
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Authorization", "Bearer "+app.token(t, nil))
		rec := httptest.NewRecorder()
		app.handler.ServeHTTP(rec, req)
		expectError(t, rec, http.StatusServiceUnavailable, "recovery_unavailable")
	}
}
