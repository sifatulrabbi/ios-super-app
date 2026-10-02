package recovery_test

import (
	"bytes"
	"context"
	"errors"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"github.com/sifatulrabbi/ios-super-app/internal/bootstrap"
	"github.com/sifatulrabbi/ios-super-app/internal/migrate"
	"github.com/sifatulrabbi/ios-super-app/internal/recovery"
	"github.com/sifatulrabbi/ios-super-app/internal/store/sqlite"
)

const (
	installA = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
	installB = "01ARZ3NDEKTSV4RRFFQ69G5FAW"
)

// tokenIsAccount treats the bearer token as the verified account ID, so tests can act as any account.
type tokenIsAccount struct{}

func (tokenIsAccount) Verify(_ context.Context, token string) (string, error) {
	if token == "" {
		return "", bootstrap.ErrUnauthorized
	}
	return token, nil
}

type recordingDelivery struct {
	mu    sync.Mutex
	calls [][2]string
	err   error
}

func (d *recordingDelivery) Deliver(_ context.Context, accountID, challengeID string) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.calls = append(d.calls, [2]string{accountID, challengeID})
	return d.err
}

type clock struct {
	mu  sync.Mutex
	now time.Time
}

func (c *clock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.now
}

func (c *clock) advance(d time.Duration) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.now = c.now.Add(d)
}

type world struct {
	db       *sqlite.DB
	clock    *clock
	service  *recovery.Service
	operator *recovery.Operator
	delivery *recordingDelivery
}

