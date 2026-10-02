package migrate_test

import (
	"context"
	"path/filepath"
	"testing"

	"github.com/sifatulrabbi/ios-super-app/internal/migrate"
	"github.com/sifatulrabbi/ios-super-app/internal/store/sqlite"
)

func TestMigrationsAreExplicitAndRepeatable(t *testing.T) {
	db, err := sqlite.Open(filepath.Join(t.TempDir(), "fresh.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	ctx := context.Background()
	if err := migrate.Check(ctx, db.SQL()); err == nil {
		t.Fatal("fresh database reported ready without migration")
	}
	for range 2 {
		if err := migrate.Apply(ctx, db.SQL()); err != nil {
			t.Fatal(err)
		}
	}
	if err := migrate.Check(ctx, db.SQL()); err != nil {
		t.Fatal(err)
	}
	var count int
	if err := db.SQL().QueryRow(`SELECT COUNT(*) FROM schema_migrations`).Scan(&count); err != nil {
		t.Fatal(err)
	}
	if count != 3 {
		t.Fatalf("want three migration records, got %d", count)
	}
}

func TestReadinessRejectsMissingRecoveryTable(t *testing.T) {
	db, err := sqlite.Open(filepath.Join(t.TempDir(), "damaged.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	ctx := context.Background()
	if err := migrate.Apply(ctx, db.SQL()); err != nil {
		t.Fatal(err)
	}
	if _, err := db.SQL().ExecContext(ctx, "DROP TABLE recovery_challenges"); err != nil {
		t.Fatal(err)
	}
	if err := migrate.Check(ctx, db.SQL()); err == nil {
		t.Fatal("missing recovery_challenges table reported ready")
	}
}

// A challenge can only exist for an installation already bound to its account.
func TestRecoveryChallengeRequiresABoundInstallation(t *testing.T) {
	db, err := sqlite.Open(filepath.Join(t.TempDir(), "fk.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	ctx := context.Background()
	if err := migrate.Apply(ctx, db.SQL()); err != nil {
		t.Fatal(err)
	}
	_, err = db.SQL().ExecContext(ctx, `INSERT INTO recovery_challenges (challenge_id, workos_user_id, installation_id, code_verifier, attempts, created_at_ms, expires_at_ms) VALUES ('01ARZ3NDEKTSV4RRFFQ69G5FAV', 'user_one', '01ARZ3NDEKTSV4RRFFQ69G5FAV', x'00', 0, 0, 1)`)
	if err == nil {
		t.Fatal("challenge inserted for an unbound installation")
	}
}

func TestReadinessRejectsMissingRequiredTable(t *testing.T) {
	db, err := sqlite.Open(filepath.Join(t.TempDir(), "damaged.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	ctx := context.Background()
	if err := migrate.Apply(ctx, db.SQL()); err != nil {
		t.Fatal(err)
	}
	if _, err := db.SQL().ExecContext(ctx, "DROP TABLE installations"); err != nil {
		t.Fatal(err)
	}
	if err := migrate.Check(ctx, db.SQL()); err == nil {
		t.Fatal("missing installations table reported ready")
	}
}
