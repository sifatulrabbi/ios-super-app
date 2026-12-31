package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func TestTheEntrypointSeedsOnceAndNeverOverwrites(t *testing.T) {
	script, err := os.ReadFile("../../docker/terminal/entrypoint.sh")
	if err != nil {
		t.Fatal(err)
	}
	const installed = "/usr/local/share/superapp"
	if !strings.Contains(string(script), installed) {
		t.Fatalf("the script no longer reads its defaults from %s", installed)
	}
	dir := t.TempDir()
	home, defaults, bin := filepath.Join(dir, "home"), filepath.Join(dir, "defaults"), filepath.Join(dir, "bin")
	write := func(path, content string, mode os.FileMode) {
		if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(content), mode); err != nil {
			t.Fatal(err)
		}
	}
	write(filepath.Join(defaults, "opencode.json"), "settings", 0o600)
	write(filepath.Join(defaults, "agent-instructions.md"), "instructions", 0o600)
	write(filepath.Join(bin, "terminal-host"), "#!/bin/sh\n", 0o700)
	edited := filepath.Join(home, ".claude", "CLAUDE.md")
	write(edited, "mine", 0o600)

	command := exec.Command("/bin/sh", "-c", strings.NewReplacer(installed, defaults, "/usr/local/bin/", bin+"/").Replace(string(script)))
	command.Env = []string{"HOME=" + home, "PATH=" + bin + ":/usr/bin:/bin"}
	if output, err := command.CombinedOutput(); err != nil {
		t.Fatalf("%v: %s", err, output)
	}
	for path, want := range map[string]string{
		".config/opencode/opencode.json": "settings",
		".config/opencode/AGENTS.md":     "instructions",
		".codex/AGENTS.md":               "instructions",
		".claude/CLAUDE.md":              "mine",
	} {
		if got, err := os.ReadFile(filepath.Join(home, path)); err != nil || string(got) != want {
			t.Errorf("%s: got %q, %v", path, got, err)
		}
	}
}
