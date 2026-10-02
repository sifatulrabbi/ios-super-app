package sqlite_test

import (
	"context"
	"errors"
	"path/filepath"
	"strconv"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sifatulrabbi/ios-super-app/internal/bootstrap"
	"github.com/sifatulrabbi/ios-super-app/internal/migrate"
	"github.com/sifatulrabbi/ios-super-app/internal/recovery"
	"github.com/sifatulrabbi/ios-super-app/internal/store/sqlite"
)

const installation = "01ARZ3NDEKTSV4RRFFQ69G5FAV"

// twoHandles opens the same database file twice. Each handle has its own connection, so statements
// from the two really race, unlike requests sharing one handle's single-connection pool.
func twoHandles(t *testing.T) (*sqlite.DB, *sqlite.DB, time.Time) {
	t.Helper()
	path := filepath.Join(t.TempDir(), "race.sqlite")
	first, err := sqlite.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = first.Close() })
	ctx := context.Background()
	if err := migrate.Apply(ctx, first.SQL()); err != nil {
		t.Fatal(err)
	}
	now := time.Unix(1800000000, 0).UTC()
	input := bootstrap.Input{InstallationID: installation, Device: bootstrap.Device{Platform: "ios", Model: "iPhone", OSVersion: "26.0", AppVersion: "1.0.0", AppBuild: "1"}}
	if _, err := first.Bootstrap(ctx, "user_one", input, now); err != nil {
		t.Fatal(err)
	}
	second, err := sqlite.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = second.Close() })
	return first, second, now
}

func challenge(id string, now time.Time) recovery.Challenge {
	return recovery.Challenge{ID: id, AccountID: "user_one", InstallationID: installation, CodeVerifier: make([]byte, 32), CreatedAt: now, ExpiresAt: now.Add(recovery.ChallengeTTL)}
}

func race(n int, handles [2]*sqlite.DB, call func(i int, db *sqlite.DB)) {
	var start, wg sync.WaitGroup
	start.Add(1)
	for i := range n {
		wg.Go(func() {
			start.Wait()
			call(i, handles[i%2])
		})
	}
	start.Done()
	wg.Wait()
}

func TestReserveAttemptNeverExceedsTheLimitAcrossConnections(t *testing.T) {
	first, second, now := twoHandles(t)
	ctx := context.Background()
	if created, _, err := first.CreateChallenge(ctx, challenge("01ARZ3NDEKTSV4RRFFQ69G5FB0", now), recovery.StartLimits); err != nil || !created {
		t.Fatalf("create: %v %v", created, err)
	}
	var reserved, exhausted atomic.Int64
	race(30, [2]*sqlite.DB{first, second}, func(_ int, db *sqlite.DB) {
		_, _, err := db.ReserveAttempt(ctx, "01ARZ3NDEKTSV4RRFFQ69G5FB0", "user_one", installation, now, recovery.MaxAttempts)
		switch {
		case err == nil:
			reserved.Add(1)
		case errors.Is(err, recovery.ErrAttemptsExhausted):
			exhausted.Add(1)
		default:
			t.Errorf("unexpected error: %v", err)
		}
	})
	if reserved.Load() != recovery.MaxAttempts || exhausted.Load() != 30-recovery.MaxAttempts {
		t.Fatalf("reserved=%d exhausted=%d", reserved.Load(), exhausted.Load())
	}
}

