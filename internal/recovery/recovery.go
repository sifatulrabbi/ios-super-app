// Package recovery implements the Forgot PIN email challenge: start sends a six-digit code to the
// account's WorkOS email, and verify checks it with an expiry, an attempt limit, and one-time use.
// A successful verify is the whole result; the iOS flow then replaces its local PIN.
package recovery

import (
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"math/big"
	"time"

	"github.com/sifatulrabbi/ios-super-app/internal/ids"
)

const (
	ChallengeTTL = 10 * time.Minute
	MaxAttempts  = 5
	MinKeyBytes  = 32
	// Retention is how long a challenge row is kept. It must exceed the longest start window, because the
	// limits count rows; old rows are deleted a bounded batch at a time during later starts.
	Retention    = 7 * 24 * time.Hour
	CleanupBatch = 100

	emailLookupTimeout = 5 * time.Second
)

// Limit allows at most Max starts per account in any rolling Window.
type Limit struct {
	Window time.Duration
	Max    int
}

// StartLimits are checked together, atomically, on every start.
var StartLimits = []Limit{{Window: time.Hour, Max: 3}, {Window: 24 * time.Hour, Max: 6}}

var (
	ErrInstallationNotBound = errors.New("installation not bound to account")
	ErrEmailUnavailable     = errors.New("account email unavailable")
	ErrDeliveryFailed       = errors.New("recovery email delivery failed")
	ErrRateLimited          = errors.New("recovery start rate limited")
	ErrNoChallenge          = errors.New("no active recovery challenge")
	ErrExpired              = errors.New("recovery challenge expired")
	ErrAttemptsExhausted    = errors.New("recovery attempts exhausted")
	ErrInvalidCode          = errors.New("invalid recovery code")
)

// RateLimitedError reports how long until the oldest start in the window ages out.
type RateLimitedError struct{ RetryAfter time.Duration }

func (e *RateLimitedError) Error() string        { return ErrRateLimited.Error() }
func (e *RateLimitedError) Is(target error) bool { return target == ErrRateLimited }

// Verifier turns a bearer access token into a verified WorkOS user ID.
type Verifier interface {
	Verify(ctx context.Context, token string) (string, error)
}

// EmailLookup returns the email of a user ID that the Verifier accepted.
type EmailLookup interface {
	Email(ctx context.Context, userID string) (string, error)
}

// EmailSender delivers a recovery code. It is the replaceable email-provider port.
type EmailSender interface {
	SendRecoveryCode(ctx context.Context, to, code string) error
}

type Challenge struct {
	ID             string
	AccountID      string
	InstallationID string
	CodeVerifier   []byte
	CreatedAt      time.Time
	ExpiresAt      time.Time
}

// Store persists challenges. Every method that changes attempts or consumption must be atomic.
type Store interface {
	InstallationBound(ctx context.Context, accountID, installationID string) (bool, error)
	// CreateChallenge inserts c only if, for every limit, the account made fewer than Max challenges in
	// the Window ending at c.CreatedAt, and voids the account+installation's other active challenges in
	// the same transaction. Otherwise it returns created=false and the time every limit allows a start.
	CreateChallenge(ctx context.Context, c Challenge, limits []Limit) (created bool, retryAt time.Time, err error)
	VoidChallenge(ctx context.Context, challengeID string, now time.Time) error
	// DeleteChallengesBefore deletes at most max challenges created before cutoff.
	DeleteChallengesBefore(ctx context.Context, cutoff time.Time, max int) (int64, error)
	// ReserveAttempt atomically spends one attempt on an active, unexpired challenge with fewer than
	// maxAttempts attempts, and returns its verifier and the attempt count after the increment. If none
	// qualifies it returns ErrNoChallenge, ErrExpired, or ErrAttemptsExhausted.
	ReserveAttempt(ctx context.Context, challengeID, accountID, installationID string, now time.Time, maxAttempts int) (verifier []byte, attempts int, err error)
	// Consume marks an active challenge used; it returns false if another request consumed it first.
	Consume(ctx context.Context, challengeID string, now time.Time) (bool, error)
}

type Config struct {
	Verifier Verifier
	Emails   EmailLookup
	Sender   EmailSender
	Store    Store
	Key      []byte
	Clock    func() time.Time
}

type Service struct {
	verifier Verifier
	emails   EmailLookup
	sender   EmailSender
	store    Store
	key      []byte
	clock    func() time.Time
}

