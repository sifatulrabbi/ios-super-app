package sqlite

import (
	"context"
	"database/sql"
	"time"

	"github.com/sifatulrabbi/ios-super-app/internal/bootstrap"
	"github.com/sifatulrabbi/ios-super-app/internal/ids"
	"github.com/sifatulrabbi/ios-super-app/internal/migrate"
	"gorm.io/driver/sqlite"
	"gorm.io/gorm"
	"gorm.io/gorm/clause"
	"gorm.io/gorm/logger"
)

type account struct {
	WorkOSUserID string `gorm:"column:workos_user_id;primaryKey"`
	CreatedAt    string `gorm:"column:created_at"`
}

func (account) TableName() string { return "accounts" }

type installation struct {
	DeviceID       string `gorm:"column:device_id;primaryKey"`
	WorkOSUserID   string `gorm:"column:workos_user_id"`
	InstallationID string `gorm:"column:installation_id"`
	Platform       string `gorm:"column:platform"`
	Model          string `gorm:"column:model"`
	OSVersion      string `gorm:"column:os_version"`
	AppVersion     string `gorm:"column:app_version"`
	AppBuild       string `gorm:"column:app_build"`
	CreatedAt      string `gorm:"column:created_at"`
	LastSeenAt     string `gorm:"column:last_seen_at"`
}

func (installation) TableName() string { return "installations" }

type DB struct {
	orm *gorm.DB
	sql *sql.DB
}

func Open(path string) (*DB, error) {
	orm, err := gorm.Open(sqlite.Open(path+"?_foreign_keys=on&_busy_timeout=5000"), &gorm.Config{Logger: logger.Default.LogMode(logger.Silent)})
	if err != nil {
		return nil, err
	}
	raw, err := orm.DB()
	if err != nil {
		return nil, err
	}
	raw.SetMaxOpenConns(1)
	return &DB{orm: orm, sql: raw}, nil
}

func (d *DB) SQL() *sql.DB                    { return d.sql }
func (d *DB) Close() error                    { return d.sql.Close() }
func (d *DB) Ready(ctx context.Context) error { return migrate.Check(ctx, d.sql) }

func (d *DB) Bootstrap(ctx context.Context, userID string, input bootstrap.Input, now time.Time) (string, error) {
	var deviceID string
	err := d.orm.WithContext(ctx).Transaction(func(tx *gorm.DB) error {
		stamp := now.Format(time.RFC3339Nano)
		if err := tx.Clauses(clause.OnConflict{DoNothing: true}).Create(&account{WorkOSUserID: userID, CreatedAt: stamp}).Error; err != nil {
			return err
		}
		newDeviceID, err := ids.New(now)
		if err != nil {
			return err
		}
		record := installation{DeviceID: newDeviceID, WorkOSUserID: userID, InstallationID: input.InstallationID, Platform: input.Device.Platform, Model: input.Device.Model, OSVersion: input.Device.OSVersion, AppVersion: input.Device.AppVersion, AppBuild: input.Device.AppBuild, CreatedAt: stamp, LastSeenAt: stamp}
		if err := tx.Clauses(clause.OnConflict{DoNothing: true}).Create(&record).Error; err != nil {
			return err
		}
		var stored installation
		if err := tx.Where("workos_user_id = ? AND installation_id = ?", userID, input.InstallationID).First(&stored).Error; err != nil {
			return err
		}
		if err := tx.Model(&stored).Updates(map[string]any{"platform": input.Device.Platform, "model": input.Device.Model, "os_version": input.Device.OSVersion, "app_version": input.Device.AppVersion, "app_build": input.Device.AppBuild, "last_seen_at": stamp, "signed_out_at": nil}).Error; err != nil {
			return err
		}
		deviceID = stored.DeviceID
		return nil
	})
	return deviceID, err
}
