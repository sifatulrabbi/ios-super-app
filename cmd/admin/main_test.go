package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"errors"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
	"time"

	"github.com/sifatulrabbi/ios-super-app/internal/bootstrap"
	"github.com/sifatulrabbi/ios-super-app/internal/migrate"
	"github.com/sifatulrabbi/ios-super-app/internal/recovery"
	"github.com/sifatulrabbi/ios-super-app/internal/recoverykey"
	"github.com/sifatulrabbi/ios-super-app/internal/store/sqlite"
)

const (
	installA = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
	installB = "01ARZ3NDEKTSV4RRFFQ69G5FAW"
)

var issuedLine = regexp.MustCompile(`^Code ([0-9]{6}) for (user_[a-z]+) on installation ([0-9A-Z]{26}), requested (\S+) ago, expires ([0-9]{2}:[0-9]{2}) UTC\n$`)

type tokenIsAccount struct{}

func (tokenIsAccount) Verify(_ context.Context, token string) (string, error) { return token, nil }

// fixture is a migrated database beside an api-created key file, with user_one on installations A and B and
// user_two on B.
type fixture struct {
	dir      string
	database string
	db       *sqlite.DB
	service  *recovery.Service
	now      time.Time
}

func newFixture(t *testing.T, withKeyFile bool) *fixture {
	t.Helper()
	dir := t.TempDir()
	f := &fixture{dir: dir, database: filepath.Join(dir, "app.sqlite"), now: time.Date(2027, 1, 2, 13, 4, 5, 0, time.UTC)}
	db, err := sqlite.Open(f.database)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = db.Close() })
	f.db = db
	ctx := context.Background()
	if err := migrate.Apply(ctx, db.SQL()); err != nil {
		t.Fatal(err)
	}
	for _, bind := range [][2]string{{"user_one", installA}, {"user_one", installB}, {"user_two", installB}} {
		input := bootstrap.Input{InstallationID: bind[1], Device: bootstrap.Device{Platform: "ios", Model: "iPhone", OSVersion: "26.0", AppVersion: "1.0.0", AppBuild: "1"}}
		if _, err := db.Bootstrap(ctx, bind[0], input, f.now); err != nil {
			t.Fatal(err)
		}
	}
	key := bytes.Repeat([]byte{0x42}, 32)
	if withKeyFile {
		created, _, err := recoverykey.LoadOrCreate(recoverykey.Path(f.database), nil)
		if err != nil {
			t.Fatal(err)
		}
		key = created
	}
	if f.service, err = recovery.New(recovery.Config{Verifier: tokenIsAccount{}, Delivery: recovery.ManualDelivery{}, Store: db, Key: key, Clock: f.clock}); err != nil {
		t.Fatal(err)
	}
	return f
}

func (f *fixture) clock() time.Time { return f.now }

func (f *fixture) start(t *testing.T, account, installation string) recovery.Started {
	t.Helper()
	started, err := f.service.Start(context.Background(), account, installation)
	if err != nil {
		t.Fatal(err)
	}
	return started
}

func (f *fixture) env(extra map[string]string) func(string) string {
	return func(name string) string {
		if name == "DATABASE_PATH" {
			return f.database
		}
		return extra[name]
	}
}

func (f *fixture) run(args []string, extra map[string]string) (int, string, string) {
	var stdout, stderr bytes.Buffer
	code := run(context.Background(), args, f.env(extra), &stdout, &stderr, f.clock)
	return code, stdout.String(), stderr.String()
}

func TestIssuePrintsOneLineWithTheCodeOnStdoutOnly(t *testing.T) {
	f := newFixture(t, true)
	started := f.start(t, "user_one", installA)
	f.start(t, "user_two", installB)
	exit, stdout, stderr := f.run([]string{"recovery", "issue", "--user", "user_one"}, nil)
	if exit != 0 || stderr != "" {
		t.Fatalf("exit %d, stderr %q", exit, stderr)
	}
	match := issuedLine.FindStringSubmatch(stdout)
	if match == nil || match[2] != "user_one" || match[3] != installA || match[4] != "0s" || match[5] != "13:14" {
		t.Fatalf("stdout = %q", stdout)
	}
	code := match[1]
	if err := f.service.Verify(context.Background(), "user_one", installA, started.ChallengeID, code); err != nil {
		t.Fatalf("the printed code does not verify: %v", err)
	}

	// Every failure path logs to stderr; none of it may carry a code.
	f.start(t, "user_one", installA)
	for _, args := range [][]string{
		{"recovery", "issue"},
		{"recovery", "issue", "--user", "user_nobody"},
	} {
		exit, out, logs := f.run(args, nil)
		if exit == 0 || logs == "" {
			t.Fatalf("%v: exit %d, logs %q", args, exit, logs)
		}
		withoutTimes := regexp.MustCompile(`time=\S+`).ReplaceAllString(logs, "")
		if strings.Contains(logs, code) || regexp.MustCompile(`[0-9]{6}`).MatchString(withoutTimes) || strings.Contains(out, "Code ") {
			t.Fatalf("%v leaked a code: stdout %q, logs %q", args, out, logs)
		}
	}
}