func TestCreateChallengeEnforcesTheHourlyLimitAcrossConnections(t *testing.T) {
	first, second, now := twoHandles(t)
	ctx := context.Background()
	ids := []string{"01ARZ3NDEKTSV4RRFFQ69G5FB0", "01ARZ3NDEKTSV4RRFFQ69G5FB1", "01ARZ3NDEKTSV4RRFFQ69G5FB2", "01ARZ3NDEKTSV4RRFFQ69G5FB3", "01ARZ3NDEKTSV4RRFFQ69G5FB4", "01ARZ3NDEKTSV4RRFFQ69G5FB5", "01ARZ3NDEKTSV4RRFFQ69G5FB6", "01ARZ3NDEKTSV4RRFFQ69G5FB7"}
	var created atomic.Int64
	race(len(ids), [2]*sqlite.DB{first, second}, func(i int, db *sqlite.DB) {
		ok, _, err := db.CreateChallenge(ctx, challenge(ids[i], now), recovery.StartLimits)
		if err != nil {
			t.Errorf("create: %v", err)
		}
		if ok {
			created.Add(1)
		}
	})
	if created.Load() != 3 {
		t.Fatalf("created %d challenges, want 3", created.Load())
	}
	var active int
	if err := first.SQL().QueryRow(`SELECT COUNT(*) FROM recovery_challenges WHERE voided_at_ms IS NULL AND consumed_at_ms IS NULL`).Scan(&active); err != nil {
		t.Fatal(err)
	}
	if active != 1 {
		t.Fatalf("%d active challenges for one installation, want 1", active)
	}
}

// The daily cap is checked in the same INSERT as the hourly one, so racing starts spread over a day
// cannot pass it either.
func TestCreateChallengeEnforcesTheDailyCapAcrossConnections(t *testing.T) {
	first, second, now := twoHandles(t)
	ctx := context.Background()
	ids := []string{"01ARZ3NDEKTSV4RRFFQ69G5FB0", "01ARZ3NDEKTSV4RRFFQ69G5FB1", "01ARZ3NDEKTSV4RRFFQ69G5FB2", "01ARZ3NDEKTSV4RRFFQ69G5FB3", "01ARZ3NDEKTSV4RRFFQ69G5FB4"}
	for i, id := range ids {
		if created, _, err := first.CreateChallenge(ctx, challenge(id, now.Add(time.Duration(i)*2*time.Hour)), recovery.StartLimits); err != nil || !created {
			t.Fatalf("seed %d: %v %v", i, created, err)
		}
	}
	later := now.Add(12 * time.Hour)
	racers := []string{"01ARZ3NDEKTSV4RRFFQ69G5FC0", "01ARZ3NDEKTSV4RRFFQ69G5FC1", "01ARZ3NDEKTSV4RRFFQ69G5FC2", "01ARZ3NDEKTSV4RRFFQ69G5FC3"}
	var created atomic.Int64
	var retryAt sync.Map
	race(len(racers), [2]*sqlite.DB{first, second}, func(i int, db *sqlite.DB) {
		ok, retry, err := db.CreateChallenge(ctx, challenge(racers[i], later), recovery.StartLimits)
		if err != nil {
			t.Errorf("create: %v", err)
		}
		if ok {
			created.Add(1)
		} else {
			retryAt.Store(retry, true)
		}
	})
	if created.Load() != 1 {
		t.Fatalf("created %d past the daily cap, want 1", created.Load())
	}
	retryAt.Range(func(key, _ any) bool {
		if !key.(time.Time).Equal(now.Add(24 * time.Hour)) {
			t.Errorf("retry at %v, want %v", key, now.Add(24*time.Hour))
		}
		return true
	})
}

// A challenge voided after its attempt was reserved (a newer start, a failed send) cannot be consumed.
func TestConsumeRefusesAChallengeVoidedAfterTheAttemptWasReserved(t *testing.T) {
	db, _, now := twoHandles(t)
	ctx := context.Background()
	if created, _, err := db.CreateChallenge(ctx, challenge("01ARZ3NDEKTSV4RRFFQ69G5FB0", now), recovery.StartLimits); err != nil || !created {
		t.Fatalf("create: %v %v", created, err)
	}
	if _, _, err := db.ReserveAttempt(ctx, "01ARZ3NDEKTSV4RRFFQ69G5FB0", "user_one", installation, now, recovery.MaxAttempts); err != nil {
		t.Fatal(err)
	}
	if err := db.VoidChallenge(ctx, "01ARZ3NDEKTSV4RRFFQ69G5FB0", now); err != nil {
		t.Fatal(err)
	}
	if ok, err := db.Consume(ctx, "01ARZ3NDEKTSV4RRFFQ69G5FB0", make([]byte, 32), now); err != nil || ok {
		t.Fatalf("consumed a voided challenge: %v %v", ok, err)
	}
}

