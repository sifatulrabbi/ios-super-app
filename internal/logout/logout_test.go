package logout_test

import (
	"context"
	"errors"
	"testing"
	"time"

	"github.com/sifatulrabbi/ios-super-app/internal/bootstrap"
	"github.com/sifatulrabbi/ios-super-app/internal/logout"
)

type fakeVerifier struct {
	userID, sessionID string
	err               error
}

func (f fakeVerifier) VerifySession(context.Context, string) (string, string, error) {
	return f.userID, f.sessionID, f.err
}

type fakeStore struct {
	bound    bool
	err      error
	calls    int
	onMark   func()
	gotUser  string
	gotInst  string
	gotStamp time.Time
}

func (f *fakeStore) MarkSignedOut(_ context.Context, accountID, installationID string, at time.Time) (bool, error) {
	f.calls++
	f.gotUser, f.gotInst, f.gotStamp = accountID, installationID, at
	if f.onMark != nil {
		f.onMark()
	}
	return f.bound, f.err
}

type fakeRevoker struct {
	err         error
	calls       int
	gotSession  string
	ctxErr      error
	hasDeadline bool
}

func (f *fakeRevoker) RevokeSession(ctx context.Context, sessionID string) error {
	f.calls++
	f.gotSession = sessionID
	f.ctxErr = ctx.Err()
	_, f.hasDeadline = ctx.Deadline()
	return f.err
}

var fixedNow = time.Unix(1800000000, 0).UTC()

func newService(t *testing.T, v fakeVerifier, s *fakeStore, r *fakeRevoker) *logout.Service {
	t.Helper()
	service, err := logout.New(v, s, r, func() time.Time { return fixedNow })
	if err != nil {
		t.Fatal(err)
	}
	return service
}

func TestLogoutMarksTheInstallationThenRevokesTheTokensSession(t *testing.T) {
	store := &fakeStore{bound: true}
	revoker := &fakeRevoker{}
	service := newService(t, fakeVerifier{userID: "user_one", sessionID: "session_one"}, store, revoker)

	result, err := service.Logout(context.Background(), "token", "01ARZ3NDEKTSV4RRFFQ69G5FAV")

	if err != nil {
		t.Fatal(err)
	}
	if result != (logout.Result{InstallationSignedOut: true, Revoke: logout.RevokeDone}) {
		t.Fatalf("result = %+v", result)
	}
	if store.gotUser != "user_one" || store.gotInst != "01ARZ3NDEKTSV4RRFFQ69G5FAV" || !store.gotStamp.Equal(fixedNow) {
		t.Fatalf("store got %q %q %v", store.gotUser, store.gotInst, store.gotStamp)
	}
	if revoker.calls != 1 || revoker.gotSession != "session_one" {
		t.Fatalf("revoker got %d calls for %q", revoker.calls, revoker.gotSession)
	}
}

// Best effort: WorkOS failing to revoke never fails a logout whose local part succeeded.
func TestLogoutSucceedsWhenWorkOSCannotRevoke(t *testing.T) {
	store := &fakeStore{bound: true}
	revoker := &fakeRevoker{err: errors.New("workos down")}
	service := newService(t, fakeVerifier{userID: "user_one", sessionID: "session_one"}, store, revoker)

	result, err := service.Logout(context.Background(), "token", "01ARZ3NDEKTSV4RRFFQ69G5FAV")

	if err != nil {
		t.Fatal(err)
	}
	if result.Revoke != logout.RevokeFailed || !result.InstallationSignedOut {
		t.Fatalf("result = %+v", result)
	}
}

// The app gives up after a few seconds and drops the connection; the revoke it asked for must still finish.
func TestRevokeOutlivesTheRequestButIsBounded(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	store := &fakeStore{bound: true, onMark: cancel}
	revoker := &fakeRevoker{}
	service := newService(t, fakeVerifier{userID: "user_one", sessionID: "session_one"}, store, revoker)

	_, _ = service.Logout(ctx, "token", "01ARZ3NDEKTSV4RRFFQ69G5FAV")

	if revoker.calls != 1 || revoker.ctxErr != nil {
		t.Fatalf("revoke ran with a cancelled context: calls=%d err=%v", revoker.calls, revoker.ctxErr)
	}
	if !revoker.hasDeadline {
		t.Fatal("revoke has no deadline of its own")
	}
}

// An installation this account never bootstrapped has nothing to mark, but its WorkOS session still ends.
func TestLogoutOfAnUnknownInstallationStillRevokes(t *testing.T) {
	store := &fakeStore{bound: false}
	revoker := &fakeRevoker{}
	service := newService(t, fakeVerifier{userID: "user_one", sessionID: "session_one"}, store, revoker)

	result, err := service.Logout(context.Background(), "token", "01ARZ3NDEKTSV4RRFFQ69G5FAV")

	if err != nil || result != (logout.Result{InstallationSignedOut: false, Revoke: logout.RevokeDone}) {
		t.Fatalf("result = %+v, err = %v", result, err)
	}
}

// A local failure is the caller's error, but the session the person asked to end is still revoked.
func TestALocalFailureStillRevokesAndIsReported(t *testing.T) {
	storeErr := errors.New("disk full")
	store := &fakeStore{err: storeErr}
	revoker := &fakeRevoker{}
	service := newService(t, fakeVerifier{userID: "user_one", sessionID: "session_one"}, store, revoker)

	result, err := service.Logout(context.Background(), "token", "01ARZ3NDEKTSV4RRFFQ69G5FAV")

	if !errors.Is(err, storeErr) {
		t.Fatalf("err = %v", err)
	}
	if revoker.calls != 1 || result.Revoke != logout.RevokeDone {
		t.Fatalf("revoke not attempted: %+v", result)
	}
}

func TestAnUnverifiedTokenTouchesNothing(t *testing.T) {
	for _, verifyErr := range []error{bootstrap.ErrUnauthorized, bootstrap.ErrVerificationUnavailable} {
		store := &fakeStore{bound: true}
		revoker := &fakeRevoker{}
		service := newService(t, fakeVerifier{err: verifyErr}, store, revoker)

		_, err := service.Logout(context.Background(), "token", "01ARZ3NDEKTSV4RRFFQ69G5FAV")

		if !errors.Is(err, verifyErr) || store.calls != 0 || revoker.calls != 0 {
			t.Fatalf("%v: err=%v store=%d revoke=%d", verifyErr, err, store.calls, revoker.calls)
		}
	}
}

func TestNewRequiresEveryDependency(t *testing.T) {
	clock := func() time.Time { return fixedNow }
	if _, err := logout.New(nil, &fakeStore{}, &fakeRevoker{}, clock); err == nil {
		t.Fatal("missing verifier accepted")
	}
	if _, err := logout.New(fakeVerifier{}, nil, &fakeRevoker{}, clock); err == nil {
		t.Fatal("missing store accepted")
	}
	if _, err := logout.New(fakeVerifier{}, &fakeStore{}, nil, clock); err == nil {
		t.Fatal("missing revoker accepted")
	}
	if _, err := logout.New(fakeVerifier{}, &fakeStore{}, &fakeRevoker{}, nil); err == nil {
		t.Fatal("missing clock accepted")
	}
}
