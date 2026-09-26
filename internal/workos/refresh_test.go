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
