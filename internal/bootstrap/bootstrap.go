package bootstrap

import (
	"context"
	"errors"
	"time"
)

var (
	ErrUnauthorized            = errors.New("unauthorized")
	ErrVerificationUnavailable = errors.New("verification unavailable")
)

type Device struct {
	Platform   string `json:"platform"`
	Model      string `json:"model"`
	OSVersion  string `json:"os_version"`
	AppVersion string `json:"app_version"`
	AppBuild   string `json:"app_build"`
}

type Input struct {
	InstallationID string `json:"installation_id"`
	Device         Device `json:"device"`
}

type Result struct {
	AccountID string `json:"account_id"`
	DeviceID  string `json:"device_id"`
	// Email is the WorkOS user's email, read server-side for the verified user ID.
	// It is a display label only, omitted when the lookup is unavailable.
	Email string `json:"email,omitempty"`
}

type Verifier interface {
	Verify(context.Context, string) (string, error)
}
type Store interface {
	Bootstrap(context.Context, string, Input, time.Time) (string, error)
}

// emailLookupTimeout bounds how long a bootstrap waits for the optional email.
const emailLookupTimeout = 2 * time.Second

// EmailLookup returns the email of a user ID that a Verifier has already accepted.
type EmailLookup interface {
	Email(context.Context, string) (string, error)
}

type Service struct {
	verifier Verifier
	store    Store
	emails   EmailLookup
	clock    func() time.Time
}

func New(verifier Verifier, store Store, clock func() time.Time) *Service {
	return &Service{verifier: verifier, store: store, clock: clock}
}

func NewWithEmails(verifier Verifier, store Store, emails EmailLookup, clock func() time.Time) *Service {
	return &Service{verifier: verifier, store: store, emails: emails, clock: clock}
}

func (s *Service) Bootstrap(ctx context.Context, token string, input Input) (Result, error) {
	userID, err := s.verifier.Verify(ctx, token)
	if err != nil {
		return Result{}, err
	}
	deviceID, err := s.store.Bootstrap(ctx, userID, input, s.clock().UTC())
	if err != nil {
		return Result{}, err
	}
	result := Result{AccountID: userID, DeviceID: deviceID}
	if s.emails != nil {
		// Best effort: a failed or slow lookup leaves the email out rather than failing or stalling sign-in.
		lookupCtx, cancel := context.WithTimeout(ctx, emailLookupTimeout)
		defer cancel()
		if email, lookupErr := s.emails.Email(lookupCtx, userID); lookupErr == nil {
			result.Email = email
		}
	}
	return result, nil
}
