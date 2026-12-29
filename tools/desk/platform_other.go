//go:build !windows

package main

func altRunning() bool  { return false }
func startAlt() bool    { return false }
func openPanel(string)  {}
func openStartupFolder() {}
