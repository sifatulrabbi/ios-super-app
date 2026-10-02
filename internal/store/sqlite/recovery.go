package sqlite

import (
	"context"
	"database/sql"
	"errors"
	"time"

	"github.com/sifatulrabbi/ios-super-app/internal/recovery"
)

var (
	_ recovery.Store         = (*DB)(nil)
	_ recovery.OperatorStore = (*DB)(nil)
)

// ActiveChallenges breaks a same-millisecond tie by rowid, the insertion order: ULIDs from one millisecond are
// not reliably ordered.
func (d *DB) ActiveChallenges(ctx context.Context, now time.Time) ([]recovery.Pending, error) {
	rows, err := d.sql.QueryContext(ctx, `SELECT challenge_id, workos_user_id, installation_id, attempts, created_at_ms, expires_at_ms
		FROM recovery_challenges WHERE consumed_at_ms IS NULL AND voided_at_ms IS NULL AND expires_at_ms > ?
		ORDER BY created_at_ms DESC, rowid DESC`, now.UnixMilli())
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var pending []recovery.Pending
	for rows.Next() {
		var p recovery.Pending
		var createdAt, expiresAt int64
		if err := rows.Scan(&p.ChallengeID, &p.AccountID, &p.InstallationID, &p.Attempts, &createdAt, &expiresAt); err != nil {
			return nil, err
		}
		p.CreatedAt, p.ExpiresAt = time.UnixMilli(createdAt).UTC(), time.UnixMilli(expiresAt).UTC()
		pending = append(pending, p)
	}
	return pending, rows.Err()
}

// ReissueCode checks the challenge is still active in the same UPDATE that replaces its verifier, so a challenge
// consumed, voided, or expired after it was listed is left alone.
func (d *DB) ReissueCode(ctx context.Context, challengeID string, verifier []byte, now time.Time) (bool, error) {
	result, err := d.sql.ExecContext(ctx, `UPDATE recovery_challenges SET code_verifier = ?, attempts = 0
		WHERE challenge_id = ? AND consumed_at_ms IS NULL AND voided_at_ms IS NULL AND expires_at_ms > ?`,
		verifier, challengeID, now.UnixMilli())
	if err != nil {
		return false, err
	}
	n, err := result.RowsAffected()
	return n == 1, err
}

func (d *DB) InstallationBound(ctx context.Context, accountID, installationID string) (bool, error) {
	var n int
	err := d.sql.QueryRowContext(ctx, `SELECT COUNT(*) FROM installations WHERE workos_user_id = ? AND installation_id = ?`, accountID, installationID).Scan(&n)
	return n == 1, err
}

// CreateChallenge checks every start limit inside the INSERT itself: SQLite takes the write lock before
// the statement reads the counts, so concurrent starts cannot both pass a full window.
func (d *DB) CreateChallenge(ctx context.Context, c recovery.Challenge, limits []recovery.Limit) (bool, time.Time, error) {
	if len(limits) == 0 {
		return false, time.Time{}, errors.New("sqlite: no start limits")
	}
	tx, err := d.sql.BeginTx(ctx, nil)
	if err != nil {
		return false, time.Time{}, err
	}
	defer func() { _ = tx.Rollback() }()
	query := `INSERT INTO recovery_challenges (challenge_id, workos_user_id, installation_id, code_verifier, attempts, created_at_ms, expires_at_ms)
		SELECT ?, ?, ?, ?, 0, ?, ? WHERE 1`
	args := []any{c.ID, c.AccountID, c.InstallationID, c.CodeVerifier, c.CreatedAt.UnixMilli(), c.ExpiresAt.UnixMilli()}
	for _, limit := range limits {
		query += ` AND (SELECT COUNT(*) FROM recovery_challenges WHERE workos_user_id = ? AND created_at_ms > ?) < ?`
		args = append(args, c.AccountID, c.CreatedAt.Add(-limit.Window).UnixMilli(), limit.Max)
	}
	result, err := tx.ExecContext(ctx, query, args...)
	if err != nil {
		return false, time.Time{}, err
	}
	inserted, err := result.RowsAffected()
	if err != nil {
		return false, time.Time{}, err
	}
	if inserted == 0 {
		// A full window frees up when its oldest start ages out; a start must wait for the latest of those.
		var retryAt time.Time
		for _, limit := range limits {
			windowStart := c.CreatedAt.Add(-limit.Window).UnixMilli()
			var count int
			var oldest sql.NullInt64
			if err := tx.QueryRowContext(ctx, `SELECT COUNT(*), MIN(created_at_ms) FROM recovery_challenges WHERE workos_user_id = ? AND created_at_ms > ?`, c.AccountID, windowStart).Scan(&count, &oldest); err != nil {
				return false, time.Time{}, err
			}
			if count >= limit.Max && oldest.Valid {
				if at := time.UnixMilli(oldest.Int64).Add(limit.Window).UTC(); at.After(retryAt) {
					retryAt = at
				}
			}
		}
		return false, retryAt, nil
	}
	if _, err := tx.ExecContext(ctx, `UPDATE recovery_challenges SET voided_at_ms = ?
		WHERE workos_user_id = ? AND installation_id = ? AND challenge_id <> ? AND consumed_at_ms IS NULL AND voided_at_ms IS NULL`,
		c.CreatedAt.UnixMilli(), c.AccountID, c.InstallationID, c.ID); err != nil {
		return false, time.Time{}, err
	}
	return true, time.Time{}, tx.Commit()
}

