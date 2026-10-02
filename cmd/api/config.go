package main

import (
	"errors"
	"fmt"

	"github.com/sifatulrabbi/ios-super-app/internal/recovery"
	"github.com/sifatulrabbi/ios-super-app/internal/recoverykey"
)

// recoveryConfig is the Forgot PIN part of the environment.
//
//	RECOVERY_DELIVERY  "" leaves the recovery routes off (503 recovery_unavailable); "manual" turns them on in
//	                   every environment, and the operator issues each code with cmd/admin
//	RECOVERY_CODE_KEY  optional base64 key that overrides the key file; meant for tests. Without it the key lives
//	                   in recovery.key beside the database, created on the first start with recovery on
type recoveryConfig struct {
	delivery    string
	overrideKey []byte
}

func (c recoveryConfig) enabled() bool { return c.delivery != "" }

func loadRecoveryConfig(getenv func(string) string) (recoveryConfig, error) {
	var c recoveryConfig
	switch c.delivery = getenv("RECOVERY_DELIVERY"); c.delivery {
	case "", "manual":
	default:
		return c, errors.New(`RECOVERY_DELIVERY must be empty or "manual"`)
	}
	if raw := getenv(recoverykey.EnvVar); raw != "" {
		key, err := recoverykey.Parse(raw)
		if err != nil {
			return c, fmt.Errorf("%s: %w", recoverykey.EnvVar, err)
		}
		c.overrideKey = key
	}
	return c, nil
}

// recoveryKey is the override when one is set, otherwise the key file for the database, created when absent.
func recoveryKey(c recoveryConfig, databasePath string) (key []byte, path string, created bool, err error) {
	if c.overrideKey != nil {
		return c.overrideKey, "", false, nil
	}
	path = recoverykey.Path(databasePath)
	key, created, err = recoverykey.LoadOrCreate(path, nil)
	return key, path, created, err
}

// recoveryDelivery builds the configured delivery port.
func recoveryDelivery(c recoveryConfig) (recovery.Delivery, error) {
	switch c.delivery {
	case "manual":
		return recovery.ManualDelivery{}, nil
	default:
		return nil, fmt.Errorf("no recovery delivery for %q", c.delivery)
	}
}
