# Migrations

Every migration must be additive: `CREATE TABLE`, `CREATE INDEX`, `CREATE UNIQUE INDEX` on a table created in the same migration, or `ALTER TABLE ... ADD COLUMN` for a column that is nullable or has a `DEFAULT`. No `DROP`, `RENAME`, `UPDATE`, `DELETE`, `NOT NULL` column without a default, or unique index on a table that already exists. A `--` comment must start its own line; a `--` anywhere else is rejected, because it could sit inside a string literal and hide the rest of the line from the check.

Why: `make rollback` starts the previous build against a database that newer migrations have already changed, and nothing undoes a migration. The previous build checks only for the migrations it knows, so extra tables, indexes, and nullable or defaulted columns are harmless. A dropped or renamed one would break it. So would a new unique index on an existing table: the previous build knows nothing of the constraint, and its inserts start failing once they collide with it.

`TestEveryMigrationIsAdditive` in `internal/migrate/additive_test.go` fails on anything else. A change that truly needs a destructive step must ship in two releases: first stop using the old shape, then remove it once no rollback target still needs it, and change the test on purpose.
