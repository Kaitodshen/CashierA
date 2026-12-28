package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
)

func system(name string, args ...string) *exec.Cmd {
	cmd := exec.Command(filepath.Join(os.Getenv("SystemRoot"), "System32", name), args...)
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true}
	return cmd
}
func altRunning() bool {
	out, err := system("tasklist.exe", "/FI", "IMAGENAME eq AltServer.exe", "/FO", "CSV", "/NH").Output()
	return err == nil && strings.Contains(strings.ToLower(string(out)), `"altserver.exe"`)
}
func startAlt() bool {
	if altRunning() {
		return true
	}
	for _, env := range []string{"ProgramFiles", "ProgramFiles(x86)"} {
		root := os.Getenv(env)
		if !filepath.IsAbs(root) {
			continue
		}
		for _, parts := range []string{"AltServer", "AltStore"} {
			path := filepath.Join(root, parts, "AltServer.exe")
			if info, err := os.Stat(path); err == nil && info.Mode().IsRegular() {
				cmd := exec.Command(path)
				cmd.Dir = filepath.Dir(path)
				if cmd.Start() == nil {
					go cmd.Wait()
					return true
				}
			}
		}
	}
	return false
}
func openPanel() { _ = system("rundll32.exe", "url.dll,FileProtocolHandler", origin+"/ipad").Run() }

func openStartupFolder() {
	path := filepath.Join(os.Getenv("SystemRoot"), "explorer.exe")
	if filepath.IsAbs(path) {
		cmd := exec.Command(path, "shell:startup")
		if cmd.Start() == nil {
			go cmd.Wait()
		}
	}
}
