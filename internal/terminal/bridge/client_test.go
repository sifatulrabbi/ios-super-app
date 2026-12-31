package bridge_test

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"strings"
	"testing"

	"github.com/sifatulrabbi/ios-super-app/internal/terminal"
	"github.com/sifatulrabbi/ios-super-app/internal/terminal/bridge"
)

func TestAnInterruptedCallIsNotBlamedOnTheHost(t *testing.T) {
	socket := socketPath(t)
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

func TestACallThatIsTooBigIsRefusedBeforeItReachesTheApp(t *testing.T) {
	socket := socketPath(t)
	listener, err := bridge.Listen(socket)
	if err != nil {
		t.Fatal(err)
	}
	var reached int // calls are made one at a time
	server := &http.Server{Handler: bridge.Handler(fakeApp{call: func(_ context.Context, _ string, input json.RawMessage) (json.RawMessage, error) {
		reached = len(input)
		return json.RawMessage(`{}`), nil
	}})}
	go func() { _ = server.Serve(listener) }()
	t.Cleanup(func() { _ = server.Close() })
	client := bridge.NewClient(socket)

	const limit, name = 64 << 10, "notes.create-note.v1"
	// "<" would take six bytes in Go's default encoding.
	fits := json.RawMessage(`"` + strings.Repeat("<", limit-len(name)-2) + `"`)
	if _, err := client.Call(t.Context(), name, fits); err != nil || reached != len(fits) {
		t.Fatalf("a call of exactly the limit: %v, the app got %d bytes", err, reached)
	}
	reached = 0
	for _, size := range []int{limit - len(name) - 1, 8 << 20} { // one byte over the limit, and more than the host reads
		input := json.RawMessage(`"` + strings.Repeat("a", size) + `"`)
		_, err := client.Call(t.Context(), name, input)
		var callError *terminal.Error
		if !errors.As(err, &callError) || callError.Code != bridge.CodeInvalidRequest || !strings.Contains(callError.Message, "64 KiB") {
			t.Fatalf("%d bytes: got %v", size, err)
		}
	}
	if reached != 0 {
		t.Fatalf("the app got a refused call of %d bytes", reached)
	}
	if got := post(answer(`{}`, nil), `{"capability":"x","input":"`+strings.Repeat("a", limit)+`"}`); got.Code != http.StatusRequestEntityTooLarge {
		t.Fatalf("status %d", got.Code)
	}
}
