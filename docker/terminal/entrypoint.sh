#!/bin/sh
# Seeds the home volume with the agents' defaults, then runs terminal-host. A file that exists is never touched.
set -eu
umask 077
defaults=/usr/local/share/superapp

seed() {
	if [ -e "$2" ] || [ -L "$2" ]; then return; fi
	mkdir -p "$(dirname "$2")"
	cp "$1" "$2"
}

mkdir -p "$HOME/workspace"
seed "$defaults/opencode.json" "$HOME/.config/opencode/opencode.json"
seed "$defaults/agent-instructions.md" "$HOME/.config/opencode/AGENTS.md"
seed "$defaults/agent-instructions.md" "$HOME/.claude/CLAUDE.md"
seed "$defaults/agent-instructions.md" "$HOME/.codex/AGENTS.md"

umask 022
exec /usr/local/bin/terminal-host
