package workos_test

import (
	"testing"

	"github.com/sifatulrabbi/ios-super-app/internal/workos"
)

func TestVerifierRequiresHTTPSForConfiguredJWKS(t *testing.T) {
	_, err := workos.NewVerifier(workos.Config{JWKSURL: "http://127.0.0.1:8080/jwks", Issuer: "https://api.workos.com", ClientID: "client_test"})
	if err == nil {
		t.Fatal("HTTP JWKS URL accepted outside test mode")
	}
}
