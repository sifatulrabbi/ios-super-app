package bootstrap

import (
	"context"
	"errors"
	"testing"
	"time"
)

type stubVerifier struct{ userID string }

func (s stubVerifier) Verify(context.Context, string) (string, error) { return s.userID, nil }

type stubStore struct{}

func (stubStore) Bootstrap(context.Context, string, Input, time.Time) (string, error) {
	return "DEVICE", nil
}

type stubEmails struct {
	email  string
	err    error
	asked  string
	called bool
}

func (s *stubEmails) Email(_ context.Context, userID string) (string, error) {
	s.called = true
	s.asked = userID
	return s.email, s.err
}

func TestBootstrapLooksUpTheEmailOfTheVerifiedUser(t *testing.T) {
	emails := &stubEmails{email: "one@example.com"}
	service := NewWithEmails(stubVerifier{"user_one"}, stubStore{}, emails, time.Now)
	result, err := service.Bootstrap(context.Background(), "token", Input{})
	if err != nil || result.Email != "one@example.com" || emails.asked != "user_one" {
		t.Fatalf("unexpected result: %#v asked=%q err=%v", result, emails.asked, err)
	}
}

// An email lookup failure must not fail the bootstrap: the email is only a picker label.
func TestBootstrapOmitsTheEmailWhenTheLookupFails(t *testing.T) {
	emails := &stubEmails{err: errors.New("upstream down")}
	service := NewWithEmails(stubVerifier{"user_one"}, stubStore{}, emails, time.Now)
	result, err := service.Bootstrap(context.Background(), "token", Input{})
	if err != nil || result.Email != "" || result.AccountID != "user_one" || result.DeviceID != "DEVICE" {
		t.Fatalf("unexpected result: %#v err=%v", result, err)
	}
}

type deadlineEmails struct{ remaining time.Duration }

func (d *deadlineEmails) Email(ctx context.Context, _ string) (string, error) {
	deadline, ok := ctx.Deadline()
	if !ok {
		return "", errors.New("no deadline")
	}
	d.remaining = time.Until(deadline)
	return "one@example.com", nil
}

// The lookup gets its own short deadline, so a slow WorkOS can't hold the bootstrap for the client's full timeout.
func TestBootstrapBoundsTheEmailLookup(t *testing.T) {
	emails := &deadlineEmails{}
	result, err := NewWithEmails(stubVerifier{"user_one"}, stubStore{}, emails, time.Now).Bootstrap(context.Background(), "token", Input{})
	if err != nil || result.Email != "one@example.com" {
		t.Fatalf("lookup ran without a deadline: %#v err=%v", result, err)
	}
	if emails.remaining <= 0 || emails.remaining > emailLookupTimeout {
		t.Fatalf("deadline %v, want within %v", emails.remaining, emailLookupTimeout)
	}
}

func TestBootstrapWithoutAnEmailLookupOmitsTheEmail(t *testing.T) {
	result, err := New(stubVerifier{"user_one"}, stubStore{}, time.Now).Bootstrap(context.Background(), "token", Input{})
	if err != nil || result.Email != "" {
		t.Fatalf("unexpected result: %#v err=%v", result, err)
	}
}