func TestDeleteChallengesBeforeIsBoundedAndKeepsRecentOnes(t *testing.T) {
	db, _, now := twoHandles(t)
	ctx := context.Background()
	insert := func(id string, at time.Time) {
		t.Helper()
		if _, err := db.SQL().ExecContext(ctx, `INSERT INTO recovery_challenges (challenge_id, workos_user_id, installation_id, code_verifier, attempts, created_at_ms, expires_at_ms) VALUES (?, 'user_one', ?, x'00', 0, ?, ?)`, id, installation, at.UnixMilli(), at.Add(recovery.ChallengeTTL).UnixMilli()); err != nil {
			t.Fatal(err)
		}
	}
	cutoff := now.Add(-recovery.Retention)
	for i := range 150 {
		insert("old-"+strconv.Itoa(i), cutoff.Add(-time.Duration(i+1)*time.Minute))
	}
	insert("at-cutoff", cutoff)
	insert("recent", now)
	deleted, err := db.DeleteChallengesBefore(ctx, cutoff, 100)
	if err != nil || deleted != 100 {
		t.Fatalf("deleted %d, %v", deleted, err)
	}
	var old, kept int
	if err := db.SQL().QueryRow(`SELECT COUNT(*) FROM recovery_challenges WHERE challenge_id LIKE 'old-%'`).Scan(&old); err != nil {
		t.Fatal(err)
	}
	if err := db.SQL().QueryRow(`SELECT COUNT(*) FROM recovery_challenges WHERE challenge_id IN ('at-cutoff', 'recent')`).Scan(&kept); err != nil {
		t.Fatal(err)
	}
	if old != 50 || kept != 2 {
		t.Fatalf("old=%d kept=%d", old, kept)
	}
}

// Regression: two starts in one millisecond got ULIDs out of insertion order, so ordering by challenge_id picked
// the older one as "newest". Insertion order breaks the tie.
func TestActiveChallengesListsSameMillisecondStartsInInsertionOrder(t *testing.T) {
	db, _, now := twoHandles(t)
	ctx := context.Background()
	const otherInstallation = "01ARZ3NDEKTSV4RRFFQ69G5FAW"
	input := bootstrap.Input{InstallationID: otherInstallation, Device: bootstrap.Device{Platform: "ios", Model: "iPhone", OSVersion: "26.0", AppVersion: "1.0.0", AppBuild: "1"}}
	if _, err := db.Bootstrap(ctx, "user_one", input, now); err != nil {
		t.Fatal(err)
	}
	first := challenge("01ARZ3NDEKTSV4RRFFQ69G5FB9", now)
	second := challenge("01ARZ3NDEKTSV4RRFFQ69G5FB1", now)
	second.InstallationID = otherInstallation
	for _, c := range []recovery.Challenge{first, second} {
		if created, _, err := db.CreateChallenge(ctx, c, recovery.StartLimits); err != nil || !created {
			t.Fatalf("create %s: %v %v", c.ID, created, err)
		}
	}
	pending, err := db.ActiveChallenges(ctx, now)
	if err != nil || len(pending) != 2 {
		t.Fatalf("pending = %+v, %v", pending, err)
	}
	if pending[0].ChallengeID != second.ID || pending[1].ChallengeID != first.ID {
		t.Fatalf("order = %s, %s", pending[0].ChallengeID, pending[1].ChallengeID)
	}
}

