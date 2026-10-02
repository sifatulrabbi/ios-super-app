package recovery

import (
	"bytes"
	"context"
	"regexp"
	"testing"
	"time"
)

var sixDigits = regexp.MustCompile(`^[0-9]{6}$`)

// newCode draws from crypto/rand through rand.Int, so a small draw must keep its leading zeros.
func TestNewCodeKeepsLeadingZeros(t *testing.T) {
	code, err := newCode(bytes.NewReader([]byte{0, 0, 7}))
	if err != nil {
		t.Fatal(err)
	}
	if code != "000007" {
		t.Fatalf("code = %q", code)
	}
}

func TestNewCodeIsAlwaysSixDigits(t *testing.T) {
	seen := map[string]bool{}
	for range 200 {
		code, err := newCode(nil)
		if err != nil {
			t.Fatal(err)
		}
		if !sixDigits.MatchString(code) {
			t.Fatalf("code = %q", code)
		}
		seen[code] = true
	}
	if len(seen) < 190 {
		t.Fatalf("only %d distinct codes in 200 draws", len(seen))
	}
}

func TestNewCodeFailsWhenRandomnessFails(t *testing.T) {
	if _, err := newCode(bytes.NewReader(nil)); err == nil {
		t.Fatal("empty randomness produced a code")
	}
}

// The verifier binds the code to its challenge, so the same code under another challenge does not match.
func TestCodeVerifierIsKeyedAndBoundToTheChallenge(t *testing.T) {
	key, otherKey := bytes.Repeat([]byte{1}, 32), bytes.Repeat([]byte{2}, 32)
	a := codeVerifier(key, "01ARZ3NDEKTSV4RRFFQ69G5FAV", "123456")
	if bytes.Equal(a, codeVerifier(key, "01ARZ3NDEKTSV4RRFFQ69G5FAW", "123456")) {
		t.Fatal("verifier not bound to challenge")
	}
	if bytes.Equal(a, codeVerifier(otherKey, "01ARZ3NDEKTSV4RRFFQ69G5FAV", "123456")) {
		t.Fatal("verifier not keyed")
	}
	if bytes.Contains(a, []byte("123456")) || len(a) != 32 {
		t.Fatalf("verifier is not an HMAC-SHA256 output: %x", a)
	}
}

func TestNewRejectsMissingDependenciesAndShortKeys(t *testing.T) {
	valid := Config{Verifier: stubVerifier{}, Delivery: ManualDelivery{}, Store: nilStore{}, Key: bytes.Repeat([]byte{1}, 32), Clock: time.Now}
	if _, err := New(valid); err != nil {
		t.Fatalf("valid config rejected: %v", err)
	}
	cases := map[string]func(*Config){
		"short key":   func(c *Config) { c.Key = bytes.Repeat([]byte{1}, 31) },
		"no verifier": func(c *Config) { c.Verifier = nil },
		"no delivery": func(c *Config) { c.Delivery = nil },
		"no store":    func(c *Config) { c.Store = nil },
		"no clock":    func(c *Config) { c.Clock = nil },
	}
	for name, mutate := range cases {
		t.Run(name, func(t *testing.T) {
			config := valid
			mutate(&config)
			if _, err := New(config); err == nil {
				t.Fatal("accepted")
			}
		})
	}
}

func TestNewOperatorRejectsMissingDependenciesAndShortKeys(t *testing.T) {
	key := bytes.Repeat([]byte{1}, 32)
	if _, err := NewOperator(nilOperatorStore{}, key, time.Now); err != nil {
		t.Fatalf("valid operator rejected: %v", err)
	}
	if _, err := NewOperator(nil, key, time.Now); err == nil {
		t.Fatal("operator without a store accepted")
	}
	if _, err := NewOperator(nilOperatorStore{}, key, nil); err == nil {
		t.Fatal("operator without a clock accepted")
	}
	if _, err := NewOperator(nilOperatorStore{}, key[:31], time.Now); err == nil {
		t.Fatal("operator with a short key accepted")
	}
}

type stubVerifier struct{}

func (stubVerifier) Verify(context.Context, string) (string, error) { return "user_one", nil }

type nilStore struct{ Store }

type nilOperatorStore struct{ OperatorStore }
