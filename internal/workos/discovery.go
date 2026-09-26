package workos

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"time"
)

var clientIDPattern = regexp.MustCompile(`^client_[A-Za-z0-9]+$`)
var issuerPathPattern = regexp.MustCompile(`^/user_management/client_[A-Za-z0-9]+$`)

// DiscoverConfig reads the issuer and signing-key URL for the exact WorkOS application.
// An AuthKit session token's issuer is not necessarily the bare WorkOS API origin.
func DiscoverConfig(ctx context.Context, clientID, baseURL string, client *http.Client, allowInsecureLoopbackForTests bool) (Config, error) {
	if !clientIDPattern.MatchString(clientID) || client == nil {
		return Config{}, errors.New("invalid WorkOS discovery configuration")
	}
	base, err := url.Parse(baseURL)
	if err != nil || base.Host == "" || base.User != nil || base.RawQuery != "" || base.Fragment != "" || (base.Path != "" && base.Path != "/") || !secureURL(base, allowInsecureLoopbackForTests) {
		return Config{}, errors.New("invalid WorkOS discovery origin")
	}
	endpoint := strings.TrimRight(base.String(), "/") + "/user_management/" + clientID + "/.well-known/openid-configuration"
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return Config{}, err
	}
	boundedClient := *client
	if boundedClient.Timeout == 0 || boundedClient.Timeout > 8*time.Second {
		boundedClient.Timeout = 8 * time.Second
	}
	boundedClient.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	response, err := boundedClient.Do(request)
	if err != nil {
		return Config{}, fmt.Errorf("WorkOS discovery unavailable: %w", err)
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return Config{}, fmt.Errorf("WorkOS discovery returned HTTP %d", response.StatusCode)
	}
	var document struct {
		Issuer  string `json:"issuer"`
		JWKSURL string `json:"jwks_uri"`
	}
	body, err := io.ReadAll(io.LimitReader(response.Body, 16*1024+1))
	if err != nil || len(body) > 16*1024 {
		return Config{}, errors.New("invalid WorkOS discovery document")
	}
	decoder := json.NewDecoder(bytes.NewReader(body))
	if err := decoder.Decode(&document); err != nil {
		return Config{}, errors.New("invalid WorkOS discovery document")
	}
	if err := decoder.Decode(new(any)); err != io.EOF {
		return Config{}, errors.New("invalid WorkOS discovery document")
	}
	issuerURL, err := url.Parse(document.Issuer)
	if err != nil || issuerURL.Scheme != base.Scheme || issuerURL.Host != base.Host || issuerURL.User != nil || issuerURL.RawQuery != "" || issuerURL.Fragment != "" || !issuerPathPattern.MatchString(issuerURL.Path) {
		return Config{}, errors.New("WorkOS discovery issuer origin or path mismatch")
	}
	expectedJWKS := strings.TrimRight(base.String(), "/") + "/sso/jwks/" + clientID
	if document.JWKSURL != expectedJWKS {
		return Config{}, errors.New("WorkOS discovery application mismatch")
	}
	return Config{ClientID: clientID, Issuer: document.Issuer, JWKSURL: document.JWKSURL, AllowInsecureLoopbackForTests: allowInsecureLoopbackForTests}, nil
}

func secureURL(u *url.URL, allowInsecureLoopbackForTests bool) bool {
	if u == nil || u.Host == "" {
		return false
	}
	if u.Scheme == "https" {
		return true
	}
	return allowInsecureLoopbackForTests && u.Scheme == "http" && (u.Hostname() == "localhost" || u.Hostname() == "127.0.0.1")
}