func TestReissueCodeLeavesInactiveChallengesAlone(t *testing.T) {
	db, _, now := twoHandles(t)
	ctx := context.Background()
	c := challenge("01ARZ3NDEKTSV4RRFFQ69G5FB0", now)
	if created, _, err := db.CreateChallenge(ctx, c, recovery.StartLimits); err != nil || !created {
		t.Fatalf("create: %v %v", created, err)
	}
	if ok, err := db.ReissueCode(ctx, c.ID, []byte("new"), c.ExpiresAt); err != nil || ok {
		t.Fatalf("reissued at expiry: %v %v", ok, err)
	}
	if err := db.VoidChallenge(ctx, c.ID, now); err != nil {
		t.Fatal(err)
	}
	if ok, err := db.ReissueCode(ctx, c.ID, []byte("new"), now); err != nil || ok {
		t.Fatalf("reissued a voided challenge: %v %v", ok, err)
	}
	if ok, err := db.ReissueCode(ctx, "01ARZ3NDEKTSV4RRFFQ69G5FBZ", []byte("new"), now); err != nil || ok {
		t.Fatalf("reissued an unknown challenge: %v %v", ok, err)
	}

	consumed := challenge("01ARZ3NDEKTSV4RRFFQ69G5FB1", now)
	if created, _, err := db.CreateChallenge(ctx, consumed, recovery.StartLimits); err != nil || !created {
		t.Fatalf("create: %v %v", created, err)
	}
	if ok, err := db.Consume(ctx, consumed.ID, consumed.CodeVerifier, now); err != nil || !ok {
		t.Fatalf("consume: %v %v", ok, err)
	}
	if ok, err := db.ReissueCode(ctx, consumed.ID, []byte("new"), now); err != nil || ok {
		t.Fatalf("reissued a consumed challenge: %v %v", ok, err)
	}
	var verifier []byte
	var attempts int
	if err := db.SQL().QueryRow(`SELECT code_verifier, attempts FROM recovery_challenges WHERE challenge_id = ?`, consumed.ID).Scan(&verifier, &attempts); err != nil || string(verifier) == "new" {
		t.Fatalf("consumed challenge's verifier changed: %v", err)
	}
}

// Consume compares the verifier inside its UPDATE, so a re-issue between reading and consuming wins.
func TestConsumeRefusesAChallengeWhoseCodeWasReissuedMeanwhile(t *testing.T) {
	db, _, now := twoHandles(t)
	ctx := context.Background()
	c := challenge("01ARZ3NDEKTSV4RRFFQ69G5FB0", now)
	if created, _, err := db.CreateChallenge(ctx, c, recovery.StartLimits); err != nil || !created {
		t.Fatalf("create: %v %v", created, err)
	}
	read, _, err := db.ReserveAttempt(ctx, c.ID, "user_one", installation, now, recovery.MaxAttempts)
	if err != nil {
		t.Fatal(err)
	}
	if ok, err := db.ReissueCode(ctx, c.ID, []byte("reissued"), now); err != nil || !ok {
		t.Fatalf("reissue: %v %v", ok, err)
	}
	if ok, err := db.Consume(ctx, c.ID, read, now); err != nil || ok {
		t.Fatalf("consumed with a replaced verifier: %v %v", ok, err)
	}
	if ok, err := db.Consume(ctx, c.ID, []byte("reissued"), now); err != nil || !ok {
		t.Fatalf("consume with the current verifier: %v %v", ok, err)
	}
}

func TestConsumeSucceedsOnceAcrossConnections(t *testing.T) {
	first, second, now := twoHandles(t)
	ctx := context.Background()
	if created, _, err := first.CreateChallenge(ctx, challenge("01ARZ3NDEKTSV4RRFFQ69G5FB0", now), recovery.StartLimits); err != nil || !created {
		t.Fatalf("create: %v %v", created, err)
	}
	var consumed atomic.Int64
	race(10, [2]*sqlite.DB{first, second}, func(_ int, db *sqlite.DB) {
		ok, err := db.Consume(ctx, "01ARZ3NDEKTSV4RRFFQ69G5FB0", make([]byte, 32), now)
		if err != nil {
			t.Errorf("consume: %v", err)
		}
		if ok {
			consumed.Add(1)
		}
	})
	if consumed.Load() != 1 {
		t.Fatalf("consumed %d times", consumed.Load())
	}
}
