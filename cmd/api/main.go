package main

import (
	"context"
	"errors"
	"log/slog"
	"net"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/sifatulrabbi/ios-super-app/internal/bootstrap"
	"github.com/sifatulrabbi/ios-super-app/internal/httpapi"
	"github.com/sifatulrabbi/ios-super-app/internal/store/sqlite"
	"github.com/sifatulrabbi/ios-super-app/internal/workos"
)

func main() {
	logger := slog.New(slog.NewJSONHandler(os.Stdout, nil))
	path := os.Getenv("DATABASE_PATH")
	clientID := os.Getenv("WORKOS_CLIENT_ID")
	apiKey := os.Getenv("WORKOS_API_KEY")
	issuer := os.Getenv("WORKOS_ISSUER")
	jwksURL := os.Getenv("WORKOS_JWKS_URL")
	if path == "" || clientID == "" || apiKey == "" || issuer == "" || jwksURL == "" {
		logger.Error("DATABASE_PATH, WORKOS_CLIENT_ID, WORKOS_API_KEY, WORKOS_ISSUER, and WORKOS_JWKS_URL are required")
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
	verifier, err := workos.NewVerifier(workos.Config{JWKSURL: jwksURL, Issuer: issuer, ClientID: clientID, Clock: time.Now})
	if err != nil {
		logger.Error("invalid WorkOS configuration")
		os.Exit(1)
	}
	refresher, err := workos.NewRefresher(clientID, apiKey)
	if err != nil {
		logger.Error("invalid WorkOS refresh configuration")
		os.Exit(1)
	}
	listenAddr := os.Getenv("LISTEN_ADDR")
	if listenAddr == "" {
		listenAddr = "127.0.0.1:8435"
	}
	listener, err := net.Listen("tcp", listenAddr)
	if err != nil {
		logger.Error("listen failed", "address", listenAddr, "error", err)
		os.Exit(1)
	}
	server := &http.Server{Handler: httpapi.NewWithRefresh(bootstrap.New(verifier, db, time.Now), refresher, db.Ready, logger), ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 10 * time.Second, WriteTimeout: 15 * time.Second, IdleTimeout: 60 * time.Second, MaxHeaderBytes: 16 * 1024}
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
