package main

import (
	"fmt"

	"golang.org/x/sys/unix"
)

// protectMemory makes this process non-dumpable, so other processes of the same user cannot read its memory
// through /proc or ptrace. The programs it starts are not affected.
func protectMemory() error {
	if err := unix.Prctl(unix.PR_SET_DUMPABLE, 0, 0, 0, 0); err != nil {
		return fmt.Errorf("could not protect the process memory: %w", err)
	}
	return nil
}
