// Package proxytoken makes and checks the short-lived login the api gives a phone for the Browser's VPN proxy. The two
// share only a key, so the proxy checks a login without calling the api.
package proxytoken

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"errors"
	"strconv"
	"strings"
	"time"
)

// MinKeyBytes is the shortest key the api and the proxy may share.
const MinKeyBytes = 32

const tokenVersion = "v1"

// ParseKey decodes the shared key from standard base64. Its errors never quote the input.
func ParseKey(raw string) ([]byte, error) {
	key, err := base64.StdEncoding.DecodeString(strings.TrimSpace(raw))
	if err != nil || len(key) < MinKeyBytes {
		return nil, errors.New("must be standard base64 of at least 32 bytes")
	}
	return key, nil
}

var (
	ErrInvalid = errors.New("proxy token invalid")
	ErrExpired = errors.New("proxy token expired")
)

// Issue makes the proxy password for a phone: "v1.<unix expiry>.<HMAC>". It names no account, so the proxy never
// learns who is browsing.
func Issue(key []byte, expires time.Time) string {
	expiry := strconv.FormatInt(expires.Unix(), 10)
	return tokenVersion + "." + expiry + "." + base64.RawURLEncoding.EncodeToString(tokenMAC(key, expiry))
}

// Verify returns when the token expires. The MAC is checked first, in constant time, so an expiry is only ever
// read from a token this key signed.
func Verify(key []byte, token string, now time.Time) (time.Time, error) {
	parts := strings.Split(token, ".")
	if len(parts) != 3 || parts[0] != tokenVersion {
		return time.Time{}, ErrInvalid
	}
	mac, err := base64.RawURLEncoding.DecodeString(parts[2])
	if err != nil || !hmac.Equal(mac, tokenMAC(key, parts[1])) {
		return time.Time{}, ErrInvalid
	}
	seconds, err := strconv.ParseInt(parts[1], 10, 64)
	if err != nil {
		return time.Time{}, ErrInvalid
	}
	expires := time.Unix(seconds, 0)
	if !now.Before(expires) {
		return time.Time{}, ErrExpired
	}
	return expires, nil
}

func tokenMAC(key []byte, expiry string) []byte {
	mac := hmac.New(sha256.New, key)
	mac.Write([]byte("browser-proxy|" + tokenVersion + "|" + expiry))
	return mac.Sum(nil)
}
