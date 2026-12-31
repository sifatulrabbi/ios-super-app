//go:build !linux

package main

// protectMemory does nothing here: the host runs in a Linux container, and other systems only build and test it.
func protectMemory() error { return nil }
