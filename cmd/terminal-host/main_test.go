package main

import (
	"slices"
	"testing"
)

func TestTheShellGetsTheBridgeButNotTheToken(t *testing.T) {
	got := shellEnv([]string{"HOME=/home/agent", "TERMINAL_TOKEN=secret", "OPENROUTER_API_KEY=key", "TERM=dumb"}, "/run/bridge.sock")
	want := []string{"HOME=/home/agent", "OPENROUTER_API_KEY=key", "TERM=xterm-256color", "SUPERAPP_BRIDGE=/run/bridge.sock"}
	if !slices.Equal(got, want) {
		t.Fatalf("got %d entries, want %v", len(got), want)
	}
}
