// CashierA Desk serves the same Flutter admin on the Windows PC.
// The only signing software it starts is the user's installed AltServer.
package main

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	"embed"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"html/template"
	"io/fs"
	"log"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"
)

//go:embed all:ui
var assets embed.FS

const addr = "127.0.0.1:49376"
const origin = "http://" + addr

var panel = template.Must(template.ParseFS(assets, "ui/desk.html"))
var project = regexp.MustCompile(`^https://[a-z0-9-]+\.supabase\.co$`)
var publishable = regexp.MustCompile(`^sb_publishable_[a-zA-Z0-9_-]{16,}$`)
var site = regexp.MustCompile(`^[a-zA-Z0-9_-]{0,128}$`)

type settings struct {
	URL, Key, Site string
	Confirmed      time.Time
}

func (s settings) valid() bool {
	if !project.MatchString(s.URL) || !site.MatchString(s.Site) {
		return false
	}
	if publishable.MatchString(s.Key) {
		return true
	}
	parts := strings.Split(s.Key, ".")
	if len(parts) != 3 {
		return false
	}
	raw, err := base64.RawURLEncoding.DecodeString(parts[1])
	var c struct{ Role, Ref string }
	return err == nil && json.Unmarshal(raw, &c) == nil && c.Role == "anon" && s.URL == "https://"+c.Ref+".supabase.co"
}

type desk struct {
	mu          sync.Mutex
	s           settings
	path, token string
	running     func() bool
	start       func() bool
	stop        func()
}

