// Package logout implements the best-effort server side of signing out: it marks the installation signed out and asks
// WorkOS to revoke the session the access token belongs to. The app never depends on it: signing out on the iPhone
// finishes whatever this answers, or if it never answers.
package logout

import (
	"context"
	"errors"
	"time"
)

// RevokeTimeout bounds the WorkOS revoke. It runs detached from the request, so an app that gave up waiting (it waits
// about three seconds) does not cancel a revoke already on its way.
const RevokeTimeout = 5 * time.Second

// Verifier turns a bearer access token into its verified WorkOS user ID and session ID (the `sid` claim).
type Verifier interface {
	VerifySession(ctx context.Context, token string) (userID, sessionID string, err error)
}

// Store records that an installation signed out.
type Store interface {
	// MarkSignedOut stamps the account's installation signed out, keeping the first stamp on a repeat. It returns false
	// when the account has no such installation, which is not an error.
	MarkSignedOut(ctx context.Context, accountID, installationID string, at time.Time) (bool, error)
}

// Revoker ends a WorkOS session.
type Revoker interface {
	RevokeSession(ctx context.Context, sessionID string) error
}

// RevokeOutcome says what happened to the WorkOS session.
type RevokeOutcome string

const (
	RevokeDone   RevokeOutcome = "revoked"
	RevokeFailed RevokeOutcome = "failed"
)

type Result struct {
	// InstallationSignedOut is false when the account never bootstrapped this installation.
	InstallationSignedOut bool
	Revoke                RevokeOutcome
	// RevokeErr is why the revoke failed, for the caller to classify; nil when it succeeded.
	RevokeErr error
}

type Service struct {
	verifier Verifier
	store    Store
	revoker  Revoker
	clock    func() time.Time
}

func New(verifier Verifier, store Store, revoker Revoker, clock func() time.Time) (*Service, error) {
	if verifier == nil || store == nil || revoker == nil || clock == nil {
		return nil, errors.New("logout: missing dependency")
	}
	return &Service{verifier: verifier, store: store, revoker: revoker, clock: clock}, nil
}

// Logout verifies the token, marks the installation signed out, then revokes the token's WorkOS session.
//
// A revoke failure is reported in the Result, never as an error: the local part decides the answer, so a WorkOS outage
// cannot fail a logout. A local failure is returned as the error, but the revoke is still attempted first, because
// ending the session is the part that protects the account. Verification errors are bootstrap.ErrUnauthorized or
// bootstrap.ErrVerificationUnavailable, and touch nothing.
func (s *Service) Logout(ctx context.Context, token, installationID string) (Result, error) {
	userID, sessionID, err := s.verifier.VerifySession(ctx, token)
	if err != nil {
		return Result{}, err
	}
	marked, storeErr := s.store.MarkSignedOut(ctx, userID, installationID, s.clock().UTC())
	result := Result{InstallationSignedOut: marked && storeErr == nil, Revoke: RevokeDone}
	revokeCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), RevokeTimeout)
	defer cancel()
	if err := s.revoker.RevokeSession(revokeCtx, sessionID); err != nil {
		result.Revoke = RevokeFailed
		result.RevokeErr = err
	}
	return result, storeErr
}
