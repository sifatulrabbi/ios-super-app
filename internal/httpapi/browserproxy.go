package httpapi

import (
	"context"
	"errors"
	"net/http"
	"time"

	"github.com/sifatulrabbi/ios-super-app/internal/bootstrap"
	"github.com/sifatulrabbi/ios-super-app/internal/proxytoken"
)

// proxyTokenLife is long because the proxy ends a connection when its token expires: a film or a big download should
// outlast it. Changing the shared key revokes every token at once.
const proxyTokenLife = 12 * time.Hour

// proxyUsername is fixed: the login names no account, so the proxy can't tell who is browsing.
const proxyUsername = "phone"

// BrowserProxyConfig is where phones reach the Browser's VPN proxy and who may use it.
type BrowserProxyConfig struct {
	Host string
	Port int
	Key  []byte
	// UserIDs are the WorkOS users allowed in. Anyone can create an account, but the VPN is the owner's own line.
	UserIDs map[string]bool
}

type browserProxy struct {
	BrowserProxyConfig
	verifier interface {
		Verify(ctx context.Context, token string) (userID string, err error)
	}
	clock func() time.Time
}

// WithBrowserProxy enables POST /v1/browser-proxy/token; without it the route answers 503 browser_proxy_unavailable.
func WithBrowserProxy(verifier interface {
	Verify(ctx context.Context, token string) (userID string, err error)
}, config BrowserProxyConfig, clock func() time.Time) Option {
	return func(a *API) { a.proxy = &browserProxy{config, verifier, clock} }
}

func (a *API) serveBrowserProxyToken(w http.ResponseWriter, r *http.Request, id string) int {
	fail := func(status int, code, message string) int {
		writeError(w, status, id, code, message, nil)
		return status
	}
	if r.Method != http.MethodPost {
		return fail(http.StatusMethodNotAllowed, "method_not_allowed", "Method not allowed")
	}
	w.Header().Set("Cache-Control", "no-store")
	if a.proxy == nil {
		return fail(http.StatusServiceUnavailable, "browser_proxy_unavailable", "The Browser VPN is not available")
	}
	token, ok := bearer(r.Header.Get("Authorization"))
	if !ok {
		return fail(http.StatusUnauthorized, "unauthorized", "Authentication required")
	}
	userID, err := a.proxy.verifier.Verify(r.Context(), token)
	switch {
	case errors.Is(err, bootstrap.ErrUnauthorized):
		return fail(http.StatusUnauthorized, "unauthorized", "Authentication required")
	case err != nil:
		return fail(http.StatusServiceUnavailable, "service_unavailable", "Authentication temporarily unavailable")
	case !a.proxy.UserIDs[userID]:
		return fail(http.StatusForbidden, "browser_proxy_not_allowed", "This account can't use the Browser VPN")
	}
	expires := a.proxy.clock().Add(proxyTokenLife).UTC().Truncate(time.Second)
	writeJSON(w, http.StatusOK, response{Data: map[string]any{
		"host": a.proxy.Host, "port": a.proxy.Port, "username": proxyUsername,
		"password": proxytoken.Issue(a.proxy.Key, expires), "expires_at": expires.Format(time.RFC3339),
	}, Meta: meta{id}})
	return http.StatusOK
}
