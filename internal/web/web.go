// Package web is the GUI: a page (ui/) and the JSON API under it. It only
// translates between HTTP and core.
package web

import (
	"context"
	"crypto/subtle"
	"embed"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net/http"
	"os"
	"time"

	"github.com/TanGentleman/pi-container/internal/core"
)

//go:embed ui
var ui embed.FS

// Handler serves the page to anyone who asks and the API only to requests
// with the token in a header, which no other website or account can send.
func Handler(c *core.Core, token string) http.Handler {
	api := http.NewServeMux()
	handle := func(pattern string, f func(*http.Request) (any, error)) {
		api.HandleFunc(pattern, func(w http.ResponseWriter, r *http.Request) {
			v, err := f(r)
			if err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			body, err := json.Marshal(v)
			if err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			w.Header().Set("Content-Type", "application/json")
			w.Write(body)
		})
	}

	handle("GET /api/state", func(r *http.Request) (any, error) { return state(r.Context(), c) })
	handle("GET /api/runs/{id}/egress", func(r *http.Request) (any, error) { return c.Egress(r.PathValue("id")) })
	handle("DELETE /api/boxes/{id}", func(r *http.Request) (any, error) {
		return nil, c.Backend.Stop(r.Context(), r.PathValue("id"))
	})
	handle("POST /api/boxes", func(r *http.Request) (any, error) {
		var o struct{ Profile, Dir, Session string }
		if err := json.NewDecoder(r.Body).Decode(&o); err != nil {
			return nil, err
		}
		return nil, openTerminal(c.Home, o.Profile, o.Dir, o.Session)
	})
	handle("GET /api/config", func(*http.Request) (any, error) { return c.Config() })
	handle("PUT /api/config", func(r *http.Request) (any, error) {
		body, err := io.ReadAll(r.Body)
		if err != nil {
			return nil, err
		}
		return nil, c.SetConfig(body)
	})
	handle("POST /api/profiles/{name}/allow", func(r *http.Request) (any, error) {
		host, err := io.ReadAll(r.Body)
		if err != nil {
			return nil, err
		}
		return nil, c.Allow(r.PathValue("name"), string(host))
	})
	handle("PUT /api/secrets/{name}", func(r *http.Request) (any, error) {
		value, err := io.ReadAll(r.Body)
		if err != nil {
			return nil, err
		}
		return nil, c.SetSecret(r.PathValue("name"), string(value))
	})
	handle("DELETE /api/images/{name}", func(r *http.Request) (any, error) {
		return nil, c.RemoveImage(r.Context(), r.PathValue("name"))
	})
	api.HandleFunc("POST /api/images/{name}/build", func(w http.ResponseWriter, r *http.Request) {
		if err := c.BuildImage(r.Context(), r.PathValue("name"), flushWriter{w}); err != nil {
			fmt.Fprintf(w, "\nbuild failed: %v\n", err)
		}
	})
	handle("GET /api/sessions", func(*http.Request) (any, error) { return c.Sessions() })
	handle("DELETE /api/sessions/{path...}", func(r *http.Request) (any, error) {
		return nil, c.DeleteSession(r.PathValue("path"))
	})
	api.HandleFunc("GET /api/sessions/{path...}", func(w http.ResponseWriter, r *http.Request) {
		data, err := c.ReadSession(r.PathValue("path"))
		if err != nil {
			http.Error(w, err.Error(), http.StatusNotFound)
			return
		}
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		w.Write(data)
	})

	mux := http.NewServeMux()
	mux.HandleFunc("/api/", func(w http.ResponseWriter, r *http.Request) {
		if subtle.ConstantTimeCompare([]byte(r.Header.Get("X-Pic-Token")), []byte(token)) != 1 {
			http.Error(w, "open the address that `pic ui` prints", http.StatusUnauthorized)
			return
		}
		api.ServeHTTP(w, r)
	})
	files, _ := fs.Sub(ui, "ui")
	mux.Handle("/", http.FileServerFS(files))
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		// Transcripts and hosts come from inside boxes: never run any of it.
		w.Header().Set("Content-Security-Policy", "default-src 'self'; frame-ancestors 'none'")
		w.Header().Set("X-Content-Type-Options", "nosniff")
		mux.ServeHTTP(w, r)
	})
}

// state is everything the page shows except transcripts and egress logs.
func state(ctx context.Context, c *core.Core) (any, error) {
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	cfg, err := c.Config()
	if err != nil {
		return nil, err
	}
	missing, err := c.MissingSecrets()
	if err != nil {
		return nil, err
	}
	runs, err := c.Runs()
	if err != nil {
		return nil, err
	}
	out := map[string]any{"home": c.Home, "homeIsSet": os.Getenv("PIC_HOME") != "", "config": cfg, "missingSecrets": missing, "runs": runs}
	// The page still works when the backend is down, and says so.
	boxes, err := c.Backend.Boxes(ctx)
	images, err2 := c.Images(ctx)
	if err = errors.Join(err, err2); err != nil {
		out["backendError"] = err.Error()
	}
	out["boxes"], out["images"] = boxes, images
	return out, nil
}

// flushWriter sends build output to the page as it appears.
type flushWriter struct{ http.ResponseWriter }

func (w flushWriter) Write(p []byte) (int, error) {
	n, err := w.ResponseWriter.Write(p)
	http.NewResponseController(w.ResponseWriter).Flush()
	return n, err
}
