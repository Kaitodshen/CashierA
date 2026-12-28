package main

import (
	"net/http/httptest"
	"net/url"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestSettings(t *testing.T) {
	s := settings{URL: "https://example.supabase.co", Key: "sb_publishable_1234567890123456"}
	if !s.valid() {
		t.Fatal("valid public config refused")
	}
	s.Key = "sb_secret_1234567890123456"
	if s.valid() {
		t.Fatal("private key accepted")
	}
	s.Key = "sb_publishable_1234567890123456"
	s.URL = "https://example.supabase.co.another.com"
	if s.valid() {
		t.Fatal("unexpected URL")
	}
}
func TestPost(t *testing.T) {
	calls := 0
	d := desk{token: "test", path: filepath.Join(t.TempDir(), "desk.json"), start: func() bool { calls++; return true }, running: func() bool { return false }}
	for _, tc := range []struct {
		host, ref, csrf string
		code            int
	}{{"other", origin, "test", 403}, {addr, "https://other", "test", 403}, {addr, origin, "bad", 403}, {addr, origin, "test", 303}} {
		v := url.Values{"csrf": {tc.csrf}, "do": {"start"}}
		r := httptest.NewRequest("POST", origin+"/ipad", strings.NewReader(v.Encode()))
		r.Host = tc.host
		r.Header.Set("Origin", tc.ref)
		r.Header.Set("Content-Type", "application/x-www-form-urlencoded")
		w := httptest.NewRecorder()
		d.handler().ServeHTTP(w, r)
		if w.Code != tc.code {
			t.Fatal(w.Code)
		}
	}
	if calls != 1 || !d.s.Confirmed.IsZero() {
		t.Fatal("process start is not a refresh")
	}
}
func TestReminder(t *testing.T) {
	now := time.Now()
	for hours, title := range map[int]string{0: "Sekitar 7 hari lagi", 120: "Segera perbarui", 168: "Periksa sekarang"} {
		got, _ := reminder(now, now.Add(time.Duration(hours)*time.Hour))
		if got != title {
			t.Fatal(got)
		}
	}
}

func TestPanelAndStorage(t *testing.T) {
	d := desk{token: "test", path: filepath.Join(t.TempDir(), "desk.json"), running: func() bool { return false }}
	handler := d.handler()
	get := func(path string) *httptest.ResponseRecorder {
		req := httptest.NewRequest("GET", origin+path, nil)
		result := httptest.NewRecorder()
		handler.ServeHTTP(result, req)
		return result
	}
	if w := get("/"); w.Code != 302 || w.Header().Get("Location") != "/ipad" {
		t.Fatal("unconfigured admin")
	}
	if w := get("/ipad"); w.Code != 200 || w.Header().Get("Referrer-Policy") != "same-origin" || !strings.Contains(w.Body.String(), "Belum terdeteksi") {
		t.Fatal("local form missing")
	}
	post := func(values url.Values) int {
		values.Set("csrf", "test")
		req := httptest.NewRequest("POST", origin+"/ipad", strings.NewReader(values.Encode()))
		req.Header.Set("Origin", origin)
		req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
		result := httptest.NewRecorder()
		handler.ServeHTTP(result, req)
		return result.Code
	}
	config := url.Values{"do": {"config"}, "url": {"https://example.supabase.co"}, "key": {"sb_publishable_1234567890123456"}}
	if post(config) != 303 || !d.s.valid() {
		t.Fatal("public settings not saved")
	}
	config.Set("url", "https://another.supabase.co")
	if post(config) != 409 || d.s.URL != "https://example.supabase.co" {
		t.Fatal("project changed without clearing local data")
	}
	confirm := url.Values{"do": {"confirm"}, "when": {time.Now().Add(24 * time.Hour).Format("2006-01-02T15:04")}}
	if post(confirm) != 400 || !d.s.Confirmed.IsZero() {
		t.Fatal("future confirmation")
	}
	confirm.Set("when", time.Now().Format("2006-01-02T15:04"))
	if post(confirm) != 303 || d.s.Confirmed.IsZero() {
		t.Fatal("confirmation not recorded")
	}
	if _, err := assets.ReadFile("ui/web/index.html"); err == nil {
		w := get("/")
		if w.Code != 200 || !strings.Contains(w.Body.String(), "window.cashieraDesk=") || !strings.Contains(w.Body.String(), d.s.URL) {
			t.Fatal("embedded admin configuration")
		}
	}
}
