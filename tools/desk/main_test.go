package main

import (
	"encoding/base64"
	"net/http"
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

	// Legacy anon JWT validation: strict base64url segments & case-sensitive keys.
	anonPayload := base64.RawURLEncoding.EncodeToString([]byte(`{"role":"anon","ref":"example"}`))
	upperPayload := base64.RawURLEncoding.EncodeToString([]byte(`{"ROLE":"anon","ref":"example"}`))
	otherRefPayload := base64.RawURLEncoding.EncodeToString([]byte(`{"role":"anon","ref":"other"}`))
	s = settings{URL: "https://example.supabase.co", Key: "eyJhbGciOiJIUzI1NiJ9." + anonPayload + ".c2lnbmF0dXJl"}
	if !s.valid() {
		t.Fatal("valid legacy anon JWT refused")
	}
	s.Key = "bad!header." + anonPayload + ".<script>"
	if s.valid() {
		t.Fatal("non-base64url JWT accepted")
	}
	s.Key = "eyJhbGciOiJIUzI1NiJ9." + upperPayload + ".c2lnbmF0dXJl"
	if s.valid() {
		t.Fatal("case-insensitive ROLE claim accepted")
	}
	s.Key = "eyJhbGciOiJIUzI1NiJ9." + otherRefPayload + ".c2lnbmF0dXJl"
	if s.valid() {
		t.Fatal("mismatched ref accepted")
	}
}

func TestPostAndSessionAuth(t *testing.T) {
	calls := 0
	d := desk{
		token:       "test",
		session:     "sess-secret",
		instanceKey: "inst-key",
		path:        filepath.Join(t.TempDir(), "desk.json"),
		start:       func() bool { calls++; return true },
		running:     func() bool { return false },
	}
	h := d.handler()

	// Unauthenticated GET /ipad must be rejected.
	req := httptest.NewRequest(http.MethodGet, origin+"/ipad", nil)
	w := httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != 403 {
		t.Fatalf("expected 403 for unauthenticated GET /ipad, got %d", w.Code)
	}

	// Unsupported HTTP method on /ipad must return 405.
	req = httptest.NewRequest(http.MethodPut, origin+"/ipad", nil)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != 405 {
		t.Fatalf("expected 405 for PUT /ipad, got %d", w.Code)
	}

	// Bootstrap URL sets HttpOnly SameSite=Strict cookie and redirects to /ipad.
	req = httptest.NewRequest(http.MethodGet, origin+"/ipad?session=sess-secret", nil)
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != 303 || w.Header().Get("Location") != "/ipad" {
		t.Fatalf("expected 303 redirect on bootstrap, got %d", w.Code)
	}
	cookies := w.Result().Cookies()
	if len(cookies) != 1 || cookies[0].Name != sessionCookieName || !cookies[0].HttpOnly || cookies[0].SameSite != http.SameSiteStrictMode {
		t.Fatal("expected HttpOnly SameSite=Strict session cookie")
	}
	cookie := cookies[0]

	// Same-origin fetch/XHR scraping attempt (Sec-Fetch-Dest: empty) must be rejected.
	req = httptest.NewRequest(http.MethodGet, origin+"/ipad", nil)
	req.AddCookie(cookie)
	req.Header.Set("Sec-Fetch-Dest", "empty")
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != 403 {
		t.Fatalf("expected 403 for Sec-Fetch-Dest: empty, got %d", w.Code)
	}

	// HEAD /ipad returns HMAC proof for X-CashierA-Nonce and never leaks static header.
	req = httptest.NewRequest(http.MethodHead, origin+"/ipad", nil)
	req.Header.Set("X-CashierA-Nonce", "nonce-123")
	w = httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != 200 || w.Header().Get("X-CashierA-Proof") != instanceProof("inst-key", "nonce-123") || w.Header().Get("X-CashierA-Desk") != "" {
		t.Fatal("HMAC proof header mismatch")
	}

	for _, tc := range []struct {
		host, ref, csrf string
		withCookie      bool
		code            int
	}{
		{"other", origin, "test", true, 403},
		{addr, "https://other", "test", true, 403},
		{addr, origin, "bad", true, 403},
		{addr, origin, "test", false, 403},
		{addr, origin, "test", true, 303},
	} {
		v := url.Values{"csrf": {tc.csrf}, "do": {"start"}}
		r := httptest.NewRequest(http.MethodPost, origin+"/ipad", strings.NewReader(v.Encode()))
		r.Host = tc.host
		r.Header.Set("Origin", tc.ref)
		r.Header.Set("Content-Type", "application/x-www-form-urlencoded")
		if tc.withCookie {
			r.AddCookie(cookie)
		}
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, r)
		if rec.Code != tc.code {
			t.Fatalf("case %+v: got %d want %d", tc, rec.Code, tc.code)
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
	d := desk{
		token:       "test",
		session:     "sess-2",
		instanceKey: "inst-2",
		path:        filepath.Join(t.TempDir(), "desk.json"),
		running:     func() bool { return false },
	}
	handler := d.handler()
	cookie := &http.Cookie{Name: sessionCookieName, Value: "sess-2", Path: "/ipad"}

	get := func(path string) *httptest.ResponseRecorder {
		req := httptest.NewRequest(http.MethodGet, origin+path, nil)
		req.AddCookie(cookie)
		result := httptest.NewRecorder()
		handler.ServeHTTP(result, req)
		return result
	}
	if w := get("/"); w.Code != 302 || w.Header().Get("Location") != "/ipad" {
		t.Fatal("unconfigured admin")
	}
	if w := get("/ipad"); w.Code != 200 || w.Header().Get("Referrer-Policy") != "no-referrer" || !strings.Contains(w.Body.String(), "Belum terdeteksi") {
		t.Fatal("local form missing")
	}
	post := func(values url.Values) int {
		values.Set("csrf", "test")
		req := httptest.NewRequest(http.MethodPost, origin+"/ipad", strings.NewReader(values.Encode()))
		req.AddCookie(cookie)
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
	if w := get("/desk-config.js"); w.Code != 200 || !strings.Contains(w.Body.String(), "window.cashieraDesk=") || !strings.Contains(w.Body.String(), d.s.URL) {
		t.Fatal("external desk-config.js missing configuration")
	}
	if _, err := assets.ReadFile("ui/web/index.html"); err == nil {
		w := get("/")
		if w.Code != 200 || !strings.Contains(w.Body.String(), `src="/desk-config.js"`) || w.Header().Get("Content-Security-Policy") == "" {
			t.Fatal("embedded admin configuration or CSP missing")
		}
	}
}
