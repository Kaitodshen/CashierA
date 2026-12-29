package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
)

func system(name string, args ...string) *exec.Cmd {
	root := os.Getenv("SystemRoot")
	if !filepath.IsAbs(root) {
		return nil
	}
	cmd := exec.Command(filepath.Join(root, "System32", name), args...)
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true}
	return cmd
}

func altRunning() bool {
	cmd := system("tasklist.exe", "/FI", "IMAGENAME eq AltServer.exe", "/FO", "CSV", "/NH")
	if cmd == nil {
		return false
	}
	out, err := cmd.Output()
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
			info, err := os.Lstat(path)
			if err == nil && info.Mode()&os.ModeSymlink == 0 && info.Mode().IsRegular() {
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

func openPanel(panelURL string) {
	if cmd := system("rundll32.exe", "url.dll,FileProtocolHandler", panelURL); cmd != nil {
		_ = cmd.Run()
	}
}

func openStartupFolder() {
	root := os.Getenv("SystemRoot")
	if !filepath.IsAbs(root) {
		return
	}
	path := filepath.Join(root, "explorer.exe")
	cmd := exec.Command(path, "shell:startup")
	if cmd.Start() == nil {
		go cmd.Wait()
	}
}
