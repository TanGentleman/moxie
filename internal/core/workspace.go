package core

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"
)

// workspace resolves the folder a box will share, read-write, and refuses one
// that holds secrets or pic's own state.
func (c *Core) workspace(dir string) (string, error) {
	dir, err := filepath.Abs(dir)
	if err != nil {
		return "", err
	}
	if dir, err = filepath.EvalSymlinks(dir); err != nil {
		return "", err
	}
	if info, err := os.Stat(dir); err != nil || !info.IsDir() {
		return "", fmt.Errorf("%s is not a folder", dir)
	}
	if strings.Contains(dir, ":") {
		return "", fmt.Errorf("cannot share %s: its path has a colon", dir)
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	if inside(home, dir) {
		return "", fmt.Errorf("refusing to share %s, which holds your home folder; pick a project", dir)
	}
	private := []string{c.Home}
	for _, name := range []string{".ssh", ".aws", ".gnupg", ".kube", ".docker", ".config", "Library"} {
		private = append(private, filepath.Join(home, name))
	}
	for _, p := range private {
		if inside(dir, p) || inside(p, dir) {
			return "", fmt.Errorf("refusing to share %s, which overlaps %s", dir, p)
		}
	}
	return dir, nil
}

// inside reports whether path is parent or below it. It compares files, not
// names, so a Mac's case-insensitive paths cannot fool it.
func inside(path, parent string) bool {
	want, err := os.Stat(parent)
	if err != nil {
		return false
	}
	for {
		if info, err := os.Stat(path); err == nil && os.SameFile(info, want) {
			return true
		}
		up := filepath.Dir(path)
		if up == path {
			return false
		}
		path = up
	}
}

var notSlug = regexp.MustCompile(`[^a-z0-9]+`)

func slug(dir string) string {
	s := strings.Trim(notSlug.ReplaceAllString(strings.ToLower(filepath.Base(dir)), "-"), "-")
	return strings.TrimRight(s[:min(len(s), 20)], "-")
}

// folderID names a project's session folder: readable, and unique per path.
func folderID(dir string) string {
	sum := sha256.Sum256([]byte(dir))
	return slug(dir) + "-" + hex.EncodeToString(sum[:4])
}