// newWorld binds user_one to installations A and B and user_two to installation B.
func newWorld(t *testing.T) *world {
	t.Helper()
	db, err := sqlite.Open(filepath.Join(t.TempDir(), "recovery.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = db.Close() })
	ctx := context.Background()
	if err := migrate.Apply(ctx, db.SQL()); err != nil {
		t.Fatal(err)
	}
	c := &clock{now: time.Unix(1800000000, 0).UTC()}
	for _, bind := range [][2]string{{"user_one", installA}, {"user_one", installB}, {"user_two", installB}} {
		input := bootstrap.Input{InstallationID: bind[1], Device: bootstrap.Device{Platform: "ios", Model: "iPhone", OSVersion: "26.0", AppVersion: "1.0.0", AppBuild: "1"}}
		if _, err := db.Bootstrap(ctx, bind[0], input, c.now); err != nil {
			t.Fatal(err)
		}
	}
	key := bytes.Repeat([]byte{0x5a}, 32)
	delivery := &recordingDelivery{}
	service, err := recovery.New(recovery.Config{Verifier: tokenIsAccount{}, Delivery: delivery, Store: db, Key: key, Clock: c.Now})
	if err != nil {
		t.Fatal(err)
	}
	operator, err := recovery.NewOperator(db, key, c.Now)
	if err != nil {
		t.Fatal(err)
	}
	return &world{db: db, clock: c, service: service, operator: operator, delivery: delivery}
}

func (w *world) start(t *testing.T, account, installation string) recovery.Started {
	t.Helper()
	started, err := w.service.Start(context.Background(), account, installation)
	if err != nil {
		t.Fatalf("start %s on %s: %v", account, installation, err)
	}
	return started
}

func (w *world) issue(t *testing.T, account string) recovery.Issued {
	t.Helper()
	issued, err := w.operator.Issue(context.Background(), account, "")
	if err != nil {
		t.Fatalf("issue for %q: %v", account, err)
	}
	return issued
}

func (w *world) verify(account, installation, challengeID, code string) error {
	return w.service.Verify(context.Background(), account, installation, challengeID, code)
}

func (w *world) row(t *testing.T, challengeID string) (verifier []byte, attempts int, expiresAtMs int64) {
	t.Helper()
	if err := w.db.SQL().QueryRow(`SELECT code_verifier, attempts, expires_at_ms FROM recovery_challenges WHERE challenge_id = ?`, challengeID).Scan(&verifier, &attempts, &expiresAtMs); err != nil {
		t.Fatal(err)
	}
	return verifier, attempts, expiresAtMs
}

func (w *world) rows(t *testing.T) int {
	t.Helper()
	var n int
	if err := w.db.SQL().QueryRow(`SELECT COUNT(*) FROM recovery_challenges`).Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}

func otherCode(code string) string {
	if code == "000000" {
		return "000001"
	}
	return "000000"
}

// Manual delivery: Start creates the pending challenge and nothing else. Its stored verifier matches no code, so
// the phone cannot get in before the operator issues one.
func TestStartRecordsAPendingChallengeThatNoCodeOpensUntilIssued(t *testing.T) {
	w := newWorld(t)
	service, err := recovery.New(recovery.Config{Verifier: tokenIsAccount{}, Delivery: recovery.ManualDelivery{}, Store: w.db, Key: bytes.Repeat([]byte{0x5a}, 32), Clock: w.clock.Now})
	if err != nil {
		t.Fatal(err)
	}
	started, err := service.Start(context.Background(), "user_one", installA)
	if err != nil {
		t.Fatal(err)
	}
	if !started.ExpiresAt.Equal(w.clock.Now().Add(recovery.ChallengeTTL)) {
		t.Fatalf("expires at %v", started.ExpiresAt)
	}
	pending, err := w.operator.Pending(context.Background())
	if err != nil || len(pending) != 1 {
		t.Fatalf("pending = %+v, %v", pending, err)
	}
	if p := pending[0]; p.ChallengeID != started.ChallengeID || p.AccountID != "user_one" || p.InstallationID != installA || p.Attempts != 0 || !p.ExpiresAt.Equal(started.ExpiresAt) {
		t.Fatalf("pending = %+v", p)
	}
	verifier, _, _ := w.row(t, started.ChallengeID)
	if len(verifier) != 32 {
		t.Fatalf("placeholder verifier is %d bytes", len(verifier))
	}
	for _, guess := range []string{"000000", "123456"} {
		if err := service.Verify(context.Background(), "user_one", installA, started.ChallengeID, guess); !errors.Is(err, recovery.ErrInvalidCode) {
			t.Fatalf("guess %s before issue: %v", guess, err)
		}
	}
}

func TestStartHandsTheChallengeToDeliveryAndVoidsItWhenDeliveryFails(t *testing.T) {
	w := newWorld(t)
	started := w.start(t, "user_one", installA)
	if len(w.delivery.calls) != 1 || w.delivery.calls[0] != [2]string{"user_one", started.ChallengeID} {
		t.Fatalf("delivery calls = %v", w.delivery.calls)
	}
	w.delivery.err = errors.New("provider down")
	if _, err := w.service.Start(context.Background(), "user_one", installB); err == nil {
		t.Fatal("start succeeded although delivery failed")
	}
	if _, err := w.operator.Issue(context.Background(), "user_one", ""); err != nil {
		t.Fatalf("the earlier challenge on A should still be pending: %v", err)
	}
	var voided int
	if err := w.db.SQL().QueryRow(`SELECT COUNT(*) FROM recovery_challenges WHERE installation_id = ? AND voided_at_ms IS NOT NULL`, installB).Scan(&voided); err != nil || voided != 1 {
		t.Fatalf("undelivered challenge voided %d times, %v", voided, err)
	}
}

// With challenges on two installations, the operator must name the installation; only that challenge changes.
func TestIssueReplacesOnlyTheChosenInstallationsChallengeAndResetsItsAttempts(t *testing.T) {
	w := newWorld(t)
	older := w.start(t, "user_one", installA)
	w.clock.advance(time.Minute)
	newer := w.start(t, "user_one", installB)
	for range 2 {
		if err := w.verify("user_one", installB, newer.ChallengeID, "000000"); !errors.Is(err, recovery.ErrInvalidCode) {
			t.Fatal(err)
		}
	}
	olderBefore, _, _ := w.row(t, older.ChallengeID)
	newerBefore, attempts, _ := w.row(t, newer.ChallengeID)
	if attempts != 2 {
		t.Fatalf("attempts before issue = %d", attempts)
	}
	for _, account := range []string{"", "user_one"} {
		if _, err := w.operator.Issue(context.Background(), account, ""); !errors.Is(err, recovery.ErrSeveralInstallationsPending) {
			t.Fatalf("account %q, no installation: %v", account, err)
		}
	}
	if after, _, _ := w.row(t, newer.ChallengeID); !bytes.Equal(newerBefore, after) {
		t.Fatal("a refused issue changed a challenge")
	}

	issued, err := w.operator.Issue(context.Background(), "user_one", installB)
	if err != nil {
		t.Fatal(err)
	}
	if issued.ChallengeID != newer.ChallengeID || issued.AccountID != "user_one" || issued.InstallationID != installB || !issued.CreatedAt.Equal(w.clock.Now()) || len(issued.Code) != 6 {
		t.Fatalf("issued = %+v", issued)
	}
	olderAfter, _, _ := w.row(t, older.ChallengeID)
	newerAfter, attempts, _ := w.row(t, newer.ChallengeID)
	if !bytes.Equal(olderBefore, olderAfter) {
		t.Fatal("issue touched an older challenge")
	}
	if bytes.Equal(newerBefore, newerAfter) || attempts != 0 {
		t.Fatalf("newest challenge: verifier replaced=%v attempts=%d", !bytes.Equal(newerBefore, newerAfter), attempts)
	}
	if err := w.verify("user_one", installA, older.ChallengeID, issued.Code); !errors.Is(err, recovery.ErrInvalidCode) {
		t.Fatalf("issued code opened the older challenge: %v", err)
	}
	if err := w.verify("user_one", installB, newer.ChallengeID, issued.Code); err != nil {
		t.Fatalf("issued code: %v", err)
	}
}

func TestIssueRefusesExpiredConsumedVoidedAndUnknownAndNeverCreatesRows(t *testing.T) {
	cases := map[string]func(t *testing.T, w *world){
		"unknown account": func(t *testing.T, w *world) { w.start(t, "user_two", installB) },
		"expired": func(t *testing.T, w *world) {
			w.start(t, "user_one", installA)
			w.clock.advance(recovery.ChallengeTTL)
		},
		"consumed": func(t *testing.T, w *world) {
			started := w.start(t, "user_one", installA)
			if err := w.verify("user_one", installA, started.ChallengeID, w.issue(t, "user_one").Code); err != nil {
				t.Fatal(err)
			}
		},
		"voided": func(t *testing.T, w *world) {
			w.delivery.err = errors.New("provider down")
			if _, err := w.service.Start(context.Background(), "user_one", installA); err == nil {
				t.Fatal("start succeeded")
			}
		},
	}
	for name, setup := range cases {
		t.Run(name, func(t *testing.T) {
			w := newWorld(t)
			setup(t, w)
			account := "user_one"
			if name == "unknown account" {
				account = "user_nobody"
			}
			rows := w.rows(t)
			if _, err := w.operator.Issue(context.Background(), account, ""); !errors.Is(err, recovery.ErrNoPendingChallenge) {
				t.Fatalf("err = %v", err)
			}
			if w.rows(t) != rows {
				t.Fatal("issue created a row")
			}
		})
	}
}

func TestIssueWithoutAnAccountNeedsExactlyOneAccountPending(t *testing.T) {
	w := newWorld(t)
	if _, err := w.operator.Issue(context.Background(), "", ""); !errors.Is(err, recovery.ErrNoPendingChallenge) {
		t.Fatalf("nothing pending: %v", err)
	}
	mine := w.start(t, "user_one", installA)
	if issued := w.issue(t, ""); issued.ChallengeID != mine.ChallengeID {
		t.Fatalf("issued %s, want %s", issued.ChallengeID, mine.ChallengeID)
	}
	w.start(t, "user_two", installB)
	verifier, _, _ := w.row(t, mine.ChallengeID)
	if _, err := w.operator.Issue(context.Background(), "", ""); !errors.Is(err, recovery.ErrSeveralAccountsPending) {
		t.Fatalf("two accounts pending: %v", err)
	}
	if after, _, _ := w.row(t, mine.ChallengeID); !bytes.Equal(verifier, after) {
		t.Fatal("a refused issue changed a challenge")
	}
	// An installation alone narrows it to one account.
	if issued, err := w.operator.Issue(context.Background(), "", installA); err != nil || issued.ChallengeID != mine.ChallengeID {
		t.Fatalf("by installation: %+v %v", issued, err)
	}
	// An account and an installation that do not go together match nothing.
	if _, err := w.operator.Issue(context.Background(), "user_two", installA); !errors.Is(err, recovery.ErrNoPendingChallenge) {
		t.Fatalf("mismatched pair: %v", err)
	}
}

// reissuingStore re-issues the challenge's code right after Verify read the old verifier, which is the
// interleaving a real race produces.
type reissuingStore struct {
	recovery.Store
	reissue func()
}

func (s reissuingStore) ReserveAttempt(ctx context.Context, challengeID, accountID, installationID string, now time.Time, maxAttempts int) ([]byte, int, error) {
	verifier, attempts, err := s.Store.ReserveAttempt(ctx, challengeID, accountID, installationID, now, maxAttempts)
	s.reissue()
	return verifier, attempts, err
}

func TestAVerifyInFlightDuringAReissueFailsCleanly(t *testing.T) {
	for name, useOldCode := range map[string]bool{"with the old code": true, "with the new code": false} {
		t.Run(name, func(t *testing.T) {
			w := newWorld(t)
			started := w.start(t, "user_one", installA)
			oldCode := w.issue(t, "user_one").Code
			var newCode string
			store := reissuingStore{Store: w.db, reissue: func() {
				for newCode == "" || newCode == oldCode {
					newCode = w.issue(t, "user_one").Code
				}
			}}
			racing, err := recovery.New(recovery.Config{Verifier: tokenIsAccount{}, Delivery: recovery.ManualDelivery{}, Store: store, Key: bytes.Repeat([]byte{0x5a}, 32), Clock: w.clock.Now})
			if err != nil {
				t.Fatal(err)
			}
			// The old code matches the verifier read before the re-issue, but consuming checks the verifier again,
			// so it loses. The new code does not exist yet when the request is sent; any other code stands in for a
			// guess and is compared against the old verifier.
			presented, want := oldCode, recovery.ErrNoChallenge
			if !useOldCode {
				presented, want = otherCode(oldCode), recovery.ErrInvalidCode
			}
			if err := racing.Verify(context.Background(), "user_one", installA, started.ChallengeID, presented); !errors.Is(err, want) {
				t.Fatalf("verify = %v, want %v", err, want)
			}
			// The re-issued code still works: the race neither consumed nor broke the challenge.
			if err := w.verify("user_one", installA, started.ChallengeID, newCode); err != nil {
				t.Fatalf("new code after the race: %v", err)
			}
		})
	}
}

func TestACodeIssuedForOneAccountNeverOpensAnothersChallenge(t *testing.T) {
	w := newWorld(t)
	mine := w.start(t, "user_one", installA)
	theirs := w.start(t, "user_two", installB)
	code := w.issue(t, "user_one").Code
	if err := w.verify("user_two", installB, theirs.ChallengeID, code); !errors.Is(err, recovery.ErrInvalidCode) {
		t.Fatalf("A's code on B's challenge: %v", err)
	}
	if err := w.verify("user_two", installB, mine.ChallengeID, code); !errors.Is(err, recovery.ErrNoChallenge) {
		t.Fatalf("B presenting A's challenge: %v", err)
	}
	if err := w.verify("user_one", installA, mine.ChallengeID, code); err != nil {
		t.Fatalf("owner: %v", err)
	}
}

func TestAnIssuedCodeVerifiesOnce(t *testing.T) {
	w := newWorld(t)
	started := w.start(t, "user_one", installA)
	code := w.issue(t, "user_one").Code
	if err := w.verify("user_one", installA, started.ChallengeID, code); err != nil {
		t.Fatal(err)
	}
	if err := w.verify("user_one", installA, started.ChallengeID, code); !errors.Is(err, recovery.ErrNoChallenge) {
		t.Fatalf("second verify: %v", err)
	}
}

func TestACodeIssuedBeforeANewStartIsVoid(t *testing.T) {
	w := newWorld(t)
	first := w.start(t, "user_one", installA)
	code := w.issue(t, "user_one").Code
	second := w.start(t, "user_one", installA)
	if err := w.verify("user_one", installA, first.ChallengeID, code); !errors.Is(err, recovery.ErrNoChallenge) {
		t.Fatalf("replaced challenge: %v", err)
	}
	if err := w.verify("user_one", installA, second.ChallengeID, code); !errors.Is(err, recovery.ErrInvalidCode) {
		t.Fatalf("old code on the new challenge: %v", err)
	}
}

func TestFiveWrongGuessesAfterAReissueExhaustTheChallenge(t *testing.T) {
	w := newWorld(t)
	started := w.start(t, "user_one", installA)
	guess := func() error { return w.verify("user_one", installA, started.ChallengeID, "000000") }
	for range 4 {
		_ = guess()
	}
	if err := guess(); !errors.Is(err, recovery.ErrAttemptsExhausted) {
		t.Fatalf("fifth guess before issue: %v", err)
	}
	code := w.issue(t, "user_one").Code
	wrong := func() error { return w.verify("user_one", installA, started.ChallengeID, otherCode(code)) }
	for range 4 {
		if err := wrong(); !errors.Is(err, recovery.ErrInvalidCode) {
			t.Fatal(err)
		}
	}
	if err := wrong(); !errors.Is(err, recovery.ErrAttemptsExhausted) {
		t.Fatalf("fifth wrong guess after issue: %v", err)
	}
	if err := w.verify("user_one", installA, started.ChallengeID, code); !errors.Is(err, recovery.ErrAttemptsExhausted) {
		t.Fatalf("right code after exhaustion: %v", err)
	}
}

func TestASecondIssueInvalidatesTheFirstCode(t *testing.T) {
	w := newWorld(t)
	started := w.start(t, "user_one", installA)
	first := w.issue(t, "user_one").Code
	second := w.issue(t, "user_one").Code
	for second == first {
		second = w.issue(t, "user_one").Code
	}
	if err := w.verify("user_one", installA, started.ChallengeID, first); !errors.Is(err, recovery.ErrInvalidCode) {
		t.Fatalf("first code after a re-issue: %v", err)
	}
	if err := w.verify("user_one", installA, started.ChallengeID, second); err != nil {
		t.Fatalf("second code: %v", err)
	}
}

func TestIssueDoesNotExtendTheExpiry(t *testing.T) {
	w := newWorld(t)
	started := w.start(t, "user_one", installA)
	w.clock.advance(recovery.ChallengeTTL - time.Minute)
	issued := w.issue(t, "user_one")
	if !issued.ExpiresAt.Equal(started.ExpiresAt) {
		t.Fatalf("issued expiry %v, want %v", issued.ExpiresAt, started.ExpiresAt)
	}
	if _, _, expiresAt := w.row(t, started.ChallengeID); expiresAt != started.ExpiresAt.UnixMilli() {
		t.Fatal("stored expiry changed")
	}
	w.clock.advance(time.Minute)
	if err := w.verify("user_one", installA, started.ChallengeID, issued.Code); !errors.Is(err, recovery.ErrExpired) {
		t.Fatalf("verify at the original expiry: %v", err)
	}
}
