// Package recoverykey keeps the Forgot PIN HMAC key in a file beside the database, so the api that stores code
// verifiers and the admin command that issues codes share one key without anyone configuring it. The file holds
// the key as standard base64 and is created with mode 0600.
package recoverykey

import (
	"crypto/rand"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/sifatulrabbi/ios-super-app/internal/recovery"
)

// FileName is the key file's name in the database's directory: /data/recovery.key in the container.
const FileName = "recovery.key"

// EnvVar overrides the file with a base64 key. Tests use it; a deployment that sets it must set it for both the
// api and admin, or codes the admin issues will never verify.
const EnvVar = "RECOVERY_CODE_KEY"

// ErrMissing means the key file does not exist yet.
var ErrMissing = errors.New("recovery key file missing")

// Path is the key file that belongs to the database at databasePath.
func Path(databasePath string) string {
	return filepath.Join(filepath.Dir(databasePath), FileName)
}

// Parse decodes a base64 key of at least recovery.MinKeyBytes. Its errors never quote the input.
func Parse(raw string) ([]byte, error) {
	key, err := base64.StdEncoding.DecodeString(strings.TrimSpace(raw))
	if err != nil {
		return nil, errors.New("recovery key must be standard base64")
	}
	if len(key) < recovery.MinKeyBytes {
		return nil, fmt.Errorf("recovery key must decode to at least %d bytes", recovery.MinKeyBytes)
	}
	return key, nil
}

// Load reads the key file. A missing file is ErrMissing.
func Load(path string) ([]byte, error) {
	data, err := os.ReadFile(path)
	if errors.Is(err, fs.ErrNotExist) {
		return nil, fmt.Errorf("%w: %s", ErrMissing, path)
	}
	if err != nil {
		return nil, err
	}
	key, err := Parse(string(data))
	if err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	return key, nil
}

// LoadOrCreate reads the key file, or creates it with a fresh random key when it does not exist. The new file is
// written in full under a temporary name and then hard-linked into place, so a reader never sees a partial key and
// two processes starting together end up with the same one. A nil random uses crypto/rand.
func LoadOrCreate(path string, random io.Reader) (key []byte, created bool, err error) {
	removeStaleTemporaryFiles(filepath.Dir(path))
	key, err = Load(path)
	if !errors.Is(err, ErrMissing) {
		return key, false, err
	}
	if random == nil {
		random = rand.Reader
	}
	key = make([]byte, recovery.MinKeyBytes)
	if _, err := io.ReadFull(random, key); err != nil {
		return nil, false, err
	}
	temp, err := os.CreateTemp(filepath.Dir(path), temporaryPattern)
	if err != nil {
		return nil, false, err
	}
	defer func() { _ = os.Remove(temp.Name()) }()
	if err := temp.Chmod(0o600); err != nil {
		_ = temp.Close()
		return nil, false, err
	}
	if _, err := temp.WriteString(base64.StdEncoding.EncodeToString(key) + "\n"); err != nil {
		_ = temp.Close()
		return nil, false, err
	}
	if err := temp.Sync(); err != nil {
		_ = temp.Close()
		return nil, false, err
	}
	if err := temp.Close(); err != nil {
		return nil, false, err
	}
	if err := os.Link(temp.Name(), path); err != nil {
		if errors.Is(err, fs.ErrExist) {
			// Another process created it first; its key wins.
			key, err = Load(path)
			return key, false, err
		}
		return nil, false, err
	}
	// The link is a directory entry; syncing the directory makes it survive a power loss, not just the bytes.
	if err := syncDir(filepath.Dir(path)); err != nil {
		return nil, false, err
	}
	return key, true, nil
}

const temporaryPattern = ".recovery.key-*"

// staleAfter is how old a temporary file must be before a start treats it as a crash leftover rather than
// another process's file in the middle of LoadOrCreate.
const staleAfter = time.Minute

// removeStaleTemporaryFiles deletes temporary key files a crash left behind. It is best effort: a leftover only
// wastes space, so a failure here never blocks the start.
func removeStaleTemporaryFiles(dir string) {
	matches, _ := filepath.Glob(filepath.Join(dir, temporaryPattern))
	for _, name := range matches {
		if info, err := os.Lstat(name); err == nil && info.Mode().IsRegular() && time.Since(info.ModTime()) > staleAfter {
			_ = os.Remove(name)
		}
	}
}

func syncDir(dir string) error {
	d, err := os.Open(dir)
	if err != nil {
		return err
	}
	syncErr := d.Sync()
	closeErr := d.Close()
	return errors.Join(syncErr, closeErr)
}