func TestIssueWithoutUserRefusesWhenTwoAccountsArePendingAndPrintsTheList(t *testing.T) {
	f := newFixture(t, true)
	f.start(t, "user_one", installA)
	f.start(t, "user_two", installB)
	exit, stdout, stderr := f.run([]string{"recovery", "issue"}, nil)
	if exit != 1 || !strings.Contains(stderr, "--user") {
		t.Fatalf("exit %d, stderr %q", exit, stderr)
	}
	if !strings.Contains(stdout, "user_one") || !strings.Contains(stdout, "user_two") || strings.Contains(stdout, "Code ") {
		t.Fatalf("stdout = %q", stdout)
	}
}

// A second signed-in device that requested last must not get the code unnoticed: with challenges on two
// installations the operator has to pick one, even with --user.
func TestIssueRefusesTwoInstallationsUntilOneIsChosen(t *testing.T) {
	f := newFixture(t, true)
	f.start(t, "user_one", installA)
	f.now = f.now.Add(2 * time.Minute)
	onB := f.start(t, "user_one", installB)
	f.now = f.now.Add(30 * time.Second)
	for _, args := range [][]string{{"recovery", "issue"}, {"recovery", "issue", "--user", "user_one"}} {
		exit, stdout, stderr := f.run(args, nil)
		if exit != 1 || !strings.Contains(stderr, "--installation") {
			t.Fatalf("%v: exit %d, stderr %q", args, exit, stderr)
		}
		if !strings.Contains(stdout, installA) || !strings.Contains(stdout, installB) || strings.Contains(stdout, "Code ") {
			t.Fatalf("%v: stdout %q", args, stdout)
		}
	}
	// Installation IDs are case-insensitive at this boundary, like everywhere else.
	exit, stdout, stderr := f.run([]string{"recovery", "issue", "--user", "user_one", "--installation", strings.ToLower(installB)}, nil)
	match := issuedLine.FindStringSubmatch(stdout)
	if exit != 0 || match == nil || match[3] != installB || match[4] != "30s" {
		t.Fatalf("exit %d, stdout %q, stderr %q", exit, stdout, stderr)
	}
	if err := f.service.Verify(context.Background(), "user_one", installB, onB.ChallengeID, match[1]); err != nil {
		t.Fatal(err)
	}
	if exit, _, stderr := f.run([]string{"recovery", "issue", "--installation", "not-a-ulid"}, nil); exit != 2 || !strings.Contains(stderr, "Usage:") {
		t.Fatalf("bad installation: exit %d, stderr %q", exit, stderr)
	}
}

func TestIssueWithoutUserIssuesWhenOneAccountIsPending(t *testing.T) {
	f := newFixture(t, true)
	f.start(t, "user_two", installB)
	exit, stdout, _ := f.run([]string{"recovery", "issue"}, nil)
	if match := issuedLine.FindStringSubmatch(stdout); exit != 0 || match == nil || match[2] != "user_two" {
		t.Fatalf("exit %d, stdout %q", exit, stdout)
	}
}

