package vpnproxy

import (
	"strings"
	"testing"
)

// A key written the wrong way must be refused without the error showing it.
func TestAMisplacedKeyIsNotNamedInTheError(t *testing.T) {
	key := "QWxwaGFCcmF2b0NoYXJsaWVEZWx0YUVjaG9Gb3h0MTI="
	for name, line := range map[string]string{
		"own line": "PrivateKey =\n" + key,
		"colon":    "PrivateKey: " + key,
		"bare":     key,
	} {
		t.Run(name, func(t *testing.T) {
			_, err := ParseWireGuardConfig("[Interface]\n" + line + "\n")
			if err == nil {
				t.Fatal("accepted")
			}
			if strings.Contains(strings.ToLower(err.Error()), strings.ToLower(strings.TrimRight(key, "="))) {
				t.Fatalf("the error shows the key: %v", err)
			}
		})
	}
}
