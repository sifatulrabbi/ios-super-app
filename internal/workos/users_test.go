package workos

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
)

func TestUserEmailsReadsTheVerifiedUsersEmailWithTheServerKey(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet || r.URL.Path != "/user_management/users/user_one" {
			t.Errorf("unexpected request: %s %s", r.Method, r.URL.Path)
		}
		if r.Header.Get("Authorization") != "Bearer secret_test" {
			t.Errorf("missing server API key")
		}
		_, _ = w.Write([]byte(`{"object":"user","id":"user_one","email":"one@example.com","email_verified":true}`))
	}))
	defer upstream.Close()
	users, err := NewUserEmails("secret_test")
	if err != nil {
		t.Fatal(err)
	}
	users.baseURL = upstream.URL
	email, err := users.Email(context.Background(), "user_one")
	if err != nil || email != "one@example.com" {
		t.Fatalf("unexpected result: %q %v", email, err)
	}
}

// Recovery sends a code to the email, so it needs WorkOS to vouch for it; the bootstrap display label does not.
func TestVerifiedUserEmailsRequiresEmailVerified(t *testing.T) {
	for name, c := range map[string]struct {
		body            string
		displayAccepted bool
		recoveryOK      bool
	}{
		"verified":      {`{"id":"user_one","email":"one@example.com","email_verified":true}`, true, true},
		"unverified":    {`{"id":"user_one","email":"one@example.com","email_verified":false}`, true, false},
		"flag missing":  {`{"id":"user_one","email":"one@example.com"}`, true, false},
		"flag not bool": {`{"id":"user_one","email":"one@example.com","email_verified":"true"}`, true, false},
		"verified, bad": {`{"id":"user_one","email":"no-at-sign","email_verified":true}`, false, false},
	} {
		t.Run(name, func(t *testing.T) {
			upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				_, _ = w.Write([]byte(c.body))
			}))
			defer upstream.Close()
			users, _ := NewUserEmails("secret_test")
			users.baseURL = upstream.URL
			display, displayErr := users.Email(context.Background(), "user_one")
			if (displayErr == nil) != c.displayAccepted {
				t.Fatalf("display lookup: %q %v", display, displayErr)
			}
			email, err := (VerifiedUserEmails{Users: users}).Email(context.Background(), "user_one")
			if c.recoveryOK != (err == nil) || (err == nil && email != "one@example.com") || (err != nil && email != "") {
				t.Fatalf("verified lookup: %q %v", email, err)
			}
		})
	}
}

func TestUserEmailsRejectsAMismatchedOrMalformedUpstreamAnswer(t *testing.T) {
	for name, body := range map[string]string{
		"other user":    `{"id":"user_two","email":"two@example.com"}`,
		"missing email": `{"id":"user_one"}`,
		"not an email":  `{"id":"user_one","email":"no-at-sign"}`,
		"whitespace":    `{"id":"user_one","email":"one @example.com"}`,
		"not json":      `<html>`,
	} {
		t.Run(name, func(t *testing.T) {
			upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				_, _ = w.Write([]byte(body))
			}))
			defer upstream.Close()
			users, _ := NewUserEmails("secret_test")
			users.baseURL = upstream.URL
			if email, err := users.Email(context.Background(), "user_one"); err == nil || email != "" {
				t.Fatalf("accepted %q", email)
			}
		})
	}
}

// The body is read through a 32 KiB limit: a larger answer is cut off and refused, even if it is otherwise valid.
func TestUserEmailsRefusesAnOversizedAnswer(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(`{"id":"user_one","email":"one@example.com","padding":"` + strings.Repeat("x", 40*1024) + `"}`))
	}))
	defer upstream.Close()
	users, _ := NewUserEmails("secret_test")
	users.baseURL = upstream.URL
	if email, err := users.Email(context.Background(), "user_one"); err == nil {
		t.Fatalf("accepted an oversized answer: %q", email)
	}
}

// A redirect is never followed, so the request (and its API key) can't be steered to another host.
func TestUserEmailsDoesNotFollowARedirect(t *testing.T) {
	var otherHit atomic.Bool
	other := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		otherHit.Store(true)
		_, _ = w.Write([]byte(`{"id":"user_one","email":"elsewhere@example.com"}`))
	}))
	defer other.Close()
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, other.URL+r.URL.Path, http.StatusFound)
	}))
	defer upstream.Close()
	users, _ := NewUserEmails("secret_test")
	users.baseURL = upstream.URL
	if email, err := users.Email(context.Background(), "user_one"); err == nil {
		t.Fatalf("followed a redirect: %q", email)
	}
	if otherHit.Load() {
		t.Fatal("the redirect target was contacted")
	}
}

func TestUserEmailsTreatsUpstreamFailureAsUnavailable(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusNotFound)
	}))
	defer upstream.Close()
	users, _ := NewUserEmails("secret_test")
	users.baseURL = upstream.URL
	if _, err := users.Email(context.Background(), "user_one"); err == nil {
		t.Fatal("expected an error for a non-200 answer")
	}
}

func TestUserEmailsRefusesAnUnexpectedUserIDWithoutCallingUpstream(t *testing.T) {
	called := false
	upstream := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { called = true }))
	defer upstream.Close()
	users, _ := NewUserEmails("secret_test")
	users.baseURL = upstream.URL
	for _, id := range []string{"", "org_one", "user_../../x", "user_a/b"} {
		if _, err := users.Email(context.Background(), id); err == nil {
			t.Errorf("accepted user id %q", id)
		}
	}
	if called {
		t.Fatal("upstream called for an invalid user id")
	}
	if _, err := NewUserEmails(""); err == nil {
		t.Fatal("missing API key accepted")
	}
}