func TestPendingListsOnlyActiveChallenges(t *testing.T) {
	f := newFixture(t, true)
	exit, stdout, _ := f.run([]string{"recovery", "pending"}, nil)
	if exit != 0 || stdout != "No pending recovery challenges.\n" {
		t.Fatalf("exit %d, stdout %q", exit, stdout)
	}
	consumed := f.start(t, "user_two", installB)
	exit, out, _ := f.run([]string{"recovery", "issue", "--user", "user_two"}, nil)
	if exit != 0 {
		t.Fatal(out)
	}
	if err := f.service.Verify(context.Background(), "user_two", installB, consumed.ChallengeID, issuedLine.FindStringSubmatch(out)[1]); err != nil {
		t.Fatal(err)
	}
	active := f.start(t, "user_one", installA)
	if err := f.service.Verify(context.Background(), "user_one", installA, active.ChallengeID, "000000"); !errors.Is(err, recovery.ErrInvalidCode) {
		t.Fatalf("guess before issue: %v", err)
	}
	f.now = f.now.Add(3*time.Minute + 12*time.Second)
	exit, stdout, _ = f.run([]string{"recovery", "pending"}, nil)
	lines := strings.Split(strings.TrimSpace(stdout), "\n")
	if exit != 0 || len(lines) != 2 {
		t.Fatalf("exit %d, stdout %q", exit, stdout)
	}
	if fields := strings.Fields(lines[1]); len(fields) != 4 || fields[0] != "user_one" || fields[1] != installA || fields[2] != "3m12s" || fields[3] != "1" {
		t.Fatalf("row = %q", lines[1])
	}
	f.now = f.now.Add(recovery.ChallengeTTL)
	if _, stdout, _ = f.run([]string{"recovery", "pending"}, nil); stdout != "No pending recovery challenges.\n" {
		t.Fatalf("expired challenge listed: %q", stdout)
	}
}

func TestIssueFailsClearlyWithoutTheKeyFile(t *testing.T) {
	f := newFixture(t, false)
	started := f.start(t, "user_one", installA)
	var before []byte
	if err := f.db.SQL().QueryRow(`SELECT code_verifier FROM recovery_challenges`).Scan(&before); err != nil {
		t.Fatal(err)
	}
	exit, stdout, stderr := f.run([]string{"recovery", "issue", "--user", "user_one"}, nil)
	if exit != 1 || stdout != "" {
		t.Fatalf("exit %d, stdout %q", exit, stdout)
	}
	for _, want := range []string{recoverykey.Path(f.database), "RECOVERY_DELIVERY=manual"} {
		if !strings.Contains(stderr, want) {
			t.Fatalf("stderr %q lacks %q", stderr, want)
		}
	}
	var after []byte
	if err := f.db.SQL().QueryRow(`SELECT code_verifier FROM recovery_challenges WHERE challenge_id = ?`, started.ChallengeID).Scan(&after); err != nil || !bytes.Equal(before, after) {
		t.Fatalf("challenge changed without a key: %v", err)
	}
	if _, err := os.Stat(recoverykey.Path(f.database)); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("admin created a key file; only the api may")
	}
	// Listing needs no key.
	if exit, _, _ := f.run([]string{"recovery", "pending"}, nil); exit != 0 {
		t.Fatalf("pending without a key: exit %d", exit)
	}
}

func TestIssueUsesTheKeyOverride(t *testing.T) {
	f := newFixture(t, false)
	started := f.start(t, "user_one", installA)
	override := base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{0x42}, 32))
	exit, stdout, stderr := f.run([]string{"recovery", "issue", "--user", "user_one"}, map[string]string{"RECOVERY_CODE_KEY": override})
	match := issuedLine.FindStringSubmatch(stdout)
	if exit != 0 || match == nil {
		t.Fatalf("exit %d, stdout %q, stderr %q", exit, stdout, stderr)
	}
	if err := f.service.Verify(context.Background(), "user_one", installA, started.ChallengeID, match[1]); err != nil {
		t.Fatal(err)
	}
}

func TestAdminRefusesBadUsageAndAMissingDatabase(t *testing.T) {
	f := newFixture(t, true)
	for _, args := range [][]string{nil, {"recovery"}, {"recovery", "reset"}, {"recovery", "pending", "extra"}, {"recovery", "issue", "--email", "x"}, {"recovery", "issue", "user_one"}, {"users", "pending"}} {
		if exit, stdout, stderr := f.run(args, nil); exit != 2 || stdout != "" || !strings.Contains(stderr, "Usage:") {
			t.Fatalf("%v: exit %d, stdout %q, stderr %q", args, exit, stdout, stderr)
		}
	}
	missing := filepath.Join(f.dir, "nested", "missing.sqlite")
	var stdout, stderr bytes.Buffer
	env := func(name string) string {
		if name == "DATABASE_PATH" {
			return missing
		}
		return ""
	}
	if exit := run(context.Background(), []string{"recovery", "pending"}, env, &stdout, &stderr, f.clock); exit != 1 || !strings.Contains(stderr.String(), "database not found") {
		t.Fatalf("exit %d, stderr %q", exit, stderr.String())
	}
	if _, err := os.Stat(missing); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("admin created a database file")
	}
}
