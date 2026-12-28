package main

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/sifatulrabbi/ios-super-app/internal/bootstrap"
	"github.com/sifatulrabbi/ios-super-app/internal/httpapi"
	"github.com/sifatulrabbi/ios-super-app/internal/logout"
	"github.com/sifatulrabbi/ios-super-app/internal/recovery"
	"github.com/sifatulrabbi/ios-super-app/internal/store/sqlite"
	"github.com/sifatulrabbi/ios-super-app/internal/workos"
)

const defaultListenAddr = "127.0.0.1:8435"

func main() {
	if len(os.Args) == 2 && os.Args[1] == "healthcheck" {
		if err := runHealthcheck(os.Getenv); err != nil {
			fmt.Fprintln(os.Stderr, "unhealthy:", err)
			os.Exit(1)
		}
		return
	}
	logger := slog.New(slog.NewJSONHandler(os.Stdout, nil))
	path := os.Getenv("DATABASE_PATH")
	clientID := os.Getenv("WORKOS_CLIENT_ID")
	apiKey := os.Getenv("WORKOS_API_KEY")
	if path == "" || clientID == "" || apiKey == "" {
		logger.Error("DATABASE_PATH, WORKOS_CLIENT_ID, and WORKOS_API_KEY are required")
		os.Exit(1)
	}
	db, err := sqlite.Open(path)
	if err != nil {
		logger.Error("database unavailable")
		os.Exit(1)
	}
	defer db.Close()
	if err := db.Ready(context.Background()); err != nil {
		logger.Error("database is not migrated; run cmd/migrate first")
		os.Exit(1)
	}
	discoveryClient := &http.Client{Timeout: 8 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	workosConfig, err := workos.DiscoverConfig(context.Background(), clientID, "https://api.workos.com", discoveryClient, false)
	if err != nil {
		logger.Error("WorkOS application discovery unavailable", "error", err)
		os.Exit(1)
	}
	workosConfig.Clock = time.Now
	workosConfig.OnReject = func(reason string) { logger.Warn("access token rejected", "reason", reason) }
	verifier, err := workos.NewVerifier(workosConfig)
	if err != nil {
		logger.Error("invalid WorkOS configuration")
		os.Exit(1)
	}
	refresher, err := workos.NewRefresher(clientID, apiKey)
	if err != nil {
		logger.Error("invalid WorkOS refresh configuration")
		os.Exit(1)
	}
	refresher.OnConfigError = func(fault workos.ConfigFault) {
		logger.Error(fault.Message(), "status", fault.Status, "code", fault.Code)
	}
	userEmails, err := workos.NewUserEmails(apiKey)
	if err != nil {
		logger.Error("invalid WorkOS user lookup configuration")
		os.Exit(1)
	}
	sessionRevoker, err := workos.NewSessionRevoker(apiKey)
	if err != nil {
		logger.Error("invalid WorkOS session revoke configuration")
		os.Exit(1)
	}
	logoutService, err := logout.New(verifier, db, sessionRevoker, time.Now)
	if err != nil {
		logger.Error("invalid logout configuration")
		os.Exit(1)
	}
	options := []httpapi.Option{httpapi.WithLogout(logoutService)}
	recoveryConfig, err := loadRecoveryConfig(os.Getenv)
	if err != nil {
		logger.Error("invalid Forgot PIN configuration", "error", err.Error())
		os.Exit(1)
	}
	if !recoveryConfig.enabled() {
		logger.Warn("Forgot PIN recovery is off: RECOVERY_DELIVERY is not set")
	} else {
		delivery, err := recoveryDelivery(recoveryConfig)
		if err != nil {
			logger.Error("invalid Forgot PIN delivery", "error", err.Error())
			os.Exit(1)
		}
		key, keyPath, created, err := recoveryKey(recoveryConfig, path)
		if err != nil {
			logger.Error("Forgot PIN key unavailable", "error", err.Error())
			os.Exit(1)
		}
		if created {
			logger.Info("created the Forgot PIN key file", "path", keyPath)
		}
		service, err := recovery.New(recovery.Config{Verifier: verifier, Delivery: delivery, Store: db, Key: key, Clock: time.Now})
		if err != nil {
			logger.Error("invalid Forgot PIN configuration", "error", err.Error())
			os.Exit(1)
		}
		logger.Info("Forgot PIN recovery is on; issue codes with the admin command", "delivery", recoveryConfig.delivery)
		options = append(options, httpapi.WithRecovery(service))
	}
	proxyConfig, err := loadBrowserProxyConfig(os.Getenv)
	if err != nil {
		logger.Error("invalid Browser VPN configuration", "error", err.Error())
		os.Exit(1)
	}
	if proxyConfig == nil {
		logger.Info("the Browser VPN is off: BROWSER_PROXY_HOST is not set")
	} else {
		options = append(options, httpapi.WithBrowserProxy(verifier, *proxyConfig, time.Now))
	}
	listenAddr := os.Getenv("LISTEN_ADDR")
	if listenAddr == "" {
		listenAddr = defaultListenAddr
	}
	listener, err := net.Listen("tcp", listenAddr)
	if err != nil {
		logger.Error("listen failed", "address", listenAddr, "error", err)
		os.Exit(1)
	}
	server := &http.Server{Handler: httpapi.NewWithRefresh(bootstrap.NewWithEmails(verifier, db, userEmails, time.Now), refresher, db.Ready, logger, options...), ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 10 * time.Second, WriteTimeout: 15 * time.Second, IdleTimeout: 60 * time.Second, MaxHeaderBytes: 16 * 1024}
	stop, stopSignals := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stopSignals()
	go func() {
		<-stop.Done()
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = server.Shutdown(ctx)
	}()
	logger.Info("listening", "address", listener.Addr().String())
	if err := server.Serve(listener); err != nil && !errors.Is(err, http.ErrServerClosed) {
		logger.Error("server stopped unexpectedly")
		os.Exit(1)
	}
}
