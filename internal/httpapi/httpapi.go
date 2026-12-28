package httpapi

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"mime"
	"net/http"
	"strings"
	"time"

	"github.com/sifatulrabbi/ios-super-app/internal/bootstrap"
	"github.com/sifatulrabbi/ios-super-app/internal/ids"
	"github.com/sifatulrabbi/ios-super-app/internal/logout"
	"github.com/sifatulrabbi/ios-super-app/internal/recovery"
	"github.com/sifatulrabbi/ios-super-app/internal/workos"
)

type API struct {
	service   *bootstrap.Service
	refresher interface {
		Refresh(context.Context, string) (workos.Tokens, error)
	}
	ready    func(context.Context) error
	logger   *slog.Logger
	recovery *recovery.Service
	logout   *logout.Service
	proxy    *browserProxy
}

// Option adds an optional route group to the API.
type Option func(*API)

// WithRecovery enables the Forgot PIN routes; without it they answer 503 recovery_unavailable.
func WithRecovery(service *recovery.Service) Option {
	return func(a *API) { a.recovery = service }
}

func New(service *bootstrap.Service, ready func(context.Context) error, logger *slog.Logger, options ...Option) http.Handler {
	return apply(&API{service: service, ready: ready, logger: logger}, options)
}

func NewWithRefresh(service *bootstrap.Service, refresher interface {
	Refresh(context.Context, string) (workos.Tokens, error)
}, ready func(context.Context) error, logger *slog.Logger, options ...Option) http.Handler {
	return apply(&API{service: service, refresher: refresher, ready: ready, logger: logger}, options)
}

func apply(a *API, options []Option) *API {
	for _, option := range options {
		option(a)
	}
	return a
}

type meta struct {
	RequestID string `json:"request_id"`
}
type response struct {
	Data  any       `json:"data,omitempty"`
	Error *apiError `json:"error,omitempty"`
	Meta  meta      `json:"meta"`
}
type apiError struct {
	Code    string   `json:"code"`
	Message string   `json:"message"`
	Details []detail `json:"details,omitempty"`
}
type detail struct {
	Field string `json:"field"`
	Code  string `json:"code"`
}

