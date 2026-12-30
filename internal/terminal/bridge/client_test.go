package bridge_test

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"testing"

	"github.com/sifatulrabbi/ios-super-app/internal/terminal"
	"github.com/sifatulrabbi/ios-super-app/internal/terminal/bridge"
)

func TestAnInterruptedCallIsNotBlamedOnTheHost(t *testing.T) {
	dir, err := os.MkdirTemp("/tmp", "br") // a short path, for the Unix socket
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	socket := filepath.Join(dir, "bridge.sock")
	listener, err := bridge.Listen(socket)
	if err != nil {
		t.Fatal(err)
	}
	ctx, interrupt := context.WithCancel(t.Context())
	server := &http.Server{Handler: http.HandlerFunc(func(_ http.ResponseWriter, r *http.Request) {
		interrupt() // the host has the call and has not answered
		<-r.Context().Done()
	})}
	go func() { _ = server.Serve(listener) }()
	t.Cleanup(func() { _ = server.Close() })

	_, err = bridge.NewClient(socket).Call(ctx, "browser.click.v1", json.RawMessage("{}"))
	var callError *terminal.Error
	if !errors.As(err, &callError) || callError.Code != bridge.CodeInterrupted {
		t.Fatalf("got %v", err)
	}
}
