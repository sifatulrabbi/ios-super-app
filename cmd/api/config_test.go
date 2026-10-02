package main

import (
	"bytes"
	"encoding/base64"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/sifatulrabbi/ios-super-app/internal/recovery"
)

var validKey = base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{7}, 32))

func env(values map[string]string) func(string) string {
	return func(name string) string { return values[name] }
}

func TestLoadRecoveryConfig(t *testing.T) {
	cases := map[string]struct {
		env      map[string]string
		wantErr  string
		enabled  bool
		override bool
	}{
		"default leaves recovery off":         {env: map[string]string{}},
		"key alone leaves recovery off":       {env: map[string]string{"RECOVERY_CODE_KEY": validKey}, override: true},
		"manual turns recovery on":            {env: map[string]string{"RECOVERY_DELIVERY": "manual"}, enabled: true},
		"manual with an override key":         {env: map[string]string{"RECOVERY_DELIVERY": "manual", "RECOVERY_CODE_KEY": validKey}, enabled: true, override: true},
		"manual ignores the old APP_ENV":      {env: map[string]string{"RECOVERY_DELIVERY": "manual", "APP_ENV": "production"}, enabled: true},
		"the removed log sender is not a way": {env: map[string]string{"RECOVERY_DELIVERY": "log"}, wantErr: "RECOVERY_DELIVERY"},
		"unknown delivery":                    {env: map[string]string{"RECOVERY_DELIVERY": "email"}, wantErr: "RECOVERY_DELIVERY"},
		"delivery is case sensitive":          {env: map[string]string{"RECOVERY_DELIVERY": "Manual"}, wantErr: "RECOVERY_DELIVERY"},
		"short key":                           {env: map[string]string{"RECOVERY_DELIVERY": "manual", "RECOVERY_CODE_KEY": base64.StdEncoding.EncodeToString(make([]byte, 31))}, wantErr: "at least 32 bytes"},
		"key that is not base64":              {env: map[string]string{"RECOVERY_CODE_KEY": "not base64!"}, wantErr: "RECOVERY_CODE_KEY"},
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
			if config.enabled() != c.enabled || (config.overrideKey != nil) != c.override {
				t.Fatalf("config = %+v", config)
			}
			if c.enabled {
				if _, err := recoveryDelivery(config); err != nil {
					t.Fatal(err)
				}
			}
		})
	}
}

func TestManualDeliveryIsTheManualPort(t *testing.T) {
	delivery, err := recoveryDelivery(recoveryConfig{delivery: "manual"})
	if err != nil {
		t.Fatal(err)
	}
	if _, ok := delivery.(recovery.ManualDelivery); !ok {
		t.Fatalf("delivery = %T", delivery)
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

func TestRecoveryKeyUsesTheOverrideOrTheFileBesideTheDatabase(t *testing.T) {
	dir := t.TempDir()
	database := filepath.Join(dir, "app.sqlite")
	override := bytes.Repeat([]byte{7}, 32)
	key, path, created, err := recoveryKey(recoveryConfig{delivery: "manual", overrideKey: override}, database)
	if err != nil || !bytes.Equal(key, override) || path != "" || created {
		t.Fatalf("override: %v %q %v", err, path, created)
	}
	if _, err := os.Stat(filepath.Join(dir, "recovery.key")); !os.IsNotExist(err) {
		t.Fatal("the override still wrote a key file")
	}
	first, path, created, err := recoveryKey(recoveryConfig{delivery: "manual"}, database)
	if err != nil || !created || path != filepath.Join(dir, "recovery.key") {
		t.Fatalf("first start: %v %q %v", err, path, created)
	}
	again, _, created, err := recoveryKey(recoveryConfig{delivery: "manual"}, database)
	if err != nil || created || !bytes.Equal(first, again) {
		t.Fatalf("restart: %v %v", err, created)
	}
}
