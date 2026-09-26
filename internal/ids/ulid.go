package ids

import (
	"crypto/rand"
	"errors"
	"strings"
	"sync"
	"time"

	"github.com/oklog/ulid/v2"
)

var (
	entropyMu sync.Mutex
	entropy   = ulid.Monotonic(rand.Reader, 0)
)

func New(at time.Time) (string, error) {
	entropyMu.Lock()
	defer entropyMu.Unlock()
	id, err := ulid.New(ulid.Timestamp(at), entropy)
	if err != nil {
		return "", err
	}
	return id.String(), nil
}

func Normalize(value string) (string, error) {
	id, err := ulid.ParseStrict(strings.ToUpper(value))
	if err != nil || id.IsZero() {
		return "", errors.New("invalid ULID")
	}
	return id.String(), nil
}
