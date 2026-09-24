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
	if count != 1 {
		t.Fatalf("want one migration record, got %d", count)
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