// DeleteChallengesBefore removes at most max rows per call, so a large backlog never turns one start
// into a long write lock.
func (d *DB) DeleteChallengesBefore(ctx context.Context, cutoff time.Time, max int) (int64, error) {
	result, err := d.sql.ExecContext(ctx, `DELETE FROM recovery_challenges WHERE challenge_id IN
		(SELECT challenge_id FROM recovery_challenges WHERE created_at_ms < ? ORDER BY created_at_ms LIMIT ?)`, cutoff.UnixMilli(), max)
	if err != nil {
		return 0, err
	}
	return result.RowsAffected()
}

func (d *DB) VoidChallenge(ctx context.Context, challengeID string, now time.Time) error {
	_, err := d.sql.ExecContext(ctx, `UPDATE recovery_challenges SET voided_at_ms = ? WHERE challenge_id = ? AND voided_at_ms IS NULL`, now.UnixMilli(), challengeID)
	return err
}

// ReserveAttempt spends the attempt and reads the verifier in one UPDATE ... RETURNING, so the
// attempts < max check and the increment cannot interleave with another request.
func (d *DB) ReserveAttempt(ctx context.Context, challengeID, accountID, installationID string, now time.Time, maxAttempts int) ([]byte, int, error) {
	var verifier []byte
	var attempts int
	err := d.sql.QueryRowContext(ctx, `UPDATE recovery_challenges SET attempts = attempts + 1
		WHERE challenge_id = ? AND workos_user_id = ? AND installation_id = ?
		  AND consumed_at_ms IS NULL AND voided_at_ms IS NULL AND attempts < ? AND expires_at_ms > ?
		RETURNING code_verifier, attempts`,
		challengeID, accountID, installationID, maxAttempts, now.UnixMilli()).Scan(&verifier, &attempts)
	if err == nil {
		return verifier, attempts, nil
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return nil, 0, err
	}
	// Nothing was spent; this read only explains why.
	var expiresAt int64
	var inactive bool
	err = d.sql.QueryRowContext(ctx, `SELECT attempts, expires_at_ms, consumed_at_ms IS NOT NULL OR voided_at_ms IS NOT NULL
		FROM recovery_challenges WHERE challenge_id = ? AND workos_user_id = ? AND installation_id = ?`,
		challengeID, accountID, installationID).Scan(&attempts, &expiresAt, &inactive)
	switch {
	case errors.Is(err, sql.ErrNoRows):
		return nil, 0, recovery.ErrNoChallenge
	case err != nil:
		return nil, 0, err
	case inactive:
		return nil, 0, recovery.ErrNoChallenge
	case attempts >= maxAttempts:
		return nil, 0, recovery.ErrAttemptsExhausted
	case expiresAt <= now.UnixMilli():
		return nil, 0, recovery.ErrExpired
	default:
		// The challenge changed between the two statements; report it as gone rather than retrying.
		return nil, 0, recovery.ErrNoChallenge
	}
}

func (d *DB) Consume(ctx context.Context, challengeID string, verifier []byte, now time.Time) (bool, error) {
	result, err := d.sql.ExecContext(ctx, `UPDATE recovery_challenges SET consumed_at_ms = ?
		WHERE challenge_id = ? AND code_verifier = ? AND consumed_at_ms IS NULL AND voided_at_ms IS NULL AND expires_at_ms > ?`,
		now.UnixMilli(), challengeID, verifier, now.UnixMilli())
	if err != nil {
		return false, err
	}
	n, err := result.RowsAffected()
	return n == 1, err
}
