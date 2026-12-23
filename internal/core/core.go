// Package core is what pic does. The CLI (cmd/pic) and the GUI (internal/web)
// are two faces over it and hold no logic of their own.
//
// All state is plain files in Home, so the two never need to talk:
//
//	config.json         profiles and services                 config.go
//	secrets.env         keys, mode 0600                       secrets.go
//	images/*.Dockerfile extra image lines                     image.go
//	agent/              your Pi extensions, skills, AGENTS.md  run.go
//	sessions/FOLDER/    Pi's transcripts, one dir per project session.go
//	runs/BOX/           what each box was given and asked for run.go
package core

import (
	_ "embed"
	"errors"
	"io/fs"
	"os"
	"path/filepath"

	"github.com/TanGentleman/pi-container/internal/backend"
)

type Core struct {
	Home    string
	Backend backend.Backend
}

//go:embed files/config.json
var defaultConfig []byte

// Open prepares Home (PIC_HOME, or ~/.pic), writing the default config if there is none.
func Open(b backend.Backend) (*Core, error) {
	home := os.Getenv("PIC_HOME")
	if home == "" {
		user, err := os.UserHomeDir()
		if err != nil {
			return nil, err
		}
		home = filepath.Join(user, ".pic")
	}
	home, err := filepath.Abs(home)
	if err != nil {
		return nil, err
	}
	c := &Core{Home: home, Backend: b}
	for _, dir := range []string{"images", "agent", "sessions", "runs"} {
		if err := os.MkdirAll(c.path(dir), 0o700); err != nil {
			return nil, err
		}
	}
	if err := os.Chmod(home, 0o700); err != nil { // the proxy sockets rely on it
		return nil, err
	}
	if _, err := os.Stat(c.path("config.json")); errors.Is(err, fs.ErrNotExist) {
		return c, writeFile(c.path("config.json"), defaultConfig)
	}
	return c, nil
}

func (c *Core) path(elem ...string) string {
	return filepath.Join(append([]string{c.Home}, elem...)...)
}

// writeFile replaces a file in one step, so a reader never sees half of it.
func writeFile(path string, data []byte) error {
	tmp, err := os.CreateTemp(filepath.Dir(path), ".tmp-") // mode 0600
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	_, err = tmp.Write(data)
	if err = errors.Join(err, tmp.Close()); err != nil {
		return err
	}
	return os.Rename(tmp.Name(), path)
}
