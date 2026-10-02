package recoverykey_test

import (
	"bytes"
	"encoding/base64"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/sifatulrabbi/ios-super-app/internal/recoverykey"
)

func TestPathIsBesideTheDatabase(t *testing.T) {
	if got := recoverykey.Path("/data/app.sqlite"); got != "/data/recovery.key" {
		t.Fatalf("Path = %q", got)
	}
}

func TestLoadOrCreateWritesAnOwnerOnlyFileAndReusesItOnRestart(t *testing.T) {
	path := filepath.Join(t.TempDir(), recoverykey.FileName)
	first, created, err := recoverykey.LoadOrCreate(path, nil)
	if err != nil || !created || len(first) != 32 {
		t.Fatalf("first start: %d bytes, created=%v, %v", len(first), created, err)
	}
	info, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("mode = %v, want 0600", info.Mode().Perm())
	}
	again, created, err := recoverykey.LoadOrCreate(path, nil)
	if err != nil || created || !bytes.Equal(first, again) {
		t.Fatalf("restart: created=%v, same=%v, %v", created, bytes.Equal(first, again), err)
	}
	loaded, err := recoverykey.Load(path)
	if err != nil || !bytes.Equal(first, loaded) {
		t.Fatalf("Load: %v", err)
	}
	entries, _ := os.ReadDir(filepath.Dir(path))
	if len(entries) != 1 {
		t.Fatalf("temporary files left behind: %v", entries)
	}
}

// Two api processes starting at once must agree on one key.
func TestLoadOrCreateRacersAgreeOnOneKey(t *testing.T) {
	path := filepath.Join(t.TempDir(), recoverykey.FileName)
	keys := make([][]byte, 8)
	var wg sync.WaitGroup
	for i := range keys {
		wg.Go(func() {
			key, _, err := recoverykey.LoadOrCreate(path, nil)
			if err != nil {
				t.Error(err)
			}
			keys[i] = key
		})
	}
	wg.Wait()
	for _, key := range keys[1:] {
		if !bytes.Equal(key, keys[0]) {
			t.Fatal("racing starts produced different keys")
		}
	}
}

// A crash between writing the temporary file and linking it leaves a `.recovery.key-*` file holding a key nobody
// uses. The next start removes it, but leaves a fresh one alone: it may belong to another process starting now.
func TestLoadOrCreateRemovesAStrayTemporaryFileFromAnEarlierCrash(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, recoverykey.FileName)
	stale := filepath.Join(dir, ".recovery.key-123")
	fresh := filepath.Join(dir, ".recovery.key-456")
	for _, name := range []string{stale, fresh} {
		if err := os.WriteFile(name, []byte("half-written"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	old := time.Now().Add(-time.Hour)
	if err := os.Chtimes(stale, old, old); err != nil {
		t.Fatal(err)
	}
	if _, _, err := recoverykey.LoadOrCreate(path, nil); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(stale); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("stale temporary file survived: %v", err)
	}
	if _, err := os.Stat(fresh); err != nil {
		t.Fatalf("a fresh temporary file was removed: %v", err)
	}
	// Also on a start where the key already exists.
	if err := os.Chtimes(fresh, old, old); err != nil {
		t.Fatal(err)
	}
	if _, created, err := recoverykey.LoadOrCreate(path, nil); err != nil || created {
		t.Fatalf("restart: %v %v", created, err)
	}
	if _, err := os.Stat(fresh); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("stale temporary file survived a restart")
	}
}

func TestLoadReportsAMissingFileClearly(t *testing.T) {
	path := filepath.Join(t.TempDir(), recoverykey.FileName)
	_, err := recoverykey.Load(path)
	if !errors.Is(err, recoverykey.ErrMissing) || !strings.Contains(err.Error(), path) {
		t.Fatalf("err = %v", err)
	}
}

func TestLoadRejectsAShortOrGarbledFileWithoutQuotingIt(t *testing.T) {
	for name, content := range map[string]string{
		"short":      base64.StdEncoding.EncodeToString([]byte("short-secret-value")),
		"not base64": "short-secret-value!",
	} {
		t.Run(name, func(t *testing.T) {
			path := filepath.Join(t.TempDir(), recoverykey.FileName)
			if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
				t.Fatal(err)
			}
			_, err := recoverykey.Load(path)
			if err == nil || strings.Contains(err.Error(), content) || strings.Contains(err.Error(), "short-secret-value") {
				t.Fatalf("err = %v", err)
			}
			// A broken file is not replaced: that would orphan every code issued under it.
			if _, _, err := recoverykey.LoadOrCreate(path, nil); err == nil {
				t.Fatal("LoadOrCreate replaced a broken key file")
			}
		})
	}
}

func TestParseAcceptsSurroundingWhitespace(t *testing.T) {
	raw := base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{7}, 32))
	key, err := recoverykey.Parse(" " + raw + "\n")
	if err != nil || len(key) != 32 {
		t.Fatalf("Parse: %d bytes, %v", len(key), err)
	}
}
