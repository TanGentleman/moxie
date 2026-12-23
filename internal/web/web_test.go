package web

import (
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"moxie/internal/core"
)

// The token is all that keeps other websites, other accounts and boxes from
// the config and the keys.
func TestAPINeedsTheToken(t *testing.T) {
	home := t.TempDir()
	t.Setenv("MOXIE_HOME", home)
	c, err := core.Open(nil)
	if err != nil {
		t.Fatal(err)
	}
	before, _ := os.ReadFile(filepath.Join(home, "config.json"))
	h := Handler(c, "right")
	call := func(method, path, token string) *httptest.ResponseRecorder {
		r := httptest.NewRequest(method, path, strings.NewReader("a.com"))
		if token != "" {
			r.Header.Set("X-Moxie-Token", token)
		}
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		return w
	}
	for _, route := range []string{
		"GET /api/state", "GET /api/config", "PUT /api/config", "PUT /api/secrets/A", "POST /api/profiles/default/allow",
		"POST /api/boxes", "DELETE /api/boxes/x", "GET /api/runs/x/egress", "POST /api/images/pi/build", "DELETE /api/images/pi",
		"GET /api/sessions", "GET /api/sessions/a/b.jsonl", "DELETE /api/sessions/a/b.jsonl",
	} {
		method, path, _ := strings.Cut(route, " ")
		for _, token := range []string{"", "wrong", "righ", "rightt"} {
			if w := call(method, path, token); w.Code != http.StatusUnauthorized {
				t.Errorf("%s with token %q answered %d", route, token, w.Code)
			}
		}
	}
	if after, _ := os.ReadFile(filepath.Join(home, "config.json")); string(after) != string(before) {
		t.Error("a refused request changed the config")
	}
	if _, err := os.Stat(filepath.Join(home, "secrets.env")); err == nil {
		t.Error("a refused request stored a key")
	}
	if w := call("GET", "/api/config", "right"); w.Code != http.StatusOK {
		t.Errorf("with the token: %d %s", w.Code, w.Body)
	}
	if w := call("GET", "/", ""); w.Code != http.StatusOK || !strings.Contains(w.Header().Get("Content-Security-Policy"), "default-src 'self'") {
		t.Errorf("the page: %d %v", w.Code, w.Header())
	}
}
