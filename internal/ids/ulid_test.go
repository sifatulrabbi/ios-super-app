package ids_test

import (
	"testing"
	"time"

	"github.com/oklog/ulid/v2"
	"github.com/sifatulrabbi/ios-super-app/internal/ids"
)

func TestGeneratedULIDsSortChronologically(t *testing.T) {
	firstAt := time.UnixMilli(1_800_000_000_000)
	first, err := ids.New(firstAt)
	if err != nil {
		t.Fatal(err)
	}
	sameMillisecond, err := ids.New(firstAt)
	if err != nil {
		t.Fatal(err)
	}
	later, err := ids.New(firstAt.Add(time.Millisecond))
	if err != nil {
		t.Fatal(err)
	}
	if !(first < sameMillisecond && sameMillisecond < later) {
		t.Fatalf("IDs are not chronological: %q, %q, %q", first, sameMillisecond, later)
	}
	for _, value := range []string{first, sameMillisecond, later} {
		parsed, err := ulid.ParseStrict(value)
		if err != nil || parsed.String() != value {
			t.Fatalf("noncanonical ULID %q: %v", value, err)
		}
	}
}
