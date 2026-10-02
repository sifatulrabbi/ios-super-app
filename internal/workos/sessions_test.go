package workos

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestSessionRevokerPostsTheSessionIDWithTheServerKey(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost || r.URL.Path != "/user_management/sessions/revoke" {
			t.Errorf("unexpected request: %s %s", r.Method, r.URL.Path)
		}
		if r.Header.Get("Authorization") != "Bearer secret_test" || r.Header.Get("Content-Type") != "application/json" {
			t.Errorf("missing server API key or content type")
		}
		var body map[string]any
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil || len(body) != 1 || body["session_id"] != "session_01HQSXZGF8FHF7A9ZZFCW4387R" {
			t.Errorf("unexpected body %v (%v)", body, err)
		}
		w.WriteHeader(http.StatusNoContent)
	}))
	defer upstream.Close()
	revoker, err := NewSessionRevoker("secret_test")
	if err != nil {
		t.Fatal(err)
	}
	revoker.baseURL = upstream.URL

	if err := revoker.RevokeSession(context.Background(), "session_01HQSXZGF8FHF7A9ZZFCW4387R"); err != nil {
		t.Fatal(err)
	}
}

func TestSessionRevokerTreatsAnyNon2xxAsUnrevoked(t *testing.T) {
	for _, status := range []int{http.StatusBadRequest, http.StatusUnauthorized, http.StatusNotFound, http.StatusTooManyRequests, http.StatusInternalServerError, http.StatusFound} {
		upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			w.Header().Set("Location", "https://example.com/elsewhere")
			w.WriteHeader(status)
			_, _ = w.Write([]byte(`{"code":"invalid_request","message":"echo session_x"}`))
		}))
		revoker, _ := NewSessionRevoker("secret_test")
		revoker.baseURL = upstream.URL

		err := revoker.RevokeSession(context.Background(), "session_x")

		var revokeErr *RevokeError
		if !errors.Is(err, ErrRevokeFailed) || !errors.As(err, &revokeErr) || revokeErr.Status != status || revokeErr.Reason != RevokeReasonStatus {
			t.Fatalf("%d: err = %v", status, err)
		}
		if strings.Contains(err.Error(), "session_x") || strings.Contains(err.Error(), "secret_test") {
			t.Fatalf("%d: error text carries a secret: %v", status, err)
		}
		upstream.Close()
	}
}

func TestSessionRevokerRejectsAMalformedSessionIDWithoutCallingWorkOS(t *testing.T) {
	calls := &atomic.Int64{}
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { calls.Add(1) }))
	defer upstream.Close()
	revoker, _ := NewSessionRevoker("secret_test")
	revoker.baseURL = upstream.URL

	for _, id := range []string{"", "user_one", "session_", "session_a/../b", "session_" + strings.Repeat("a", 200)} {
		err := revoker.RevokeSession(context.Background(), id)
		var revokeErr *RevokeError
		if !errors.Is(err, ErrRevokeFailed) || !errors.As(err, &revokeErr) || revokeErr.Reason != RevokeReasonInvalidSessionID {
			t.Fatalf("%q: err = %v", id, err)
		}
	}
	if calls.Load() != 0 {
		t.Fatal("WorkOS called with a malformed session ID")
	}
}

func TestSessionRevokerReportsATransportFailure(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {}))
	upstream.Close()
	revoker, _ := NewSessionRevoker("secret_test")
	revoker.baseURL = upstream.URL

	err := revoker.RevokeSession(context.Background(), "session_x")

	var revokeErr *RevokeError
	if !errors.Is(err, ErrRevokeFailed) || !errors.As(err, &revokeErr) || revokeErr.Status != 0 || revokeErr.Reason != RevokeReasonTransport {
		t.Fatalf("err = %v", err)
	}
}

func TestSessionRevokerReportsATimeout(t *testing.T) {
	release := make(chan struct{})
	upstream := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { <-release }))
	defer upstream.Close()
	defer close(release)
	revoker, _ := NewSessionRevoker("secret_test")
	revoker.baseURL = upstream.URL
	ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer cancel()

	err := revoker.RevokeSession(ctx, "session_x")

	var revokeErr *RevokeError
	if !errors.Is(err, ErrRevokeFailed) || !errors.As(err, &revokeErr) || revokeErr.Reason != RevokeReasonTimeout {
		t.Fatalf("err = %v", err)
	}
}

func TestRevokeErrorTextNamesOnlyTheReasonAndStatus(t *testing.T) {
	if got := (&RevokeError{Reason: RevokeReasonStatus, Status: 404}).Error(); got != "session revoke failed: status 404" {
		t.Fatalf("got %q", got)
	}
	if got := (&RevokeError{Reason: RevokeReasonTimeout}).Error(); got != "session revoke failed: timeout" {
		t.Fatalf("got %q", got)
	}
}

func TestNewSessionRevokerRequiresAKey(t *testing.T) {
	if _, err := NewSessionRevoker(""); err == nil {
		t.Fatal("empty API key accepted")
	}
}
