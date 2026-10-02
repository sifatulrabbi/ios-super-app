package httpapi

import (
	"errors"
	"mime"
	"net/http"

	"github.com/sifatulrabbi/ios-super-app/internal/bootstrap"
	"github.com/sifatulrabbi/ios-super-app/internal/ids"
	"github.com/sifatulrabbi/ios-super-app/internal/logout"
	"github.com/sifatulrabbi/ios-super-app/internal/workos"
)

const logoutBodyLimit = 8 * 1024

// WithLogout enables POST /v1/auth/logout; without it the route answers 503 service_unavailable.
func WithLogout(service *logout.Service) Option {
	return func(a *API) { a.logout = service }
}

// serveLogout is the best-effort server side of signing out. A verified request answers 200 even when WorkOS could
// not revoke the session (`session_revoked: false`), so retries and repeats succeed too; only a local failure is a
// 500. It logs one line per handled request: the outcome, whether the installation was found, and the revoke result
// with its failure reason (invalid_session_id, timeout, transport, status) and WorkOS's HTTP status. Never the token, session ID, user ID, or installation ID.
func (a *API) serveLogout(w http.ResponseWriter, r *http.Request, id string) int {
	if r.Method != http.MethodPost {
		writeError(w, http.StatusMethodNotAllowed, id, "method_not_allowed", "Method not allowed", nil)
		return http.StatusMethodNotAllowed
	}
	w.Header().Set("Cache-Control", "no-store")
	status, code, message := a.logoutOutcome(w, r, id)
	if status != http.StatusOK {
		writeError(w, status, id, code, message, nil)
		if status != http.StatusInternalServerError {
			a.logger.Info("logout", "request_id", id, "outcome", code)
		}
	}
	return status
}

func (a *API) logoutOutcome(w http.ResponseWriter, r *http.Request, id string) (int, string, string) {
	if a.logout == nil {
		return http.StatusServiceUnavailable, "service_unavailable", "Logout temporarily unavailable"
	}
	token, ok := bearer(r.Header.Get("Authorization"))
	if !ok {
		return http.StatusUnauthorized, "unauthorized", "Authentication required"
	}
	mediaType, _, parseErr := mime.ParseMediaType(r.Header.Get("Content-Type"))
	if parseErr != nil || mediaType != "application/json" {
		return http.StatusUnsupportedMediaType, "unsupported_media_type", "Content-Type must be application/json"
	}
	var input struct {
		InstallationID string `json:"installation_id"`
	}
	if err := decodeStrict(w, r, logoutBodyLimit, &input); err != nil {
		if errors.Is(err, errTooLarge) {
			return http.StatusRequestEntityTooLarge, "payload_too_large", "Request body too large"
		}
		return http.StatusBadRequest, "invalid_request", "Invalid request"
	}
	installationID, err := ids.Normalize(input.InstallationID)
	if err != nil {
		return http.StatusBadRequest, "invalid_request", "Invalid request"
	}
	result, err := a.logout.Logout(r.Context(), token, installationID)
	switch {
	case errors.Is(err, bootstrap.ErrUnauthorized):
		return http.StatusUnauthorized, "unauthorized", "Authentication required"
	case errors.Is(err, bootstrap.ErrVerificationUnavailable):
		return http.StatusServiceUnavailable, "service_unavailable", "Authentication temporarily unavailable"
	}
	attrs := []any{"request_id", id, "session_revoke", string(result.Revoke)}
	var revokeErr *workos.RevokeError
	if errors.As(result.RevokeErr, &revokeErr) {
		attrs = append(attrs, "revoke_reason", string(revokeErr.Reason), "workos_status", revokeErr.Status)
	} else if result.RevokeErr != nil {
		attrs = append(attrs, "revoke_error_class", errorClass(result.RevokeErr))
	}
	if err != nil {
		a.logger.Info("logout", append(attrs, "outcome", "internal_error", "error_class", errorClass(err))...)
		return http.StatusInternalServerError, "internal_error", "Internal server error"
	}
	installation := "unknown"
	if result.InstallationSignedOut {
		installation = "signed_out"
	}
	a.logger.Info("logout", append(attrs, "outcome", "signed_out", "installation", installation)...)
	writeJSON(w, http.StatusOK, response{Data: map[string]bool{"signed_out": true, "session_revoked": result.Revoke == logout.RevokeDone}, Meta: meta{id}})
	return http.StatusOK, "", ""
}
