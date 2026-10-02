package workos

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestRefreshSendsSecretOnlyToWorkOSAndReturnsRotatedTokens(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost || r.URL.Path != "/user_management/authenticate" {
			t.Errorf("unexpected request: %s %s", r.Method, r.URL.Path)
		}
		var body map[string]string
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			t.Fatal(err)
		}
		if body["client_id"] != "client_test" || body["client_secret"] != "secret_test" || body["grant_type"] != "refresh_token" || body["refresh_token"] != "old-refresh" {
			t.Errorf("unexpected refresh body")
		}
		_, _ = w.Write([]byte(`{"access_token":"new-access","refresh_token":"new-refresh"}`))
	}))
	defer upstream.Close()
	refresher, err := NewRefresher("client_test", "secret_test")
	if err != nil {
		t.Fatal(err)
	}
	refresher.url = upstream.URL + "/user_management/authenticate"
	tokens, err := refresher.Refresh(context.Background(), "old-refresh")
	if err != nil || tokens.AccessToken != "new-access" || tokens.RefreshToken != "new-refresh" {
		t.Fatalf("unexpected result: %#v %v", tokens, err)
	}
}

func TestRefreshClassifiesWorkOSErrors(t *testing.T) {
	credentials := func(status int, code string) *ConfigFault {
		return &ConfigFault{Status: status, Code: code, Reason: ReasonCredentials}
	}
	unrecognized := func(status int, code string) *ConfigFault {
		return &ConfigFault{Status: status, Code: code, Reason: ReasonUnrecognized}
	}
	tests := []struct {
		name      string
		status    int
		body      string
		want      error
		wantFault *ConfigFault
	}{
		// WorkOS documents 400 invalid_grant as the one terminal refresh failure: revoked, expired, or reused past the grace period.
		{name: "invalid grant ends the session", status: 400, body: `{"error":"invalid_grant","error_description":"Session has already ended."}`, want: ErrRefreshRejected},
		// invalid_grant is documented only at 400; on a 403 it is not a known session end, so the session is kept and the operator is told.
		{name: "403 invalid grant keeps the session", status: 403, body: `{"error":"invalid_grant"}`, want: ErrRefreshUnavailable, wantFault: credentials(403, "invalid_grant")},
		// AuthKit authentication errors mean the user must sign in interactively again, so a silent refresh can never succeed.
		// WorkOS documents sso_required and organization_authentication_methods_required under "error"; others use "code".
		{name: "sso required ends the session", status: 403, body: `{"error":"sso_required","error_description":"User must authenticate using one of the matching connections."}`, want: ErrRefreshRejected},
		{name: "organization methods required ends the session", status: 400, body: `{"error":"organization_authentication_methods_required","error_description":"User must authenticate using one of the methods allowed by the organization."}`, want: ErrRefreshRejected},
		{name: "mfa enrollment ends the session", status: 400, body: `{"code":"mfa_enrollment","message":"The user must enroll in MFA."}`, want: ErrRefreshRejected},
		{name: "organization selection ends the session", status: 403, body: `{"code":"organization_selection_required","message":"The user must choose an organization."}`, want: ErrRefreshRejected},
		// 401 means WorkOS refused our credentials; signing the user out would punish them for a server fault.
		{name: "bad client secret is our fault", status: 401, body: `{"error":"invalid_client","error_description":"Invalid client secret."}`, want: ErrRefreshUnavailable, wantFault: credentials(401, "invalid_client")},
		{name: "401 is our fault even with a grant code", status: 401, body: `{"error":"invalid_grant"}`, want: ErrRefreshUnavailable, wantFault: credentials(401, "invalid_grant")},
		{name: "401 without a body is our fault", status: 401, body: ``, want: ErrRefreshUnavailable, wantFault: credentials(401, "unknown")},
		{name: "403 without a session code is our fault", status: 403, body: `{"message":"Forbidden"}`, want: ErrRefreshUnavailable, wantFault: credentials(403, "unknown")},
		// WorkOS's OAuth endpoints also answer invalid_client with a 400, so the code decides, not the status.
		{name: "400 invalid client is our fault", status: 400, body: `{"error":"invalid_client","error_description":"Invalid client_id."}`, want: ErrRefreshUnavailable, wantFault: credentials(400, "invalid_client")},
		// Other refusals are not obviously credentials: the log says the answer was unrecognized instead of blaming the env vars.
		{name: "400 invalid request is unrecognized", status: 400, body: `{"error":"invalid_request"}`, want: ErrRefreshUnavailable, wantFault: unrecognized(400, "invalid_request")},
		{name: "404 is unrecognized", status: 404, body: `{"message":"Not Found"}`, want: ErrRefreshUnavailable, wantFault: unrecognized(404, "unknown")},
		{name: "422 is unrecognized", status: 422, body: `{"code":"invalid_request_parameters"}`, want: ErrRefreshUnavailable, wantFault: unrecognized(422, "invalid_request_parameters")},
		// Only invalid_grant at 400 is documented as terminal, so a 400 whose code we cannot read keeps the session and alerts the operator.
		{name: "400 with unparseable body keeps the session", status: 400, body: `<html>Bad Request</html>`, want: ErrRefreshUnavailable, wantFault: unrecognized(400, "unknown")},
		{name: "400 with empty body keeps the session", status: 400, body: ``, want: ErrRefreshUnavailable, wantFault: unrecognized(400, "unknown")},
		// A code that is not a plain identifier is not echoed into logs.
		{name: "odd code is not logged verbatim", status: 400, body: `{"error":"secret_test old-refresh"}`, want: ErrRefreshUnavailable, wantFault: unrecognized(400, "unknown")},
		// Transient failures keep the session and are not configuration errors.
		{name: "rate limit is transient", status: 429, body: `{"message":"Too many requests"}`, want: ErrRefreshUnavailable},
		{name: "timeout is transient", status: 408, body: ``, want: ErrRefreshUnavailable},
		{name: "server error is transient", status: 500, body: `{"error":"invalid_grant"}`, want: ErrRefreshUnavailable},
		{name: "bad gateway is transient", status: 502, body: ``, want: ErrRefreshUnavailable},
		{name: "success without tokens is unavailable", status: 200, body: `{"access_token":""}`, want: ErrRefreshUnavailable},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				w.WriteHeader(test.status)
				_, _ = w.Write([]byte(test.body))
			}))
			defer upstream.Close()
			refresher, err := NewRefresher("client_test", "secret_test")
			if err != nil {
				t.Fatal(err)
			}
			refresher.url = upstream.URL
			var faults []ConfigFault
			refresher.OnConfigError = func(fault ConfigFault) { faults = append(faults, fault) }
			_, err = refresher.Refresh(context.Background(), "old-refresh")
			if err != test.want {
				t.Fatalf("got %v, want %v", err, test.want)
			}
			if test.wantFault == nil {
				if len(faults) != 0 {
					t.Fatalf("unexpected configuration error report: %#v", faults)
				}
				return
			}
			if len(faults) != 1 || faults[0] != *test.wantFault {
				t.Fatalf("got configuration error reports %#v, want exactly %#v", faults, *test.wantFault)
			}
		})
	}
}

