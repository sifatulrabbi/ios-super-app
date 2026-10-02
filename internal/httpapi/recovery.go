package httpapi

import (
	"context"
	"errors"
	"fmt"
	"math"
	"mime"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/sifatulrabbi/ios-super-app/internal/bootstrap"
	"github.com/sifatulrabbi/ios-super-app/internal/ids"
	"github.com/sifatulrabbi/ios-super-app/internal/recovery"
)

const recoveryBodyLimit = 8 * 1024

type recoveryRequest struct {
	InstallationID string `json:"installation_id"`
	ChallengeID    string `json:"challenge_id"`
	Code           string `json:"code"`
}

// serveRecovery handles both Forgot PIN routes and returns the response status. It logs one outcome
// per request: "started", "verified", or the error code. It never logs the code, email, or token.
func (a *API) serveRecovery(w http.ResponseWriter, r *http.Request, id string) int {
	route := strings.TrimPrefix(r.URL.Path, "/v1/pin-recovery/")
	if r.Method != http.MethodPost {
		writeError(w, http.StatusMethodNotAllowed, id, "method_not_allowed", "Method not allowed", nil)
		return http.StatusMethodNotAllowed
	}
	w.Header().Set("Cache-Control", "no-store")
	var cause error
	status, code, message := a.recoveryOutcome(w, r, route, id, &cause)
	outcome := code
	if status == http.StatusOK {
		outcome = map[string]string{"start": "started", "verify": "verified"}[route]
	} else {
		writeError(w, status, id, code, message, nil)
	}
	attrs := []any{"request_id", id, "route", route, "outcome", outcome}
	if status == http.StatusInternalServerError {
		attrs = append(attrs, "error_class", errorClass(cause))
	}
	a.logger.Info("pin recovery", attrs...)
	return status
}

// errorClass names an unexpected error by kind or Go type. Its message is never logged, because store
// and driver errors can quote query arguments.
func errorClass(err error) string {
	switch {
	case err == nil:
		return "none"
	case errors.Is(err, context.Canceled):
		return "canceled"
	case errors.Is(err, context.DeadlineExceeded):
		return "timeout"
	default:
		return fmt.Sprintf("%T", err)
	}
}

// recoveryOutcome writes the success body itself and returns the error triple otherwise; a service
// error is also stored in cause.
func (a *API) recoveryOutcome(w http.ResponseWriter, r *http.Request, route, id string, cause *error) (int, string, string) {
	if a.recovery == nil {
		return http.StatusServiceUnavailable, "recovery_unavailable", "PIN recovery is not available"
	}
	token, ok := bearer(r.Header.Get("Authorization"))
	if !ok {
		return http.StatusUnauthorized, "unauthorized", "Authentication required"
	}
	mediaType, _, parseErr := mime.ParseMediaType(r.Header.Get("Content-Type"))
	if parseErr != nil || mediaType != "application/json" {
		return http.StatusUnsupportedMediaType, "unsupported_media_type", "Content-Type must be application/json"
	}
	var input recoveryRequest
	if err := decodeStrict(w, r, recoveryBodyLimit, &input); err != nil {
		if errors.Is(err, errTooLarge) {
			return http.StatusRequestEntityTooLarge, "payload_too_large", "Request body too large"
		}
		return http.StatusBadRequest, "invalid_request", "Invalid request"
	}
	installationID, err := ids.Normalize(input.InstallationID)
	if err != nil {
		return http.StatusBadRequest, "invalid_request", "Invalid request"
	}
	if route == "start" {
		if input.ChallengeID != "" || input.Code != "" {
			return http.StatusBadRequest, "invalid_request", "Invalid request"
		}
		started, err := a.recovery.Start(r.Context(), token, installationID)
		if err != nil {
			*cause = err
			return recoveryError(w, err)
		}
		writeJSON(w, http.StatusOK, response{Data: map[string]string{"challenge_id": started.ChallengeID, "expires_at": started.ExpiresAt.UTC().Format(time.RFC3339)}, Meta: meta{id}})
		return http.StatusOK, "", ""
	}
	challengeID, err := ids.Normalize(input.ChallengeID)
	if err != nil || !sixDigits(input.Code) {
		return http.StatusBadRequest, "invalid_request", "Invalid request"
	}
	if err := a.recovery.Verify(r.Context(), token, installationID, challengeID, input.Code); err != nil {
		*cause = err
		return recoveryError(w, err)
	}
	writeJSON(w, http.StatusOK, response{Data: map[string]bool{"verified": true}, Meta: meta{id}})
	return http.StatusOK, "", ""
}

func recoveryError(w http.ResponseWriter, err error) (int, string, string) {
	var limited *recovery.RateLimitedError
	switch {
	case errors.Is(err, bootstrap.ErrUnauthorized):
		return http.StatusUnauthorized, "unauthorized", "Authentication required"
	case errors.Is(err, bootstrap.ErrVerificationUnavailable):
		return http.StatusServiceUnavailable, "service_unavailable", "Authentication temporarily unavailable"
	case errors.Is(err, recovery.ErrInstallationNotBound):
		return http.StatusForbidden, "installation_not_bound", "This installation is not registered to the account"
	case errors.Is(err, recovery.ErrEmailUnavailable):
		return http.StatusServiceUnavailable, "recovery_email_unavailable", "The account email is temporarily unavailable"
	case errors.Is(err, recovery.ErrDeliveryFailed):
		return http.StatusServiceUnavailable, "recovery_delivery_failed", "The recovery email could not be sent"
	case errors.As(err, &limited):
		w.Header().Set("Retry-After", strconv.Itoa(int(math.Ceil(limited.RetryAfter.Seconds()))))
		return http.StatusTooManyRequests, "recovery_rate_limited", "Too many recovery codes requested"
	case errors.Is(err, recovery.ErrNoChallenge):
		return http.StatusNotFound, "recovery_no_challenge", "No active recovery code"
	case errors.Is(err, recovery.ErrExpired):
		return http.StatusGone, "recovery_expired", "The recovery code has expired"
	case errors.Is(err, recovery.ErrAttemptsExhausted):
		return http.StatusGone, "recovery_attempts_exhausted", "Too many incorrect codes; request a new one"
	case errors.Is(err, recovery.ErrInvalidCode):
		return http.StatusUnprocessableEntity, "recovery_invalid_code", "Incorrect recovery code"
	default:
		return http.StatusInternalServerError, "internal_error", "Internal server error"
	}
}

func sixDigits(code string) bool {
	if len(code) != 6 {
		return false
	}
	for i := 0; i < len(code); i++ {
		if code[i] < '0' || code[i] > '9' {
			return false
		}
	}
	return true
}
