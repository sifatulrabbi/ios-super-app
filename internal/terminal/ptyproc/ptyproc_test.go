package ptyproc_test

import (
	"io"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/sifatulrabbi/ios-super-app/internal/terminal/host"
	"github.com/sifatulrabbi/ios-super-app/internal/terminal/ptyproc"
)

func start(t *testing.T, script string) host.Process {
	t.Helper()
	p, err := ptyproc.Command{Args: []string{"sh", "-c", script}, Dir: t.TempDir(), Env: os.Environ()}.Start(host.Size{Cols: 80, Rows: 24})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = p.Close() })
	return p
}

func TestReadDrainsTheOutputThenEnds(t *testing.T) {
	p := start(t, "echo first; echo last; exit 3")
	output, err := io.ReadAll(p)
	if err != nil || !strings.Contains(string(output), "last") {
		t.Fatalf("got %q, %v", output, err)
	}
	if code := p.Wait(); code != 3 {
		t.Fatalf("exit code %d", code)
	}
}

func TestCloseHangsUpAndFreesTheReader(t *testing.T) {
	p := start(t, "echo ready; exec sleep 60")
	read := make(chan struct{})
	go func() {
		defer close(read)
		_, _ = io.ReadAll(p)
	}()
	started := time.Now()
	_ = p.Close()
	select {
	case <-read:
	case <-time.After(5 * time.Second):
		t.Fatal("Read is still blocked")
	}
	if code := p.Wait(); code != 128+1 || time.Since(started) > time.Second {
		t.Fatalf("exit code %d after %s, want 129 (SIGHUP) at once", code, time.Since(started))
	}
}

func TestCloseKillsACommandThatIgnoresTheHangup(t *testing.T) {
	p := start(t, "trap '' HUP; echo ready; while :; do sleep 0.1; done")
	buffer := make([]byte, 64)
	if _, err := p.Read(buffer); err != nil {
		t.Fatal(err)
	}
	_ = p.Close()
	if code := p.Wait(); code != 128+9 {
		t.Fatalf("exit code %d, want 137 (SIGKILL)", code)
	}
}

func TestReadEndsWhenABackgroundJobKeepsTheTerminalOpen(t *testing.T) {
	p := start(t, "trap '' HUP; sleep 20 & echo done")
	started := time.Now()
	output, err := io.ReadAll(p)
	if err != nil || !strings.Contains(string(output), "done") {
		t.Fatalf("got %q, %v", output, err)
	}
	if elapsed := time.Since(started); elapsed > 5*time.Second {
		t.Fatalf("Read ended after %s", elapsed)
	}
}