func (a *API) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	id, err := requestID()
	if err != nil {
		http.Error(w, "service unavailable", http.StatusServiceUnavailable)
		return
	}
	w.Header().Set("X-Request-ID", id)
	w.Header().Set("Content-Type", "application/json")
	status := http.StatusOK
	// Every case below matches a fixed route, so the path is one of ours; the default case swaps it for
	// "unmatched" so a typed path never reaches the log. URL.Path never holds the query string.
	logPath := r.URL.Path
	defer func() {
		a.logger.Info("request", "request_id", id, "method", r.Method, "path", logPath, "status", status)
	}()
	switch r.URL.Path {
	case "/v1/auth/refresh":
		if r.Method != http.MethodPost {
			status = http.StatusMethodNotAllowed
			writeError(w, status, id, "method_not_allowed", "Method not allowed", nil)
			return
		}
		mediaType, _, parseErr := mime.ParseMediaType(r.Header.Get("Content-Type"))
		if parseErr != nil || mediaType != "application/json" {
			status = http.StatusUnsupportedMediaType
			writeError(w, status, id, "unsupported_media_type", "Content-Type must be application/json", nil)
			return
		}
		if a.refresher == nil {
			status = http.StatusServiceUnavailable
			writeError(w, status, id, "service_unavailable", "Authentication temporarily unavailable", nil)
			return
		}
		r.Body = http.MaxBytesReader(w, r.Body, 8*1024)
		var input struct {
			RefreshToken string `json:"refresh_token"`
		}
		decoder := json.NewDecoder(r.Body)
		decoder.DisallowUnknownFields()
		if err := decoder.Decode(&input); err != nil {
			status = http.StatusBadRequest
			writeError(w, status, id, "invalid_request", "Invalid request", nil)
			return
		}
		if err := decoder.Decode(new(any)); err != io.EOF || input.RefreshToken == "" {
			status = http.StatusBadRequest
			writeError(w, status, id, "invalid_request", "Invalid request", nil)
			return
		}
		tokens, err := a.refresher.Refresh(r.Context(), input.RefreshToken)
		switch {
		case errors.Is(err, workos.ErrRefreshRejected):
			status = http.StatusUnauthorized
			writeError(w, status, id, "unauthorized", "Authentication required", nil)
		case err != nil:
			status = http.StatusServiceUnavailable
			writeError(w, status, id, "service_unavailable", "Authentication temporarily unavailable", nil)
		default:
			w.Header().Set("Cache-Control", "no-store")
			writeJSON(w, status, response{Data: tokens, Meta: meta{id}})
		}
	case "/healthz", "/readyz":
		if r.Method != http.MethodGet {
			status = http.StatusMethodNotAllowed
			writeError(w, status, id, "method_not_allowed", "Method not allowed", nil)
			return
		}
		if r.URL.Path == "/readyz" && a.ready(r.Context()) != nil {
			status = http.StatusServiceUnavailable
			writeError(w, status, id, "service_unavailable", "Service unavailable", nil)
			return
		}
		writeJSON(w, status, response{Data: map[string]string{"status": "ok"}, Meta: meta{id}})
	case "/v1/device/bootstrap":
		if r.Method != http.MethodPost {
			status = http.StatusMethodNotAllowed
			writeError(w, status, id, "method_not_allowed", "Method not allowed", nil)
			return
		}
		token, ok := bearer(r.Header.Get("Authorization"))
		if !ok {
			status = http.StatusUnauthorized
			writeError(w, status, id, "unauthorized", "Authentication required", nil)
			return
		}
		mediaType, _, parseErr := mime.ParseMediaType(r.Header.Get("Content-Type"))
		if parseErr != nil || mediaType != "application/json" {
			status = http.StatusUnsupportedMediaType
			writeError(w, status, id, "unsupported_media_type", "Content-Type must be application/json", nil)
			return
		}
		input, parseErr := parseInput(w, r)
		if parseErr != nil {
			status = http.StatusBadRequest
			code := "invalid_request"
			message := "Invalid request"
			if errors.Is(parseErr, errTooLarge) {
				status = http.StatusRequestEntityTooLarge
				code = "payload_too_large"
				message = "Request body too large"
			}
			writeError(w, status, id, code, message, nil)
			return
		}
		result, serviceErr := a.service.Bootstrap(r.Context(), token, input)
		switch {
		case errors.Is(serviceErr, bootstrap.ErrUnauthorized):
			status = http.StatusUnauthorized
			writeError(w, status, id, "unauthorized", "Authentication required", nil)
		case errors.Is(serviceErr, bootstrap.ErrVerificationUnavailable):
			status = http.StatusServiceUnavailable
			writeError(w, status, id, "service_unavailable", "Authentication temporarily unavailable", nil)
		case serviceErr != nil:
			status = http.StatusInternalServerError
			writeError(w, status, id, "internal_error", "Internal server error", nil)
		default:
			writeJSON(w, status, response{Data: result, Meta: meta{id}})
		}
	case "/v1/auth/logout":
		status = a.serveLogout(w, r, id)
	case "/v1/browser-proxy/token":
		status = a.serveBrowserProxyToken(w, r, id)
	case "/v1/pin-recovery/start", "/v1/pin-recovery/verify":
		status = a.serveRecovery(w, r, id)
	default:
		logPath = "unmatched"
		status = http.StatusNotFound
		writeError(w, status, id, "not_found", "Not found", nil)
	}
}

var errTooLarge = errors.New("body too large")

// decodeStrict reads exactly one JSON value with no unknown fields; an oversized body is errTooLarge.
func decodeStrict(w http.ResponseWriter, r *http.Request, limit int64, into any) error {
	r.Body = http.MaxBytesReader(w, r.Body, limit)
	decoder := json.NewDecoder(r.Body)
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(into); err != nil {
		var sizeErr *http.MaxBytesError
		if errors.As(err, &sizeErr) {
			return errTooLarge
		}
		return err
	}
	if err := decoder.Decode(new(any)); err != io.EOF {
		var sizeErr *http.MaxBytesError
		if errors.As(err, &sizeErr) {
			return errTooLarge
		}
		return errors.New("extra JSON value")
	}
	return nil
}

func parseInput(w http.ResponseWriter, r *http.Request) (bootstrap.Input, error) {
	var input bootstrap.Input
	if err := decodeStrict(w, r, 16*1024, &input); err != nil {
		return input, err
	}
	d := input.Device
	installationID, err := ids.Normalize(input.InstallationID)
	if err != nil || d.Platform != "ios" || d.Model != "iPhone" || !valid(d.OSVersion, 32) || !valid(d.AppVersion, 32) || !valid(d.AppBuild, 32) {
		return input, errors.New("invalid input")
	}
	input.InstallationID = installationID
	return input, nil
}

func valid(value string, max int) bool {
	return value != "" && len(value) <= max && strings.TrimSpace(value) == value
}

func bearer(value string) (string, bool) {
	fields := strings.Fields(value)
	returnToken := ""
	if len(fields) == 2 && strings.EqualFold(fields[0], "Bearer") {
		returnToken = fields[1]
	}
	return returnToken, returnToken != ""
}

func requestID() (string, error) {
	return ids.New(time.Now().UTC())
}

func writeError(w http.ResponseWriter, status int, id, code, message string, details []detail) {
	writeJSON(w, status, response{Error: &apiError{Code: code, Message: message, Details: details}, Meta: meta{id}})
}
func writeJSON(w http.ResponseWriter, status int, body response) {
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(body)
}
