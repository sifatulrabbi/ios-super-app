package migrate_test

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
)

// `make rollback` runs the previous build against a database that newer migrations already changed, without
// undoing them. That is safe only while every migration is additive, so this test enforces the rule written in
// migrate.go: CREATE TABLE, CREATE INDEX, CREATE UNIQUE INDEX on a table the same migration creates, or ALTER
// TABLE ... ADD COLUMN that is nullable or has a DEFAULT. Anything else (DROP, RENAME, UPDATE, DELETE, a NOT
// NULL column without a default, a unique index on an existing table) fails here. Comments must start their
// own line, so a "--" inside a string literal cannot hide the rest of a line from the check.
func TestEveryMigrationIsAdditive(t *testing.T) {
	files, err := filepath.Glob(filepath.Join("sql", "*.sql"))
	if err != nil || len(files) == 0 {
		t.Fatalf("no migrations found: %v", err)
	}
	for _, file := range files {
		script, err := os.ReadFile(file)
		if err != nil {
			t.Fatal(err)
		}
		if err := checkAdditive(string(script)); err != nil {
			t.Errorf("%s: %v", file, err)
		}
	}
}

func TestAdditiveCheckRejectsDestructiveStatements(t *testing.T) {
	rejected := []string{
		"DROP TABLE accounts;",
		"DROP INDEX recovery_challenges_by_created;",
		"ALTER TABLE accounts RENAME TO users;",
		"ALTER TABLE accounts RENAME COLUMN created_at TO made_at;",
		"ALTER TABLE accounts DROP COLUMN created_at;",
		"ALTER TABLE accounts ADD COLUMN plan TEXT NOT NULL;",
		"ALTER TABLE accounts ADD plan TEXT NOT NULL;",
		"UPDATE accounts SET created_at = '';",
		"DELETE FROM accounts;",
		"CREATE TABLE ok (id TEXT); DROP TABLE accounts;",
		// A "--" inside a line could sit in a string literal and hide the rest of the line from a naive
		// comment strip, so comments count only at the start of a line.
		"CREATE TABLE t (x TEXT DEFAULT '--'); DROP TABLE accounts;",
		"CREATE TABLE t (id TEXT); -- trailing comment",
		// A unique index on an existing table can make the previous build's inserts fail after a rollback.
		"CREATE UNIQUE INDEX accounts_by_created ON accounts(created_at);",
	}
	for _, script := range rejected {
		if checkAdditive(script) == nil {
			t.Errorf("accepted %q", script)
		}
	}
	accepted := []string{
		"-- a comment; with a semicolon\nCREATE TABLE IF NOT EXISTS t (id TEXT NOT NULL);",
		"CREATE TABLE t (id TEXT);\n  -- an indented comment\nCREATE UNIQUE INDEX t_by_id ON t(id);",
		"CREATE TABLE IF NOT EXISTS t (id TEXT); CREATE UNIQUE INDEX IF NOT EXISTS t_by_id ON t (id);",
		"CREATE INDEX accounts_by_created ON accounts(created_at);",
		"ALTER TABLE accounts ADD COLUMN note TEXT;",
		"alter table accounts add column plan text not null default 'free';",
	}
	for _, script := range accepted {
		if err := checkAdditive(script); err != nil {
			t.Errorf("rejected %q: %v", script, err)
		}
	}
}

var (
	addColumn   = regexp.MustCompile(`^ALTER TABLE \S+ ADD (COLUMN )?(.*)$`)
	createTable = regexp.MustCompile(`^CREATE TABLE (IF NOT EXISTS )?([^\s(]+)`)
	uniqueIndex = regexp.MustCompile(`^CREATE UNIQUE INDEX (IF NOT EXISTS )?\S+ ON ([^\s(]+)`)
)

func checkAdditive(script string) error {
	var code strings.Builder
	for _, line := range strings.Split(script, "\n") {
		switch {
		case strings.HasPrefix(strings.TrimSpace(line), "--"):
		case strings.Contains(line, "--"):
			return fmt.Errorf("a -- comment must start its own line: %q", strings.TrimSpace(line))
		default:
			code.WriteString(line + "\n")
		}
	}
	created := map[string]bool{}
	for _, raw := range strings.Split(code.String(), ";") {
		statement := strings.ToUpper(strings.Join(strings.Fields(raw), " "))
		switch {
		case statement == "":
		case createTable.MatchString(statement):
			created[createTable.FindStringSubmatch(statement)[2]] = true
		case strings.HasPrefix(statement, "CREATE INDEX "):
		case uniqueIndex.MatchString(statement):
			if table := uniqueIndex.FindStringSubmatch(statement)[2]; !created[table] {
				return fmt.Errorf("a unique index is allowed only on a table this migration creates: %s", statement)
			}
		case addColumn.MatchString(statement):
			column := addColumn.FindStringSubmatch(statement)[2]
			if strings.Contains(column, "NOT NULL") && !strings.Contains(column, "DEFAULT") {
				return fmt.Errorf("a NOT NULL column needs a DEFAULT: %s", statement)
			}
		default:
			return errors.New("not additive: " + statement)
		}
	}
	return nil
}
