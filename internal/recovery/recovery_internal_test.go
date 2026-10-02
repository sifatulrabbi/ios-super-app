package recovery

import (
	"bytes"
	"context"
	"regexp"
	"strings"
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
	s := &Service{key: bytes.Repeat([]byte{1}, 32)}
	other := &Service{key: bytes.Repeat([]byte{2}, 32)}
	a := s.codeVerifier("01ARZ3NDEKTSV4RRFFQ69G5FAV", "123456")
	if bytes.Equal(a, s.codeVerifier("01ARZ3NDEKTSV4RRFFQ69G5FAW", "123456")) {
		t.Fatal("verifier not bound to challenge")
	}
	if bytes.Equal(a, other.codeVerifier("01ARZ3NDEKTSV4RRFFQ69G5FAV", "123456")) {
		t.Fatal("verifier not keyed")
	}
	if bytes.Contains(a, []byte("123456")) || len(a) != 32 {
		t.Fatalf("verifier is not an HMAC-SHA256 output: %x", a)
	}
}

func TestNewRejectsMissingDependenciesAndShortKeys(t *testing.T) {
	valid := Config{Verifier: stubVerifier{}, Emails: stubEmails{}, Sender: &LogSender{}, Store: nilStore{}, Key: bytes.Repeat([]byte{1}, 32), Clock: time.Now}
	if _, err := New(valid); err != nil {
		t.Fatalf("valid config rejected: %v", err)
	}
	cases := map[string]func(*Config){
		"short key":   func(c *Config) { c.Key = bytes.Repeat([]byte{1}, 31) },
		"no verifier": func(c *Config) { c.Verifier = nil },
		"no emails":   func(c *Config) { c.Emails = nil },
		"no sender":   func(c *Config) { c.Sender = nil },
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

func TestLogSenderExistsOnlyInDevelopment(t *testing.T) {
	if _, err := NewLogSender(&bytes.Buffer{}, false); err == nil {
		t.Fatal("log sender allowed outside development")
	}
	out := &bytes.Buffer{}
	sender, err := NewLogSender(out, true)
	if err != nil {
		t.Fatal(err)
	}
	if err := sender.SendRecoveryCode(context.Background(), "one@example.com", "042917"); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(out.String(), "042917") || strings.Contains(out.String(), "one@example.com") {
		t.Fatalf("log sender output = %q", out.String())
	}
}

type stubVerifier struct{}

func (stubVerifier) Verify(context.Context, string) (string, error) { return "user_one", nil }

type stubEmails struct{}

func (stubEmails) Email(context.Context, string) (string, error) { return "one@example.com", nil }

type nilStore struct{ Store }
