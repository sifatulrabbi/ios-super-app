// Command superapp lets a program in the terminal container, usually an AI agent, control the connected app.
// `superapp help` lists every command.
package main

import (
	"context"
	"fmt"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/sifatulrabbi/ios-super-app/internal/terminal/bridge"
	"github.com/sifatulrabbi/ios-super-app/internal/terminal/cli"
)

func main() {
	home, err := os.UserHomeDir()
	if err != nil {
		fmt.Fprintln(os.Stderr, "error: HOME is not set")
		os.Exit(1)
	}
	socket := os.Getenv(bridge.EnvVar)
	if socket == "" {
		socket = bridge.DefaultSocket(home)
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	os.Exit(cli.Run(ctx, os.Args[1:], cli.Env{
		App: bridge.NewClient(socket), Stdin: os.Stdin, Stdout: os.Stdout, Stderr: os.Stderr, Home: home, Now: time.Now,
	}))
}