func New(c Config) (*Service, error) {
	if c.Verifier == nil || c.Emails == nil || c.Sender == nil || c.Store == nil || c.Clock == nil {
		return nil, errors.New("recovery: missing dependency")
	}
	if len(c.Key) < MinKeyBytes {
		return nil, fmt.Errorf("recovery: key must be at least %d bytes", MinKeyBytes)
	}
	return &Service{verifier: c.Verifier, emails: c.Emails, sender: c.Sender, store: c.Store, key: append([]byte(nil), c.Key...), clock: c.Clock}, nil
}

type Started struct {
	ChallengeID string    `json:"challenge_id"`
	ExpiresAt   time.Time `json:"expires_at"`
}

// Start sends a fresh code. The email comes only from WorkOS for the verified user, and is read before
// anything is stored, so a failed lookup neither creates a challenge nor counts toward the limit.
func (s *Service) Start(ctx context.Context, token, installationID string) (Started, error) {
	accountID, err := s.authorize(ctx, token, installationID)
	if err != nil {
		return Started{}, err
	}
	lookupCtx, cancel := context.WithTimeout(ctx, emailLookupTimeout)
	email, err := s.emails.Email(lookupCtx, accountID)
	cancel()
	if err != nil || email == "" {
		return Started{}, ErrEmailUnavailable
	}
	now := s.clock().UTC()
	id, err := ids.New(now)
	if err != nil {
		return Started{}, err
	}
	code, err := newCode(nil)
	if err != nil {
		return Started{}, err
	}
	// Opportunistic and bounded; a failure here must not block recovery, and the insert below reports a
	// broken store anyway.
	_, _ = s.store.DeleteChallengesBefore(ctx, now.Add(-Retention), CleanupBatch)
	challenge := Challenge{ID: id, AccountID: accountID, InstallationID: installationID, CodeVerifier: s.codeVerifier(id, code), CreatedAt: now, ExpiresAt: now.Add(ChallengeTTL)}
	created, retryAt, err := s.store.CreateChallenge(ctx, challenge, StartLimits)
	if err != nil {
		return Started{}, err
	}
	if !created {
		retry := retryAt.Sub(now)
		if retry < time.Second {
			retry = time.Second
		}
		return Started{}, &RateLimitedError{RetryAfter: retry}
	}
	if err := s.sender.SendRecoveryCode(ctx, email, code); err != nil {
		// The provider may still have delivered it, so the start stays counted; voiding keeps an
		// unconfirmed code from being usable.
		if voidErr := s.store.VoidChallenge(context.WithoutCancel(ctx), id, now); voidErr != nil {
			return Started{}, errors.Join(ErrDeliveryFailed, voidErr)
		}
		return Started{}, ErrDeliveryFailed
	}
	return Started{ChallengeID: id, ExpiresAt: challenge.ExpiresAt}, nil
}

// Verify spends one attempt before comparing, so concurrent guesses cannot exceed MaxAttempts.
func (s *Service) Verify(ctx context.Context, token, installationID, challengeID, code string) error {
	accountID, err := s.authorize(ctx, token, installationID)
	if err != nil {
		return err
	}
	now := s.clock().UTC()
	stored, attempts, err := s.store.ReserveAttempt(ctx, challengeID, accountID, installationID, now, MaxAttempts)
	if err != nil {
		return err
	}
	if !hmac.Equal(stored, s.codeVerifier(challengeID, code)) {
		if attempts >= MaxAttempts {
			return ErrAttemptsExhausted
		}
		return ErrInvalidCode
	}
	consumed, err := s.store.Consume(ctx, challengeID, now)
	if err != nil {
		return err
	}
	if !consumed {
		return ErrNoChallenge
	}
	return nil
}

func (s *Service) authorize(ctx context.Context, token, installationID string) (string, error) {
	accountID, err := s.verifier.Verify(ctx, token)
	if err != nil {
		return "", err
	}
	bound, err := s.store.InstallationBound(ctx, accountID, installationID)
	if err != nil {
		return "", err
	}
	if !bound {
		return "", ErrInstallationNotBound
	}
	return accountID, nil
}

func (s *Service) codeVerifier(challengeID, code string) []byte {
	mac := hmac.New(sha256.New, s.key)
	mac.Write([]byte(challengeID))
	mac.Write([]byte{':'})
	mac.Write([]byte(code))
	return mac.Sum(nil)
}

var codeSpace = big.NewInt(1_000_000)

// newCode returns a uniform six-digit code; leading zeros are part of the code. A nil reader uses crypto/rand.
func newCode(random io.Reader) (string, error) {
	if random == nil {
		random = rand.Reader
	}
	n, err := rand.Int(random, codeSpace)
	if err != nil {
		return "", err
	}
	return fmt.Sprintf("%06d", n.Int64()), nil
}
