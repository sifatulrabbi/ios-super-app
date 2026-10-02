package workos

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"regexp"
	"strings"
	"time"
)

var ErrEmailUnavailable = errors.New("email unavailable")

var userIDPattern = regexp.MustCompile(`^user_[A-Za-z0-9]{1,120}$`)

// UserEmails reads a user's email from the WorkOS User Management API with the
// server-only API key. It is called only with a user ID taken from an access
// token the Verifier accepted, so the email comes from WorkOS, never the client.
type UserEmails struct {
	client  *http.Client
	baseURL string
	apiKey  string
}

func NewUserEmails(apiKey string) (*UserEmails, error) {
	if apiKey == "" {
		return nil, errors.New("missing WorkOS API key")
	}
	// Shorter than the refresher's 10s: the email is optional, so a slow WorkOS must not hold up sign-in. The
	// bootstrap service bounds each lookup tighter still (2s); this is the client's own ceiling.
	return &UserEmails{client: &http.Client{Timeout: 5 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}, baseURL: "https://api.workos.com", apiKey: apiKey}, nil
}

// Email returns the user's email whether or not WorkOS has verified it. Bootstrap uses it only as a
// display label on the user's own device (account picker, Settings), where an unverified address
// grants nothing and hiding it would only make the picker less clear. Anything that sends to the
// address must use VerifiedUserEmails instead.
func (u *UserEmails) Email(ctx context.Context, userID string) (string, error) {
	email, _, err := u.lookup(ctx, userID)
	return email, err
}

// VerifiedUserEmails returns an email only when WorkOS reports email_verified: true. Forgot PIN uses it,
// because a recovery code must go only to an address the account holder has proven they control.
type VerifiedUserEmails struct{ Users *UserEmails }

func (v VerifiedUserEmails) Email(ctx context.Context, userID string) (string, error) {
	email, verified, err := v.Users.lookup(ctx, userID)
	if err != nil || !verified {
		return "", ErrEmailUnavailable
	}
	return email, nil
}

func (u *UserEmails) lookup(ctx context.Context, userID string) (string, bool, error) {
	if !userIDPattern.MatchString(userID) {
		return "", false, ErrEmailUnavailable
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, strings.TrimRight(u.baseURL, "/")+"/user_management/users/"+userID, nil)
	if err != nil {
		return "", false, ErrEmailUnavailable
	}
	request.Header.Set("Authorization", "Bearer "+u.apiKey)
	response, err := u.client.Do(request)
	if err != nil {
		return "", false, ErrEmailUnavailable
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return "", false, ErrEmailUnavailable
	}
	var user struct {
		ID    string `json:"id"`
		Email string `json:"email"`
		// Raw, so a malformed flag counts as unverified without failing the display lookup.
		EmailVerified json.RawMessage `json:"email_verified"`
	}
	if err := json.NewDecoder(io.LimitReader(response.Body, 32*1024)).Decode(&user); err != nil {
		return "", false, ErrEmailUnavailable
	}
	if user.ID != userID || !plausibleEmail(user.Email) {
		return "", false, ErrEmailUnavailable
	}
	return user.Email, string(user.EmailVerified) == "true", nil
}

func plausibleEmail(value string) bool {
	if len(value) < 3 || len(value) > 320 || strings.Count(value, "@") != 1 {
		return false
	}
	for _, r := range value {
		if r <= ' ' || r == 0x7f {
			return false
		}
	}
	at := strings.IndexByte(value, '@')
	return at > 0 && at < len(value)-1
}
