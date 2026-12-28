// Package vpnproxy is the Browser's VPN proxy (ISA-92): an HTTP CONNECT proxy whose only way out is a Tunnel. It has
// no other dialer, so when the tunnel is down traffic stops instead of leaving through the host's own network.
package vpnproxy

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

var (
	ErrTokenInvalid = errors.New("proxy token invalid")
	ErrTokenExpired = errors.New("proxy token expired")
)

// IssueToken makes the proxy password for a phone: "v1.<unix expiry>.<HMAC>". It names no account, so the proxy never
// learns who is browsing.
func IssueToken(key []byte, expires time.Time) string {
	expiry := strconv.FormatInt(expires.Unix(), 10)
	return tokenVersion + "." + expiry + "." + base64.RawURLEncoding.EncodeToString(tokenMAC(key, expiry))
}

// VerifyToken returns when the token expires. The MAC is checked first, in constant time, so an expiry is only ever
// read from a token this key signed.
func VerifyToken(key []byte, token string, now time.Time) (time.Time, error) {
	parts := strings.Split(token, ".")
	if len(parts) != 3 || parts[0] != tokenVersion {
		return time.Time{}, ErrTokenInvalid
	}
	mac, err := base64.RawURLEncoding.DecodeString(parts[2])
	if err != nil || !hmac.Equal(mac, tokenMAC(key, parts[1])) {
		return time.Time{}, ErrTokenInvalid
	}
	seconds, err := strconv.ParseInt(parts[1], 10, 64)
	if err != nil {
		return time.Time{}, ErrTokenInvalid
	}
	expires := time.Unix(seconds, 0)
	if !now.Before(expires) {
		return time.Time{}, ErrTokenExpired
	}
	return expires, nil
}

func tokenMAC(key []byte, expiry string) []byte {
	mac := hmac.New(sha256.New, key)
	mac.Write([]byte("browser-proxy|" + tokenVersion + "|" + expiry))
	return mac.Sum(nil)
}
