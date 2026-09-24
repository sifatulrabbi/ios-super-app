package bootstrap

import (
	"context"
	"errors"
	"time"
)

var (
	ErrUnauthorized            = errors.New("unauthorized")
	ErrVerificationUnavailable = errors.New("verification unavailable")
)

type Device struct {
	Platform   string `json:"platform"`
	Model      string `json:"model"`
	OSVersion  string `json:"os_version"`
	AppVersion string `json:"app_version"`
	AppBuild   string `json:"app_build"`
}

type Input struct {
	InstallationID string `json:"installation_id"`
	Device         Device `json:"device"`
}

type Result struct {
	AccountID string `json:"account_id"`
	DeviceID  string `json:"device_id"`
}

type Verifier interface {
	Verify(context.Context, string) (string, error)
}
type Store interface {
	Bootstrap(context.Context, string, Input, time.Time) (string, error)
}

type Service struct {
	verifier Verifier
	store    Store
	clock    func() time.Time
}

func New(verifier Verifier, store Store, clock func() time.Time) *Service {
	return &Service{verifier: verifier, store: store, clock: clock}
}

func (s *Service) Bootstrap(ctx context.Context, token string, input Input) (Result, error) {
	userID, err := s.verifier.Verify(ctx, token)
	if err != nil {
		return Result{}, err
	}
	deviceID, err := s.store.Bootstrap(ctx, userID, input, s.clock().UTC())
	if err != nil {
		return Result{}, err
	}
	return Result{AccountID: userID, DeviceID: deviceID}, nil
}
