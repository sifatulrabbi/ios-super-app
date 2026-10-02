package workos

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"regexp"
	"strings"
	"time"
)

// ErrRevokeFailed means WorkOS did not confirm the session revoke. Every RevokeError matches it.
var ErrRevokeFailed = errors.New("session revoke failed")

// RevokeReason says why a revoke failed, as a fixed identifier that is safe to log.
type RevokeReason string

const (
	// RevokeReasonInvalidSessionID: the token's session ID didn't look like one, so WorkOS was never called.
	RevokeReasonInvalidSessionID RevokeReason = "invalid_session_id"
	// RevokeReasonTimeout: no answer before the deadline (the caller's context or the client's own limit).
	RevokeReasonTimeout RevokeReason = "timeout"
	// RevokeReasonTransport: the request couldn't be built or sent, or the connection failed.
	RevokeReasonTransport RevokeReason = "transport"
	// RevokeReasonStatus: WorkOS answered with a non-2xx status, in Status.
	RevokeReasonStatus RevokeReason = "status"
)

// RevokeError carries the reason and the HTTP status WorkOS answered (0 when no answer arrived). It holds nothing
// secret, so it is safe to log; the session ID, the request error's text, and the response body are never part of it.
type RevokeError struct {
	Reason RevokeReason
	Status int
}

func (e *RevokeError) Error() string {
	if e.Reason == RevokeReasonStatus {
		return fmt.Sprintf("session revoke failed: status %d", e.Status)
	}
	return "session revoke failed: " + string(e.Reason)
}

func (e *RevokeError) Is(target error) bool { return target == ErrRevokeFailed }

var sessionIDPattern = regexp.MustCompile(`^session_[A-Za-z0-9]{1,120}$`)

// SessionRevoker ends a WorkOS AuthKit session with the server-only API key:
// POST /user_management/sessions/revoke {"session_id": ...} (https://workos.com/docs/reference/authkit/session/revoke).
// The session ID is the access token's `sid` claim. WorkOS documents no response body and no specific status for a
// session that is already over, so any 2xx is a revoke and anything else is a RevokeError.
type SessionRevoker struct {
	client  *http.Client
	baseURL string
	apiKey  string
}

func NewSessionRevoker(apiKey string) (*SessionRevoker, error) {
	if apiKey == "" {
		return nil, errors.New("missing WorkOS API key")
	}
	// The logout service bounds each revoke more tightly; this is the client's own ceiling. Redirects are never followed,
	// so the API key is never sent anywhere but WorkOS.
	return &SessionRevoker{client: &http.Client{Timeout: 10 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}, baseURL: "https://api.workos.com", apiKey: apiKey}, nil
}

func (s *SessionRevoker) RevokeSession(ctx context.Context, sessionID string) error {
	if !sessionIDPattern.MatchString(sessionID) {
		return &RevokeError{Reason: RevokeReasonInvalidSessionID}
	}
	body, err := json.Marshal(map[string]string{"session_id": sessionID})
	if err != nil {
		return &RevokeError{Reason: RevokeReasonTransport}
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, strings.TrimRight(s.baseURL, "/")+"/user_management/sessions/revoke", bytes.NewReader(body))
	if err != nil {
		return &RevokeError{Reason: RevokeReasonTransport}
	}
	request.Header.Set("Authorization", "Bearer "+s.apiKey)
	request.Header.Set("Content-Type", "application/json")
	response, err := s.client.Do(request)
	if err != nil {
		return &RevokeError{Reason: transportReason(err)}
	}
	defer response.Body.Close()
	// Drained so the connection can be reused; never read into a log or error.
	_, _ = io.Copy(io.Discard, io.LimitReader(response.Body, 32*1024))
	if response.StatusCode < 200 || response.StatusCode > 299 {
		return &RevokeError{Reason: RevokeReasonStatus, Status: response.StatusCode}
	}
	return nil
}

// transportReason tells a timeout (a passed deadline, or the client's own limit) from any other failed request.
func transportReason(err error) RevokeReason {
	var netErr net.Error
	if errors.Is(err, context.DeadlineExceeded) || (errors.As(err, &netErr) && netErr.Timeout()) {
		return RevokeReasonTimeout
	}
	return RevokeReasonTransport
}
