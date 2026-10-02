// Package recovery implements the Forgot PIN challenge. Start records a pending challenge for the signed-in
// account and installation; in V1 the operator then issues a six-digit code for it (Operator.Issue, run through
// cmd/admin) and hands it to the account holder. Verify checks the code with an expiry, an attempt limit, and
// one-time use. A successful verify is the whole result; the iOS flow then replaces its local PIN.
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

// Delivery tells someone that a challenge is waiting for a code. It is the replaceable delivery port: V1 uses
// ManualDelivery, and a later provider can send a code it issues itself through the same seam.
type Delivery interface {
	Deliver(ctx context.Context, accountID, challengeID string) error
}

// ManualDelivery sends nothing. The operator lists pending challenges and issues a code with cmd/admin.
type ManualDelivery struct{}

func (ManualDelivery) Deliver(context.Context, string, string) error { return nil }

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
	// Consume marks an active challenge used, only while its stored verifier still equals verifier. It returns
	// false if another request consumed it first or the operator re-issued its code since the verifier was read.
	Consume(ctx context.Context, challengeID string, verifier []byte, now time.Time) (bool, error)
}

type Config struct {
	Verifier Verifier
	Delivery Delivery
	Store    Store
	Key      []byte
	Clock    func() time.Time
}

type Service struct {
	verifier Verifier
	delivery Delivery
	store    Store
	key      []byte
	clock    func() time.Time
}

func New(c Config) (*Service, error) {
	if c.Verifier == nil || c.Delivery == nil || c.Store == nil || c.Clock == nil {
		return nil, errors.New("recovery: missing dependency")
	}
	if len(c.Key) < MinKeyBytes {
		return nil, fmt.Errorf("recovery: key must be at least %d bytes", MinKeyBytes)
	}
	return &Service{verifier: c.Verifier, delivery: c.Delivery, store: c.Store, key: append([]byte(nil), c.Key...), clock: c.Clock}, nil
}

type Started struct {
	ChallengeID string    `json:"challenge_id"`
	ExpiresAt   time.Time `json:"expires_at"`
}

// Start records a pending challenge and hands it to the delivery port. The stored verifier is random bytes that
// no code maps to, so a code exists only once the operator issues one for this challenge.
func (s *Service) Start(ctx context.Context, token, installationID string) (Started, error) {
	accountID, err := s.authorize(ctx, token, installationID)
	if err != nil {
		return Started{}, err
	}
	now := s.clock().UTC()
	id, err := ids.New(now)
	if err != nil {
		return Started{}, err
	}
	placeholder := make([]byte, sha256.Size)
	if _, err := rand.Read(placeholder); err != nil {
		return Started{}, err
	}
	// Opportunistic and bounded; a failure here must not block recovery, and the insert below reports a
	// broken store anyway.
	_, _ = s.store.DeleteChallengesBefore(ctx, now.Add(-Retention), CleanupBatch)
	challenge := Challenge{ID: id, AccountID: accountID, InstallationID: installationID, CodeVerifier: placeholder, CreatedAt: now, ExpiresAt: now.Add(ChallengeTTL)}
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
	if err := s.delivery.Deliver(ctx, accountID, id); err != nil {
		// The start stays counted; voiding keeps a challenge nobody was told about from being issued a code.
		deliverErr := fmt.Errorf("recovery: deliver: %w", err)
		if voidErr := s.store.VoidChallenge(context.WithoutCancel(ctx), id, now); voidErr != nil {
			return Started{}, errors.Join(deliverErr, voidErr)
		}
		return Started{}, deliverErr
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
	if !hmac.Equal(stored, codeVerifier(s.key, challengeID, code)) {
		if attempts >= MaxAttempts {
			return ErrAttemptsExhausted
		}
		return ErrInvalidCode
	}
	// Consuming against the verifier just compared means a code re-issued while this request was in flight
	// replaces the old one strictly: the old code cannot win the race.
	consumed, err := s.store.Consume(ctx, challengeID, stored, now)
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

// codeVerifier is HMAC-SHA256(key, challenge_id ":" code). Binding the challenge ID means a code issued for one
// challenge never matches another.
func codeVerifier(key []byte, challengeID, code string) []byte {
	mac := hmac.New(sha256.New, key)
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
