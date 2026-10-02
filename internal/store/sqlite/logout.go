package sqlite

import (
	"context"
	"time"

	"github.com/sifatulrabbi/ios-super-app/internal/logout"
)

var _ logout.Store = (*DB)(nil)

// MarkSignedOut keeps the first stamp, so a repeated logout changes nothing. SQLite counts every row the WHERE matched,
// changed or not, so a repeat still reports the installation as found.
//
// signed_out_at is a best-effort diagnostic that nothing decides from (see migration 003): a revoked session's
// still-valid access token can bootstrap afterwards and clear it, and bootstrap must stay the way to sign in again.
func (d *DB) MarkSignedOut(ctx context.Context, accountID, installationID string, at time.Time) (bool, error) {
	result, err := d.sql.ExecContext(ctx, `UPDATE installations SET signed_out_at = COALESCE(signed_out_at, ?) WHERE workos_user_id = ? AND installation_id = ?`, at.Format(time.RFC3339Nano), accountID, installationID)
	if err != nil {
		return false, err
	}
	n, err := result.RowsAffected()
	return n == 1, err
}
