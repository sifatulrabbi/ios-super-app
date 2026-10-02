package main

import (
	"crypto/rand"
	"encoding/base64"
	"errors"
	"fmt"
	"io"

	"github.com/sifatulrabbi/ios-super-app/internal/recovery"
)

// recoveryConfig is the Forgot PIN part of the environment.
//
//	APP_ENV                "production" (default) or "development"
//	RECOVERY_EMAIL_SENDER  "" leaves the recovery routes off (503 recovery_unavailable); "log" prints
//	                       codes to the console and is refused unless APP_ENV=development
//	RECOVERY_CODE_KEY      base64 of at least 32 random bytes, the HMAC key for stored code verifiers;
//	                       required whenever recovery is on outside development
type recoveryConfig struct {
	development  bool
	sender       string
	key          []byte
	ephemeralKey bool
}

func loadRecoveryConfig(getenv func(string) string) (recoveryConfig, error) {
	var c recoveryConfig
	switch getenv("APP_ENV") {
	case "", "production":
	case "development":
		c.development = true
	default:
		return c, errors.New(`APP_ENV must be "production" or "development"`)
	}
	switch c.sender = getenv("RECOVERY_EMAIL_SENDER"); c.sender {
	case "":
	case "log":
		if !c.development {
			return c, errors.New("RECOVERY_EMAIL_SENDER=log is only allowed when APP_ENV=development")
		}
	default:
		return c, errors.New(`RECOVERY_EMAIL_SENDER must be empty or "log"; no real email provider is configured yet`)
	}
	if raw := getenv("RECOVERY_CODE_KEY"); raw != "" {
		key, err := base64.StdEncoding.DecodeString(raw)
		if err != nil {
			return c, errors.New("RECOVERY_CODE_KEY must be standard base64")
		}
		if len(key) < recovery.MinKeyBytes {
			return c, fmt.Errorf("RECOVERY_CODE_KEY must decode to at least %d bytes", recovery.MinKeyBytes)
		}
		c.key = key
	}
	if c.sender == "" || c.key != nil {
		return c, nil
	}
	if !c.development {
		return c, errors.New("RECOVERY_CODE_KEY is required when recovery is enabled outside development")
	}
	// Development only: a per-process key, so challenges do not survive a restart.
	c.key = make([]byte, recovery.MinKeyBytes)
	if _, err := rand.Read(c.key); err != nil {
		return c, err
	}
	c.ephemeralKey = true
	return c, nil
}

// emailSender builds the configured EmailSender; console is where the development sender prints.
func emailSender(c recoveryConfig, console io.Writer) (recovery.EmailSender, error) {
	switch c.sender {
	case "log":
		return recovery.NewLogSender(console, c.development)
	default:
		return nil, fmt.Errorf("no email sender for %q", c.sender)
	}
}
