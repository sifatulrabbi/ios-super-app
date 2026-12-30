package main

import (
	"slices"
	"testing"
)

func TestTheShellGetsTheBridgeAndItsTerminalType(t *testing.T) {
	got := shellEnv([]string{"HOME=/home/agent", "OPENROUTER_API_KEY=key", "TERM=dumb", "SUPERAPP_BRIDGE=/old"}, "/run/bridge.sock")
	want := []string{"HOME=/home/agent", "OPENROUTER_API_KEY=key", "TERM=xterm-256color", "SUPERAPP_BRIDGE=/run/bridge.sock"}
	if !slices.Equal(got, want) {
		t.Fatalf("got %v, want %v", got, want)
	}
}