func TestConfigFaultMessageNamesCredentialsOnlyWhenTheyAreTheCause(t *testing.T) {
	credentials := ConfigFault{Status: 401, Code: "invalid_client", Reason: ReasonCredentials}.Message()
	if !strings.Contains(credentials, "WORKOS_CLIENT_ID") || !strings.Contains(credentials, "WORKOS_API_KEY") {
		t.Fatalf("credentials message should name the env vars: %q", credentials)
	}
	unrecognized := ConfigFault{Status: 422, Code: "invalid_request_parameters", Reason: ReasonUnrecognized}.Message()
	if strings.Contains(unrecognized, "WORKOS_") || !strings.Contains(unrecognized, "unrecognized") || !strings.Contains(unrecognized, "sessionEndedCodes") {
		t.Fatalf("unrecognized message should not blame credentials and should point at sessionEndedCodes: %q", unrecognized)
	}
}

func TestRefreshReadsErrorBodyWithinSizeLimit(t *testing.T) {
	// The error code sits past the 32 KiB read limit, so it must not be seen; the 400 falls back to unavailable.
	padding := strings.Repeat(" ", 33*1024)
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusBadRequest)
		_, _ = w.Write([]byte(`{` + padding + `"error":"invalid_grant"}`))
	}))
	defer upstream.Close()
	refresher, err := NewRefresher("client_test", "secret_test")
	if err != nil {
		t.Fatal(err)
	}
	refresher.url = upstream.URL
	if _, err := refresher.Refresh(context.Background(), "old-refresh"); err != ErrRefreshUnavailable {
		t.Fatalf("got %v, want unavailable", err)
	}
}

func TestRefreshWithoutConfigErrorHookStillClassifies(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusUnauthorized)
		_, _ = w.Write([]byte(`{"error":"invalid_client"}`))
	}))
	defer upstream.Close()
	refresher, err := NewRefresher("client_test", "secret_test")
	if err != nil {
		t.Fatal(err)
	}
	refresher.url = upstream.URL
	if _, err := refresher.Refresh(context.Background(), "old-refresh"); err != ErrRefreshUnavailable {
		t.Fatalf("got %v, want unavailable", err)
	}
}

func TestRefreshRejectsInvalidTokenWithoutCallingUpstream(t *testing.T) {
	refresher, err := NewRefresher("client_test", "secret_test")
	if err != nil {
		t.Fatal(err)
	}
	for _, token := range []string{"", " bad ", strings.Repeat("x", 4097)} {
		if _, err := refresher.Refresh(context.Background(), token); err != ErrRefreshRejected {
			t.Errorf("token should be rejected")
		}
	}
}