func (d *desk) save(s settings) error {
	b, err := json.Marshal(s)
	if err != nil {
		return err
	}
	if err = os.WriteFile(d.path+".new", b, 0600); err != nil {
		return err
	}
	if err = os.Rename(d.path+".new", d.path); err != nil {
		return err
	}
	d.s = s
	return nil
}
func reminder(t, now time.Time) (string, string) {
	if t.IsZero() {
		return "Belum ada konfirmasi", "Buka AltStore di iPad dan periksa masa berlaku CashierA."
	}
	left := t.Add(7 * 24 * time.Hour).Sub(now)
	deadline := "Estimasi batas • " + t.Add(7*24*time.Hour).Local().Format("02 Jan 2006 15:04")
	if left <= 0 {
		return "Periksa sekarang", deadline
	}
	if left <= 48*time.Hour {
		return "Segera perbarui", deadline
	}
	return fmt.Sprintf("Sekitar %d hari lagi", int(left.Hours()/24)), deadline
}
func (d *desk) handler() http.Handler {
	web, _ := fs.Sub(assets, "ui/web")
	files := http.FileServerFS(web)
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Host != addr {
			http.Error(w, "Local access only", 403)
			return
		}
		w.Header().Set("X-CashierA-Desk", "1")
		w.Header().Set("X-Frame-Options", "DENY")
		w.Header().Set("Referrer-Policy", "same-origin")
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("X-Content-Type-Options", "nosniff")
		w.Header().Set("Cross-Origin-Resource-Policy", "same-origin")
		if r.URL.Path == "/ipad" {
			w.Header().Set("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'")
			d.mu.Lock()
			defer d.mu.Unlock()
			if r.Method == "POST" {
				r.Body = http.MaxBytesReader(w, r.Body, 4096)
				if r.Header.Get("Origin") != origin || r.ParseForm() != nil || subtle.ConstantTimeCompare([]byte(r.PostForm.Get("csrf")), []byte(d.token)) != 1 {
					http.Error(w, "Muat ulang halaman", 403)
					return
				}
				s := d.s
				switch r.PostForm.Get("do") {
				case "config":
					s.URL = strings.TrimSuffix(strings.TrimSpace(r.PostForm.Get("url")), "/")
					s.Key = strings.TrimSpace(r.PostForm.Get("key"))
					s.Site = strings.TrimSpace(r.PostForm.Get("site"))
					if !s.valid() {
						http.Error(w, "Periksa URL dan publishable key Supabase. Jangan gunakan service role.", 400)
						return
					}
					if d.s.URL != "" && s.URL != d.s.URL {
						http.Error(w, "Keluar dan hapus konfigurasi lokal sebelum mengganti proyek.", 409)
						return
					}
				case "confirm":
					confirmed, err := time.ParseInLocation("2006-01-02T15:04", r.PostForm.Get("when"), time.Local)
					if err != nil || confirmed.After(time.Now()) {
						http.Error(w, "Waktu konfirmasi tidak valid.", 400)
						return
					}
					s.Confirmed = confirmed
				case "stop":
					w.Header().Set("Content-Type", "text/plain; charset=utf-8")
					fmt.Fprint(w, "CashierA Desk ditutup. AltServer tetap berjalan jika sudah aktif. Tab ini bisa ditutup.")
					go d.stop()
					return
				case "startup":
					openStartupFolder()
					http.Redirect(w, r, "/ipad", 303)
					return
				case "start":
					d.start()
					http.Redirect(w, r, "/ipad", 303)
					return
				default:
					http.Error(w, "Unknown action", 400)
					return
				}
				if err := d.save(s); err != nil {
					http.Error(w, "Gagal menyimpan pengaturan.", 500)
					return
				}
				http.Redirect(w, r, "/ipad", 303)
				return
			}
			title, detail := reminder(d.s.Confirmed, time.Now())
			w.Header().Set("Content-Type", "text/html; charset=utf-8")
			if err := panel.Execute(w, map[string]any{"CSRF": d.token, "URL": d.s.URL, "Site": d.s.Site, "Running": d.running(), "Title": title, "Detail": detail, "Now": time.Now().Format("2006-01-02T15:04")}); err != nil {
				log.Print(err)
			}
			return
		}
		if r.Method != "GET" && r.Method != "HEAD" {
			http.Error(w, "Method", 405)
			return
		}
		d.mu.Lock()
		s := d.s
		d.mu.Unlock()
		if r.URL.Path == "/" {
			if !s.valid() {
				http.Redirect(w, r, "/ipad", 302)
				return
			}
			page, err := assets.ReadFile("ui/web/index.html")
			if err != nil {
				http.Error(w, "Missing admin build", 500)
				return
			}
			config, _ := json.Marshal(map[string]string{"url": s.URL, "key": s.Key, "site": s.Site})
			w.Header().Set("Content-Type", "text/html; charset=utf-8")
			fmt.Fprint(w, strings.Replace(string(page), "<body>", "<body><script>window.cashieraDesk="+string(config)+";</script>", 1))
			return
		}
		if strings.HasSuffix(r.URL.Path, ".js") {
			w.Header().Set("Content-Type", "application/javascript")
		}
		if strings.HasSuffix(r.URL.Path, ".wasm") {
			w.Header().Set("Content-Type", "application/wasm")
		}
		files.ServeHTTP(w, r)
	})
}
func main() {
	dir, err := os.UserConfigDir()
	if err != nil {
		log.Fatal(err)
	}
	dir = filepath.Join(dir, "CashierA")
	if err = os.MkdirAll(dir, 0700); err != nil {
		log.Fatal(err)
	}
	d := desk{path: filepath.Join(dir, "desk.json"), token: rand.Text(), running: altRunning, start: startAlt}
	if b, err := os.ReadFile(d.path); err == nil {
		if json.Unmarshal(b, &d.s) != nil {
			log.Fatal("Konfigurasi rusak")
		}
	}
	listener, err := net.Listen("tcp", addr)
	if err != nil {
		// Do not open an unrelated application if another service owns the port.
		client := http.Client{Timeout: 5 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
		if response, err := client.Head(origin + "/ipad"); err == nil {
			response.Body.Close()
			if response.Header.Get("X-CashierA-Desk") == "1" {
				d.start()
				openPanel()
			}
		}
		return
	}
	server := &http.Server{Handler: d.handler(), ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 10 * time.Second, IdleTimeout: 60 * time.Second}
	stopped := make(chan struct{})
	d.stop = sync.OnceFunc(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		_ = server.Shutdown(ctx)
		close(stopped)
	})
	d.start()
	go openPanel()
	go watchResume(d.start)
	if err := server.Serve(listener); err != http.ErrServerClosed {
		log.Fatal(err)
	}
	<-stopped
}

// Windows suspends timers during sleep. Compare wall-clock timestamps so that
// waking a laptop can also recheck AltServer without a new Windows sign-in.
func watchResume(start func() bool) {
	tick := time.NewTicker(30 * time.Second)
	defer tick.Stop()
	last := time.Now().Unix()
	for range tick.C {
		now := time.Now().Unix()
		if now-last > 120 {
			start()
			openPanel()
		}
		last = now
	}
}
