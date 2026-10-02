package workos

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strings"
	"time"
)

var ErrRefreshRejected = errors.New("refresh rejected")
var ErrRefreshUnavailable = errors.New("refresh unavailable")

type Tokens struct {
	AccessToken  string `json:"access_token"`
	RefreshToken string `json:"refresh_token"`
}

// FaultReason says why a WorkOS refusal was treated as a server-side fault rather than an ended session.
type FaultReason string

const (
	// ReasonCredentials: WorkOS refused our client ID or API key (401, 403, or invalid_client).
	ReasonCredentials FaultReason = "credentials"
	// ReasonUnrecognized: WorkOS refused the request with an answer we do not recognize (for example 404, 422, or an unknown 400 code).
	ReasonUnrecognized FaultReason = "unrecognized"
)

// ConfigFault describes one refresh WorkOS refused because of our server, in a form that is safe to log.
type ConfigFault struct {
	Status int
	Code   string
	Reason FaultReason
}

// Message is the operator-facing log message: it blames the credentials only when they are the likely cause.
func (f ConfigFault) Message() string {
	if f.Reason == ReasonCredentials {
		return "WorkOS refused the refresh request because of server configuration; check WORKOS_CLIENT_ID and WORKOS_API_KEY"
	}
	return "WorkOS refused the refresh request with an unrecognized answer; if this code means the session ended, add it to sessionEndedCodes in internal/workos"
}

type Refresher struct {
	// OnConfigError, when set, is called once per refresh that WorkOS refused because of our own request or credentials
	// (for example a 401 invalid_client). The fault carries the HTTP status and a sanitized error code, never tokens or secrets.
	OnConfigError func(ConfigFault)

	client   *http.Client
	url      string
	clientID string
	apiKey   string
}

func NewRefresher(clientID, apiKey string) (*Refresher, error) {
	if clientID == "" || apiKey == "" {
		return nil, errors.New("missing WorkOS refresh configuration")
	}
	return &Refresher{client: &http.Client{Timeout: 10 * time.Second}, url: "https://api.workos.com/user_management/authenticate", clientID: clientID, apiKey: apiKey}, nil
}

func (r *Refresher) Refresh(ctx context.Context, token string) (Tokens, error) {
	if token == "" || len(token) > 4096 || strings.TrimSpace(token) != token {
		return Tokens{}, ErrRefreshRejected
	}
	body, err := json.Marshal(map[string]string{"grant_type": "refresh_token", "client_id": r.clientID, "client_secret": r.apiKey, "refresh_token": token})
	if err != nil {
		return Tokens{}, ErrRefreshUnavailable
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, r.url, bytes.NewReader(body))
	if err != nil {
		return Tokens{}, ErrRefreshUnavailable
	}
	request.Header.Set("Content-Type", "application/json")
	response, err := r.client.Do(request)
	if err != nil {
		return Tokens{}, ErrRefreshUnavailable
	}
	defer response.Body.Close()
	limited := io.LimitReader(response.Body, 32*1024)
	if response.StatusCode != http.StatusOK {
		return Tokens{}, r.classify(response.StatusCode, limited)
	}
	var tokens Tokens
	if err := json.NewDecoder(limited).Decode(&tokens); err != nil || tokens.AccessToken == "" || tokens.RefreshToken == "" {
		return Tokens{}, ErrRefreshUnavailable
	}
	return tokens, nil
}

// sessionEndedCodes are the AuthKit authentication errors: each requires an interactive sign-in step a silent refresh cannot
// complete, so the session cannot refresh any more. They may come as a 400 or a 403. mfa_verification is not on WorkOS's
// authentication-errors page; it comes from the workos-node SDK's AuthenticationException code list and is kept for safety.
// invalid_grant is handled separately because WorkOS documents it as terminal only at 400.
var sessionEndedCodes = map[string]bool{
	"email_verification_required":                  true,
	"mfa_challenge":                                true,
	"mfa_enrollment":                               true,
	"mfa_verification":                             true,
	"organization_selection_required":              true,
	"organization_authentication_methods_required": true,
	"radar_email_challenge":                        true,
	"radar_sms_challenge":                          true,
	"sso_required":                                 true,
}

// classify maps a non-200 WorkOS answer to a refresh error. Only a 400 invalid_grant, or a 400 or 403 carrying an AuthKit
// authentication error, is ErrRefreshRejected, because the app signs the user out on that. A 401 is always our credentials
// (WorkOS: "The API key used was invalid"), and any other 4xx points at our request or configuration, so those are
// ErrRefreshUnavailable and reported through OnConfigError. A 400 whose code cannot be read is also unavailable: WorkOS
// documents only "400 with invalid_grant" as terminal, and a misread must not sign every user out. 408, 429 and 5xx are transient.
func (r *Refresher) classify(status int, body io.Reader) error {
	if status == http.StatusRequestTimeout || status == http.StatusTooManyRequests || status >= 500 || status < 400 {
		return ErrRefreshUnavailable
	}
	var payload struct {
		Error string `json:"error"`
		Code  string `json:"code"`
	}
	code := ""
	if json.NewDecoder(body).Decode(&payload) == nil {
		code = payload.Error
		if code == "" {
			code = payload.Code
		}
	}
	if status == http.StatusBadRequest && code == "invalid_grant" {
		return ErrRefreshRejected
	}
	if (status == http.StatusBadRequest || status == http.StatusForbidden) && sessionEndedCodes[code] {
		return ErrRefreshRejected
	}
	if r.OnConfigError != nil {
		reason := ReasonUnrecognized
		if status == http.StatusUnauthorized || status == http.StatusForbidden || code == "invalid_client" {
			reason = ReasonCredentials
		}
		r.OnConfigError(ConfigFault{Status: status, Code: loggableCode(code), Reason: reason})
	}
	return ErrRefreshUnavailable
}

// loggableCode passes through only short snake_case identifiers so an unexpected body can never put tokens or secrets in a log line.
func loggableCode(code string) string {
	if code == "" || len(code) > 64 {
		return "unknown"
	}
	for _, c := range code {
		if (c < 'a' || c > 'z') && c != '_' {
			return "unknown"
		}
	}
	return code
}
