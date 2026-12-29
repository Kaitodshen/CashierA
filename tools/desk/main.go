// CashierA Desk serves the same Flutter admin on the Windows PC.
// The only signing software it starts is the user's installed AltServer.
package main

import (
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"embed"
	"encoding/base64"
	"encoding/hex"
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
const sessionCookieName = "cashiera_desk"

var panel = template.Must(template.ParseFS(assets, "ui/desk.html"))
var project = regexp.MustCompile(`^https://[a-z0-9-]+\.supabase\.co$`)
var publishable = regexp.MustCompile(`^sb_publishable_[a-zA-Z0-9_-]{16,}$`)
var legacyJWT = regexp.MustCompile(`^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$`)
var site = regexp.MustCompile(`^[a-zA-Z0-9_-]{0,128}$`)

type settings struct {
	URL, Key, Site string
	Confirmed      time.Time
}

type instanceState struct {
	InstanceKey string `json:"instance_key"`
	Session     string `json:"session"`
}

func (s settings) valid() bool {
	if !project.MatchString(s.URL) || !site.MatchString(s.Site) {
		return false
	}
	if publishable.MatchString(s.Key) {
		return true
	}
	if len(s.Key) > 2048 || !legacyJWT.MatchString(s.Key) {
		return false
	}
	parts := strings.Split(s.Key, ".")
	if len(parts) != 3 {
		return false
	}
	raw, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		return false
	}
	var claims map[string]any
	if err := json.Unmarshal(raw, &claims); err != nil {
		return false
	}
	role, _ := claims["role"].(string)
	ref, _ := claims["ref"].(string)
	return role == "anon" && ref != "" && s.URL == "https://"+ref+".supabase.co"
}

func instanceProof(key, nonce string) string {
	mac := hmac.New(sha256.New, []byte(key))
	mac.Write([]byte(nonce))
	return hex.EncodeToString(mac.Sum(nil))
}

