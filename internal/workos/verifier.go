package workos

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"

	"github.com/lestrrat-go/jwx/v3/jwk"
	"github.com/lestrrat-go/jwx/v3/jwt"
	"github.com/sifatulrabbi/ios-super-app/internal/bootstrap"
)

type Config struct {
	JWKSURL                       string
	Issuer                        string
	ClientID                      string
	Clock                         func() time.Time
	OnReject                      func(string)
	AllowInsecureLoopbackForTests bool
}

type Verifier struct {
	cfg       Config
	client    *http.Client
	mu        sync.Mutex
	keys      jwk.Set
	fetchedAt time.Time
}

func NewVerifier(cfg Config) (*Verifier, error) {
	u, err := url.Parse(cfg.JWKSURL)
	if err != nil || u.Host == "" || (u.Scheme != "https" && !(cfg.AllowInsecureLoopbackForTests && u.Scheme == "http" && (u.Hostname() == "localhost" || u.Hostname() == "127.0.0.1"))) {
		return nil, errors.New("invalid JWKS URL")
	}
	if cfg.Issuer == "" || cfg.ClientID == "" {
		return nil, errors.New("WorkOS issuer and client ID are required")
	}
	if cfg.Clock == nil {
		cfg.Clock = time.Now
	}
	return &Verifier{cfg: cfg, client: &http.Client{Timeout: 5 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}}, nil
}

func (v *Verifier) Verify(ctx context.Context, raw string) (string, error) {
	subject, _, err := v.VerifySession(ctx, raw)
	return subject, err
}

// VerifySession is Verify that also returns the token's WorkOS session ID (its `sid` claim), which logout revokes.
func (v *Verifier) VerifySession(ctx context.Context, raw string) (string, string, error) {
	if raw == "" || len(raw) > 16*1024 {
		v.reject("token_missing_or_oversized")
		return "", "", bootstrap.ErrUnauthorized
	}
	set, err := v.keySet(ctx)
	if err != nil {
		return "", "", bootstrap.ErrVerificationUnavailable
	}
	token, err := v.parse(raw, set)
	if err != nil {
		v.reject(err.Error())
		return "", "", bootstrap.ErrUnauthorized
	}
	subject, ok := token.Subject()
	if !ok || !strings.HasPrefix(subject, "user_") || len(subject) > 128 {
		v.reject("subject_invalid")
		return "", "", bootstrap.ErrUnauthorized
	}
	var clientID, sessionID string
	if token.Get("client_id", &clientID) != nil || clientID != v.cfg.ClientID {
		v.reject("client_id_mismatch")
		return "", "", bootstrap.ErrUnauthorized
	}
	if token.Get("sid", &sessionID) != nil || !strings.HasPrefix(sessionID, "session_") {
		v.reject("session_id_invalid")
		return "", "", bootstrap.ErrUnauthorized
	}
	return subject, sessionID, nil
}

func (v *Verifier) reject(reason string) {
	if v.cfg.OnReject != nil {
		v.cfg.OnReject(reason)
	}
}

func (v *Verifier) parse(raw string, set jwk.Set) (jwt.Token, error) {
	token, err := jwt.Parse([]byte(raw), jwt.WithKeySet(set), jwt.WithValidate(false))
	if err != nil {
		return nil, errors.New("signature_or_format_invalid")
	}
	issuer, ok := token.Issuer()
	if !ok || issuer != v.cfg.Issuer {
		return nil, errors.New("issuer_mismatch")
	}
	if err := jwt.Validate(token, jwt.WithIssuer(v.cfg.Issuer), jwt.WithRequiredClaim("exp"), jwt.WithRequiredClaim("iat"), jwt.WithClock(jwt.ClockFunc(v.cfg.Clock)), jwt.WithAcceptableSkew(0)); err != nil {
		return nil, errors.New("time_or_required_claim_invalid")
	}
	return token, nil
}

func (v *Verifier) keySet(ctx context.Context) (jwk.Set, error) {
	v.mu.Lock()
	defer v.mu.Unlock()
	if v.keys != nil && v.cfg.Clock().Sub(v.fetchedAt) < 5*time.Minute {
		return v.keys, nil
	}
	set, err := jwk.Fetch(ctx, v.cfg.JWKSURL, jwk.WithHTTPClient(v.client), jwk.WithMaxFetchBodySize(64*1024))
	if err != nil {
		return nil, fmt.Errorf("JWKS fetch: %w", err)
	}
	if set.Len() > 16 {
		return nil, errors.New("JWKS exceeds key limit")
	}
	allowed := jwk.NewSet()
	for i := 0; i < set.Len(); i++ {
		key, _ := set.Key(i)
		if key.KeyType().String() != "RSA" {
			continue
		}
		if kid, ok := key.KeyID(); !ok || kid == "" {
			continue
		}
		if use, ok := key.KeyUsage(); ok && use != "sig" {
			continue
		}
		if algorithm, ok := key.Algorithm(); ok && algorithm.String() != "RS256" {
			continue
		}
		if _, ok := key.Algorithm(); !ok {
			if err := key.Set("alg", "RS256"); err != nil {
				return nil, err
			}
		}
		if err := allowed.AddKey(key); err != nil {
			return nil, err
		}
	}
	if allowed.Len() == 0 {
		return nil, errors.New("JWKS has no permitted RSA signing keys")
	}
	v.keys = allowed
	v.fetchedAt = v.cfg.Clock()
	return allowed, nil
}
