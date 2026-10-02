// Command admin is the operator's tool for the running service. It opens the same SQLite database as the api
// (one connection, with a busy timeout), so it is safe to run beside it.
//
//	admin recovery pending            list active Forgot PIN challenges
//	admin recovery issue [--user ID] [--installation ID]
//	                                  issue a code for the one matching active challenge
//
// The issued code goes to stdout and nowhere else; errors go to stderr through slog and never carry a code.
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"os"
	"text/tabwriter"
	"time"

	"github.com/sifatulrabbi/ios-super-app/internal/ids"
	"github.com/sifatulrabbi/ios-super-app/internal/recovery"
	"github.com/sifatulrabbi/ios-super-app/internal/recoverykey"
	"github.com/sifatulrabbi/ios-super-app/internal/store/sqlite"
)

const usage = `Usage:
  admin recovery pending              List active Forgot PIN challenges.
  admin recovery issue [--user ID] [--installation ID]
                                      Issue a code for the one matching active challenge. Refuses
                                      when the match spans several accounts (pass --user) or
                                      several installations (pass --installation).
`

func main() {
	os.Exit(run(context.Background(), os.Args[1:], os.Getenv, os.Stdout, os.Stderr, time.Now))
}

func run(ctx context.Context, args []string, getenv func(string) string, stdout, stderr io.Writer, now func() time.Time) int {
	logger := slog.New(slog.NewTextHandler(stderr, nil))
	if len(args) < 2 || args[0] != "recovery" {
		fmt.Fprint(stderr, usage)
		return 2
	}
	command := args[1]
	var user, installation string
	switch command {
	case "pending":
		if len(args) != 2 {
			fmt.Fprint(stderr, usage)
			return 2
		}
	case "issue":
		flags := flag.NewFlagSet("issue", flag.ContinueOnError)
		flags.SetOutput(io.Discard)
		flags.StringVar(&user, "user", "", "WorkOS user ID")
		flags.StringVar(&installation, "installation", "", "installation ID")
		if err := flags.Parse(args[2:]); err != nil || flags.NArg() != 0 {
			fmt.Fprint(stderr, usage)
			return 2
		}
		if installation != "" {
			normalized, err := ids.Normalize(installation)
			if err != nil {
				fmt.Fprint(stderr, usage)
				return 2
			}
			installation = normalized
		}
	default:
		fmt.Fprint(stderr, usage)
		return 2
	}

	databasePath := getenv("DATABASE_PATH")
	if databasePath == "" {
		logger.Error("DATABASE_PATH is required")
		return 1
	}
	var key []byte
	if command == "issue" {
		var err error
		if key, err = adminKey(getenv, databasePath); err != nil {
			logger.Error(err.Error())
			return 1
		}
	}
	// sqlite.Open would create a missing file; the admin must never make a stray empty database.
	if _, err := os.Stat(databasePath); err != nil {
		logger.Error("database not found", "path", databasePath)
		return 1
	}
	db, err := sqlite.Open(databasePath)
	if err != nil {
		logger.Error("database unavailable", "path", databasePath)
		return 1
	}
	defer db.Close()
	if err := db.Ready(ctx); err != nil {
		logger.Error("database is not migrated; run the migrate command first")
		return 1
	}

	if command == "pending" {
		pending, err := db.ActiveChallenges(ctx, now().UTC())
		if err != nil {
			logger.Error("listing pending challenges failed", "error_class", fmt.Sprintf("%T", err))
			return 1
		}
		printPending(stdout, pending, now().UTC())
		return 0
	}

	operator, err := recovery.NewOperator(db, key, now)
	if err != nil {
		logger.Error(err.Error())
		return 1
	}
	issued, err := operator.Issue(ctx, user, installation)
	switch {
	case errors.Is(err, recovery.ErrSeveralAccountsPending):
		logger.Error("several accounts have pending challenges; pass --user with one of them")
		listPending(ctx, db, stdout, now)
		return 1
	case errors.Is(err, recovery.ErrSeveralInstallationsPending):
		logger.Error("the account has pending challenges on several installations; confirm which device asked, then pass --installation with its ID")
		listPending(ctx, db, stdout, now)
		return 1
	case errors.Is(err, recovery.ErrNoPendingChallenge):
		logger.Error("no matching pending challenge; ask the person to tap Request on their phone first", "user", user, "installation", installation)
		return 1
	case err != nil:
		logger.Error("issuing a code failed", "error_class", fmt.Sprintf("%T", err))
		return 1
	}
	// The installation and age let the operator check this is the device that just asked.
	fmt.Fprintf(stdout, "Code %s for %s on installation %s, requested %s ago, expires %s UTC\n",
		issued.Code, issued.AccountID, issued.InstallationID, age(now().UTC(), issued.CreatedAt), issued.ExpiresAt.UTC().Format("15:04"))
	return 0
}

func listPending(ctx context.Context, db *sqlite.DB, w io.Writer, now func() time.Time) {
	if pending, err := db.ActiveChallenges(ctx, now().UTC()); err == nil {
		printPending(w, pending, now().UTC())
	}
}

func age(now, createdAt time.Time) time.Duration { return now.Sub(createdAt).Truncate(time.Second) }

// adminKey is RECOVERY_CODE_KEY when set, otherwise the key file the api created beside the database.
func adminKey(getenv func(string) string, databasePath string) ([]byte, error) {
	if raw := getenv(recoverykey.EnvVar); raw != "" {
		key, err := recoverykey.Parse(raw)
		if err != nil {
			return nil, fmt.Errorf("%s: %w", recoverykey.EnvVar, err)
		}
		return key, nil
	}
	key, err := recoverykey.Load(recoverykey.Path(databasePath))
	if errors.Is(err, recoverykey.ErrMissing) {
		return nil, fmt.Errorf("%w; start the api once with RECOVERY_DELIVERY=manual so it creates the key", err)
	}
	return key, err
}

func printPending(w io.Writer, pending []recovery.Pending, now time.Time) {
	if len(pending) == 0 {
		fmt.Fprintln(w, "No pending recovery challenges.")
		return
	}
	table := tabwriter.NewWriter(w, 0, 0, 2, ' ', 0)
	fmt.Fprintln(table, "ACCOUNT\tINSTALLATION\tAGE\tATTEMPTS")
	for _, p := range pending {
		fmt.Fprintf(table, "%s\t%s\t%s\t%d\n", p.AccountID, p.InstallationID, age(now, p.CreatedAt), p.Attempts)
	}
	_ = table.Flush()
}
