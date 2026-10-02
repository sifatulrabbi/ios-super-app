package recovery

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"time"
)

var (
	// ErrNoPendingChallenge means the account (or, with no account given, every account) has no active challenge.
	ErrNoPendingChallenge = errors.New("no pending recovery challenge")
	// ErrSeveralAccountsPending means no account was given and more than one account has an active challenge.
	ErrSeveralAccountsPending = errors.New("several accounts have pending recovery challenges")
	// ErrSeveralInstallationsPending means the account has active challenges on more than one installation and no
	// installation was given.
	ErrSeveralInstallationsPending = errors.New("several installations have pending recovery challenges")
)

// Pending is an active challenge as the operator sees it: unconsumed, unvoided, and unexpired. It carries no
// verifier.
type Pending struct {
	ChallengeID    string
	AccountID      string
	InstallationID string
	Attempts       int
	CreatedAt      time.Time
	ExpiresAt      time.Time
}

// OperatorStore is what Operator needs from storage. It never creates challenges.
type OperatorStore interface {
	// ActiveChallenges lists unconsumed, unvoided challenges that expire after now, newest first.
	ActiveChallenges(ctx context.Context, now time.Time) ([]Pending, error)
	// ReissueCode replaces the verifier of a challenge that is still active and unexpired at now and resets its
	// attempts to 0, leaving its expiry alone. It returns false when the challenge is no longer active.
	ReissueCode(ctx context.Context, challengeID string, verifier []byte, now time.Time) (bool, error)
}

// Issued is a freshly issued code. Code is the only copy; nothing stores it.
type Issued struct {
	Code           string
	AccountID      string
	InstallationID string
	ChallengeID    string
	CreatedAt      time.Time
	ExpiresAt      time.Time
}

// Operator issues codes for challenges the phone already started. It is the manual half of the Delivery port.
type Operator struct {
	store OperatorStore
	key   []byte
	clock func() time.Time
}

func NewOperator(store OperatorStore, key []byte, clock func() time.Time) (*Operator, error) {
	if store == nil || clock == nil {
		return nil, errors.New("recovery: missing operator dependency")
	}
	if len(key) < MinKeyBytes {
		return nil, fmt.Errorf("recovery: key must be at least %d bytes", MinKeyBytes)
	}
	return &Operator{store: store, key: append([]byte(nil), key...), clock: clock}, nil
}

// Pending lists every active challenge, newest first.
func (o *Operator) Pending(ctx context.Context) ([]Pending, error) {
	return o.store.ActiveChallenges(ctx, o.clock().UTC())
}

// Issue gives one active challenge a fresh code, which replaces any code issued for it before and resets its
// attempts; the expiry stays as Start set it. An empty accountID or installationID matches any. The matching
// challenges must belong to exactly one account (else ErrSeveralAccountsPending) and one installation (else
// ErrSeveralInstallationsPending), so a code never goes to a device the operator did not mean. A start voids the
// installation's older challenges, so one installation has at most one; the newest is taken all the same.
func (o *Operator) Issue(ctx context.Context, accountID, installationID string) (Issued, error) {
	now := o.clock().UTC()
	pending, err := o.store.ActiveChallenges(ctx, now)
	if err != nil {
		return Issued{}, err
	}
	accountID, installationID = strings.TrimSpace(accountID), strings.TrimSpace(installationID)
	var matches []Pending
	accounts, installations := map[string]bool{}, map[string]bool{}
	for _, p := range pending {
		if (accountID == "" || p.AccountID == accountID) && (installationID == "" || p.InstallationID == installationID) {
			matches = append(matches, p)
			accounts[p.AccountID] = true
			installations[p.InstallationID] = true
		}
	}
	switch {
	case len(matches) == 0:
		return Issued{}, ErrNoPendingChallenge
	case len(accounts) > 1:
		return Issued{}, ErrSeveralAccountsPending
	case len(installations) > 1:
		return Issued{}, ErrSeveralInstallationsPending
	}
	target := matches[0]
	code, err := newCode(nil)
	if err != nil {
		return Issued{}, err
	}
	ok, err := o.store.ReissueCode(ctx, target.ChallengeID, codeVerifier(o.key, target.ChallengeID, code), now)
	if err != nil {
		return Issued{}, err
	}
	if !ok {
		// Consumed, voided, or expired since it was listed.
		return Issued{}, ErrNoPendingChallenge
	}
	return Issued{Code: code, AccountID: target.AccountID, InstallationID: target.InstallationID, ChallengeID: target.ChallengeID, CreatedAt: target.CreatedAt, ExpiresAt: target.ExpiresAt}, nil
}