type desk struct {
	mu             sync.Mutex
	s              settings
	path, token    string
	session        string
	instanceKey    string
	launchCooldown time.Duration
	lastLaunch     time.Time
	running        func() bool
	start          func() bool
	stop           func()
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

func (d *desk) hasSessionCookie(r *http.Request) bool {
	if d.session == "" {
		return false
	}
	c, err := r.Cookie(sessionCookieName)
	if err != nil {
		return false
	}
	return subtle.ConstantTimeCompare([]byte(c.Value), []byte(d.session)) == 1
}

func (d *desk) allowLaunch() bool {
	if d.launchCooldown <= 0 {
		return true
	}
	now := time.Now()
	if !d.lastLaunch.IsZero() && now.Sub(d.lastLaunch) < d.launchCooldown {
		return false
	}
	d.lastLaunch = now
	return true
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

func appCSP(s settings) string {
	connect := "'self' https://challenges.cloudflare.com"
	if s.valid() {
		ws := "wss://" + strings.TrimPrefix(s.URL, "https://")
		connect += " " + s.URL + " " + ws
	}
	return "default-src 'self'; script-src 'self' 'wasm-unsafe-eval' https://www.gstatic.com https://challenges.cloudflare.com; frame-src https://challenges.cloudflare.com; style-src 'self' 'unsafe-inline' https://fonts.googleapis.com; font-src 'self' data: https://fonts.gstatic.com; img-src 'self' data: blob: https:; connect-src " + connect + "; worker-src 'self' blob:; object-src 'none'; base-uri 'self'; form-action 'self'; frame-ancestors 'none'"
}

func (d *desk) handler() http.Handler {
	web, _ := fs.Sub(assets, "ui/web")
	files := http.FileServerFS(web)
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Host != addr {
			http.Error(w, "Local access only", 403)
			return
		}
		w.Header().Set("X-Frame-Options", "DENY")
		w.Header().Set("Referrer-Policy", "no-referrer")
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("X-Content-Type-Options", "nosniff")
		w.Header().Set("Cross-Origin-Resource-Policy", "same-origin")
		if r.URL.Path == "/ipad" {
			w.Header().Set("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'")
			switch r.Method {
			case http.MethodHead:
				nonce := r.Header.Get("X-CashierA-Nonce")
				if nonce != "" && len(nonce) <= 128 && d.instanceKey != "" {
					w.Header().Set("X-CashierA-Proof", instanceProof(d.instanceKey, nonce))
				}
				w.WriteHeader(http.StatusOK)
				return
			case http.MethodGet:
				if r.Header.Get("Sec-Fetch-Mode") == "cors" || r.Header.Get("Sec-Fetch-Dest") == "empty" {
					http.Error(w, "Forbidden", 403)
					return
				}
				if d.session != "" {
					if q := r.URL.Query().Get("session"); q != "" && subtle.ConstantTimeCompare([]byte(q), []byte(d.session)) == 1 {
						http.SetCookie(w, &http.Cookie{
							Name:     sessionCookieName,
							Value:    d.session,
							Path:     "/ipad",
							HttpOnly: true,
							SameSite: http.SameSiteStrictMode,
						})
						http.Redirect(w, r, "/ipad", http.StatusSeeOther)
						return
					}
					if !d.hasSessionCookie(r) {
						http.Error(w, "Sesi lokal tidak valid. Buka ulang CashierA Desk.", 403)
						return
					}
				}
				d.mu.Lock()
				s := d.s
				tok := d.token
				runningFn := d.running
				d.mu.Unlock()
				running := false
				if runningFn != nil {
					running = runningFn()
				}
				title, detail := reminder(s.Confirmed, time.Now())
				w.Header().Set("Content-Type", "text/html; charset=utf-8")
				if err := panel.Execute(w, map[string]any{"CSRF": tok, "URL": s.URL, "Site": s.Site, "Running": running, "Title": title, "Detail": detail, "Now": time.Now().Format("2006-01-02T15:04")}); err != nil {
					log.Print(err)
				}
				return
			case http.MethodPost:
				if d.session != "" && !d.hasSessionCookie(r) {
					http.Error(w, "Sesi lokal tidak valid. Buka ulang CashierA Desk.", 403)
					return
				}
				fetchSite := r.Header.Get("Sec-Fetch-Site")
				if fetchSite != "" && fetchSite != "same-origin" {
					http.Error(w, "Muat ulang halaman", 403)
					return
				}
				r.Body = http.MaxBytesReader(w, r.Body, 4096)
				if r.Header.Get("Origin") != origin || r.ParseForm() != nil || subtle.ConstantTimeCompare([]byte(r.PostForm.Get("csrf")), []byte(d.token)) != 1 {
					http.Error(w, "Muat ulang halaman", 403)
					return
				}
				action := r.PostForm.Get("do")
				switch action {
				case "stop":
					w.Header().Set("Content-Type", "text/plain; charset=utf-8")
					fmt.Fprint(w, "CashierA Desk ditutup. AltServer tetap berjalan jika sudah aktif. Tab ini bisa ditutup.")
					if d.stop != nil {
						go d.stop()
					}
					return
				case "startup":
					d.mu.Lock()
					ok := d.allowLaunch()
					d.mu.Unlock()
					if !ok {
						http.Error(w, "Terlalu cepat. Coba beberapa detik lagi.", 429)
						return
					}
					openStartupFolder()
					http.Redirect(w, r, "/ipad", 303)
					return
				case "start":
					d.mu.Lock()
					ok := d.allowLaunch()
					startFn := d.start
					d.mu.Unlock()
					if !ok {
						http.Error(w, "Terlalu cepat. Coba beberapa detik lagi.", 429)
						return
					}
					if startFn != nil {
						startFn()
					}
					http.Redirect(w, r, "/ipad", 303)
					return
				case "config":
					d.mu.Lock()
					defer d.mu.Unlock()
					s := d.s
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
					if err := d.save(s); err != nil {
						http.Error(w, "Gagal menyimpan pengaturan.", 500)
						return
					}
					http.Redirect(w, r, "/ipad", 303)
					return
				case "confirm":
					confirmed, err := time.ParseInLocation("2006-01-02T15:04", r.PostForm.Get("when"), time.Local)
					if err != nil || confirmed.After(time.Now()) {
						http.Error(w, "Waktu konfirmasi tidak valid.", 400)
						return
					}
					d.mu.Lock()
					defer d.mu.Unlock()
					s := d.s
					s.Confirmed = confirmed
					if err := d.save(s); err != nil {
						http.Error(w, "Gagal menyimpan pengaturan.", 500)
						return
					}
					http.Redirect(w, r, "/ipad", 303)
					return
				default:
					http.Error(w, "Unknown action", 400)
					return
				}
			default:
				http.Error(w, "Method", 405)
				return
			}
		}
		if r.Method != http.MethodGet && r.Method != http.MethodHead {
			http.Error(w, "Method", 405)
			return
		}
		d.mu.Lock()
		s := d.s
		d.mu.Unlock()
		w.Header().Set("Content-Security-Policy", appCSP(s))
		if r.URL.Path == "/desk-config.js" {
			if !s.valid() {
				http.Error(w, "Not configured", 404)
				return
			}
			config, _ := json.Marshal(map[string]string{"url": s.URL, "key": s.Key, "site": s.Site})
			w.Header().Set("Content-Type", "application/javascript; charset=utf-8")
			fmt.Fprint(w, "window.cashieraDesk="+string(config)+";")
			return
		}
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
			w.Header().Set("Content-Type", "text/html; charset=utf-8")
			fmt.Fprint(w, strings.Replace(string(page), "<body>", `<body><script src="/desk-config.js"></script>`, 1))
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

func verifyRunningInstance(instancePath string) (string, bool) {
	b, err := os.ReadFile(instancePath)
	if err != nil {
		return "", false
	}
	var inst instanceState
	if json.Unmarshal(b, &inst) != nil || inst.InstanceKey == "" || inst.Session == "" {
		return "", false
	}
	nonce := rand.Text()
	client := http.Client{
		Timeout:       5 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	req, err := http.NewRequest(http.MethodHead, origin+"/ipad", nil)
	if err != nil {
		return "", false
	}
	req.Header.Set("X-CashierA-Nonce", nonce)
	resp, err := client.Do(req)
	if err != nil {
		return "", false
	}
	resp.Body.Close()
	want := instanceProof(inst.InstanceKey, nonce)
	if subtle.ConstantTimeCompare([]byte(resp.Header.Get("X-CashierA-Proof")), []byte(want)) != 1 {
		return "", false
	}
	return inst.Session, true
}

func writeInstanceState(instancePath string, inst instanceState) error {
	b, err := json.Marshal(inst)
	if err != nil {
		return err
	}
	if err := os.WriteFile(instancePath+".new", b, 0600); err != nil {
		return err
	}
	return os.Rename(instancePath+".new", instancePath)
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
	instancePath := filepath.Join(dir, "instance.key")
	d := desk{
		path:           filepath.Join(dir, "desk.json"),
		token:          rand.Text(),
		session:        rand.Text(),
		instanceKey:    rand.Text(),
		launchCooldown: 3 * time.Second,
		running:        altRunning,
		start:          startAlt,
	}
	if b, err := os.ReadFile(d.path); err == nil {
		if json.Unmarshal(b, &d.s) != nil {
			log.Fatal("Konfigurasi rusak")
		}
	}
	listener, err := net.Listen("tcp", addr)
	if err != nil {
		// Only open the panel if the process holding the port proves it is
		// this Windows user's real CashierA Desk instance.
		if session, ok := verifyRunningInstance(instancePath); ok {
			d.start()
			openPanel(origin + "/ipad?session=" + session)
		}
		return
	}
	if err := writeInstanceState(instancePath, instanceState{InstanceKey: d.instanceKey, Session: d.session}); err != nil {
		log.Fatal(err)
	}
	defer os.Remove(instancePath)

	panelURL := origin + "/ipad?session=" + d.session
	server := &http.Server{Handler: d.handler(), ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 10 * time.Second, IdleTimeout: 60 * time.Second}
	stopped := make(chan struct{})
	d.stop = sync.OnceFunc(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		_ = server.Shutdown(ctx)
		close(stopped)
	})
	d.start()
	go openPanel(panelURL)
	go watchResume(d.start, panelURL)
	if err := server.Serve(listener); err != http.ErrServerClosed {
		log.Fatal(err)
	}
	<-stopped
}

// Windows suspends timers during sleep. Compare wall-clock timestamps so that
// waking a laptop can also recheck AltServer without a new Windows sign-in.
func watchResume(start func() bool, panelURL string) {
	tick := time.NewTicker(30 * time.Second)
	defer tick.Stop()
	last := time.Now().Unix()
	for range tick.C {
		now := time.Now().Unix()
		if now-last > 120 {
			start()
			openPanel(panelURL)
		}
		last = now
	}
}
