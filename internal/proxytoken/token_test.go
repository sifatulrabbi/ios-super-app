package proxytoken

import (
	"bytes"
	"encoding/base64"
	"errors"
	"strings"
	"testing"
	"time"
)

func TestTokens(t *testing.T) {
	key, now := bytes.Repeat([]byte{7}, MinKeyBytes), time.Unix(1_800_000_000, 0)
	token := Issue(key, now.Add(time.Hour))
	if expires, err := Verify(key, token, now); err != nil || !expires.Equal(now.Add(time.Hour)) {
		t.Fatalf("good token: %v, %v", expires, err)
	}
	if _, err := Verify(key, token, now.Add(time.Hour)); !errors.Is(err, ErrExpired) {
		t.Errorf("at its expiry: %v", err)
	}
	later := strings.Split(token, ".")
	later[1] = "9999999999"
	for name, bad := range map[string]string{"changed expiry": strings.Join(later, "."), "empty": "", "no signature": "v1.9999999999.", "other version": "v2" + token[2:]} {
		if _, err := Verify(key, bad, now); !errors.Is(err, ErrInvalid) {
			t.Errorf("%s: %v", name, err)
		}
	}
	if _, err := Verify(bytes.Repeat([]byte{8}, MinKeyBytes), token, now); !errors.Is(err, ErrInvalid) {
		t.Errorf("other key: %v", err)
	}
}

func TestParseKey(t *testing.T) {
	good := base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{7}, MinKeyBytes))
	if key, err := ParseKey(good + "\n"); err != nil || len(key) != MinKeyBytes {
		t.Fatalf("%d bytes, %v", len(key), err)
	}
	for _, bad := range []string{"", "not base64!", base64.StdEncoding.EncodeToString([]byte("short"))} {
		if _, err := ParseKey(bad); err == nil || (bad != "" && strings.Contains(err.Error(), bad)) {
			t.Errorf("%q: %v", bad, err)
		}
	}
}
