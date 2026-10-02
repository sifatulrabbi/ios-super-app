package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"strings"
	"testing"
)

var validKey = base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{7}, 32))

func env(values map[string]string) func(string) string {
	return func(name string) string { return values[name] }
}

func TestLoadRecoveryConfig(t *testing.T) {
	cases := map[string]struct {
		env         map[string]string
		wantErr     string
		development bool
		enabled     bool
		ephemeral   bool
	}{
		"production default leaves recovery off": {env: map[string]string{}},
		"production with key but no sender":      {env: map[string]string{"RECOVERY_CODE_KEY": validKey}},
		"production refuses the log sender":      {env: map[string]string{"RECOVERY_EMAIL_SENDER": "log", "RECOVERY_CODE_KEY": validKey}, wantErr: "only allowed when APP_ENV=development"},
		"explicit production refuses log sender": {env: map[string]string{"APP_ENV": "production", "RECOVERY_EMAIL_SENDER": "log", "RECOVERY_CODE_KEY": validKey}, wantErr: "only allowed when APP_ENV=development"},
		"unknown environment":                    {env: map[string]string{"APP_ENV": "dev"}, wantErr: "APP_ENV"},
		"unknown sender":                         {env: map[string]string{"APP_ENV": "development", "RECOVERY_EMAIL_SENDER": "smtp"}, wantErr: "RECOVERY_EMAIL_SENDER"},
		"development log sender with key":        {env: map[string]string{"APP_ENV": "development", "RECOVERY_EMAIL_SENDER": "log", "RECOVERY_CODE_KEY": validKey}, development: true, enabled: true},
		"development log sender without key":     {env: map[string]string{"APP_ENV": "development", "RECOVERY_EMAIL_SENDER": "log"}, development: true, enabled: true, ephemeral: true},
		"short key":                              {env: map[string]string{"APP_ENV": "development", "RECOVERY_EMAIL_SENDER": "log", "RECOVERY_CODE_KEY": base64.StdEncoding.EncodeToString(make([]byte, 31))}, wantErr: "at least 32 bytes"},
		"key that is not base64":                 {env: map[string]string{"RECOVERY_CODE_KEY": "not base64!"}, wantErr: "RECOVERY_CODE_KEY"},
	}
	for name, c := range cases {
		t.Run(name, func(t *testing.T) {
			config, err := loadRecoveryConfig(env(c.env))
			if c.wantErr != "" {
				if err == nil || !strings.Contains(err.Error(), c.wantErr) {
					t.Fatalf("err = %v, want %q", err, c.wantErr)
				}
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			if config.development != c.development || (config.sender != "") != c.enabled || config.ephemeralKey != c.ephemeral {
				t.Fatalf("config = %+v", config)
			}
			if c.enabled && len(config.key) < 32 {
				t.Fatalf("enabled without a usable key: %d bytes", len(config.key))
			}
		})
	}
}

// The configuration error must never echo the key back into logs.
func TestLoadRecoveryConfigErrorsDoNotContainTheKey(t *testing.T) {
	short := base64.StdEncoding.EncodeToString([]byte("short-secret-value"))
	_, err := loadRecoveryConfig(env(map[string]string{"RECOVERY_CODE_KEY": short}))
	if err == nil || strings.Contains(err.Error(), short) || strings.Contains(err.Error(), "short-secret-value") {
		t.Fatalf("err = %v", err)
	}
}

func TestEmailSenderForLogConfigPrintsTheCodeToTheConsole(t *testing.T) {
	out := &bytes.Buffer{}
	sender, err := emailSender(recoveryConfig{development: true, sender: "log"}, out)
	if err != nil {
		t.Fatal(err)
	}
	if err := sender.SendRecoveryCode(context.Background(), "one@example.com", "004211"); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(out.String(), "004211") {
		t.Fatalf("console = %q", out.String())
	}
	if _, err := emailSender(recoveryConfig{development: false, sender: "log"}, out); err == nil {
		t.Fatal("log sender built outside development")
	}
}
