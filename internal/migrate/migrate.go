package migrate

import (
	"context"
	"database/sql"
	"embed"
	"errors"
	"fmt"
	"io/fs"
	"sort"
	"strings"
)

// Migrations must stay additive: CREATE TABLE, CREATE INDEX, CREATE UNIQUE INDEX on a table the same migration
// creates, or ALTER TABLE ... ADD COLUMN that is nullable or has a DEFAULT; comments start their own line. `make rollback` runs the previous build on a database newer migrations already
// changed, which is safe only under this rule; TestEveryMigrationIsAdditive enforces it (sql/README.md).
//
//go:embed sql/*.sql
var migrations embed.FS

// Apply is called only by the explicit migrate command or tests, never by API startup.
func Apply(ctx context.Context, db *sql.DB) error {
	if _, err := db.ExecContext(ctx, `CREATE TABLE IF NOT EXISTS schema_migrations (version TEXT PRIMARY KEY)`); err != nil {
		return err
	}
	names, err := fs.Glob(migrations, "sql/*.sql")
	if err != nil {
		return err
	}
	sort.Strings(names)
	for _, name := range names {
		version := strings.TrimPrefix(name, "sql/")
		var exists string
		err := db.QueryRowContext(ctx, `SELECT version FROM schema_migrations WHERE version=?`, version).Scan(&exists)
		if err == nil {
			continue
		}
		if err != sql.ErrNoRows {
			return err
		}
		script, err := migrations.ReadFile(name)
		if err != nil {
			return err
		}
		tx, err := db.BeginTx(ctx, nil)
		if err != nil {
			return err
		}
		if _, err = tx.ExecContext(ctx, string(script)); err == nil {
			_, err = tx.ExecContext(ctx, `INSERT INTO schema_migrations(version) VALUES(?)`, version)
		}
		if err != nil {
			_ = tx.Rollback()
			return fmt.Errorf("migration %s: %w", version, err)
		}
		if err = tx.Commit(); err != nil {
			return fmt.Errorf("migration %s: %w", version, err)
		}
	}
	return nil
}

func Check(ctx context.Context, db *sql.DB) error {
	names, err := fs.Glob(migrations, "sql/*.sql")
	if err != nil {
		return err
	}
	for _, name := range names {
		version := strings.TrimPrefix(name, "sql/")
		var count int
		if err := db.QueryRowContext(ctx, `SELECT COUNT(*) FROM schema_migrations WHERE version=?`, version).Scan(&count); err != nil {
			return err
		}
		if count != 1 {
			return fmt.Errorf("migration %s is missing", version)
		}
	}
	var tables int
	if err := db.QueryRowContext(ctx, `SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN ('accounts','installations','recovery_challenges')`).Scan(&tables); err != nil {
		return err
	}
	if tables != 3 {
		return errors.New("required tables are missing")
	}
	return db.PingContext(ctx)
}
