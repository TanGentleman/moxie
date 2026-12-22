package core

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"slices"
	"strings"
	"time"
)

// Session summarises one of Pi's transcripts. Pi writes them straight to
// sessions/FOLDER/*.jsonl on the host, so they outlive every box.
//
// A box can write to its session folder, so a file there may be hostile. All
// access goes through os.Root, which a symlink cannot lead out of.
type Session struct {
	Path     string    `json:"path"` // FOLDER/FILE.jsonl
	ID       string    `json:"id"`
	Dir      string    `json:"dir"` // the project
	Name     string    `json:"name"`
	Model    string    `json:"model"`
	Messages int       `json:"messages"`
	Cost     float64   `json:"cost"`
	Updated  time.Time `json:"updated"`
}

// sessionEntry has the fields pic reads from a line of Pi's session format.
type sessionEntry struct {
	Type, ID, Cwd, Name string
	Message             struct {
		Role, Model string
		Content     json.RawMessage
		Usage       struct{ Cost struct{ Total float64 } }
	}
}

// Sessions lists every session, most recent first.
func (c *Core) Sessions() ([]Session, error) {
	root, err := os.OpenRoot(c.path("sessions"))
	if err != nil {
		return nil, err
	}
	defer root.Close()
	files, err := fs.Glob(root.FS(), "*/*.jsonl")
	if err != nil {
		return nil, err
	}
	sessions := []Session{}
	for _, file := range files {
		if s, err := summarise(root, file); err == nil {
			sessions = append(sessions, s)
		}
	}
	slices.SortFunc(sessions, func(a, b Session) int { return b.Updated.Compare(a.Updated) })
	return sessions, nil
}

func summarise(root *os.Root, file string) (Session, error) {
	info, err := checkSession(root, file)
	if err != nil {
		return Session{}, err
	}
	f, err := root.Open(file)
	if err != nil {
		return Session{}, err
	}
	defer f.Close()
	s := Session{Path: file, Updated: info.ModTime().UTC()}
	first := ""
	for r := bufio.NewReader(f); ; {
		line, err := r.ReadBytes('\n')
		var e sessionEntry
		if json.Unmarshal(line, &e) == nil {
			switch e.Type {
			case "session":
				s.ID, s.Dir = e.ID, e.Cwd
			case "session_info":
				s.Name = e.Name
			case "message":
				if first == "" && e.Message.Role == "user" {
					first = firstText(e.Message.Content)
				}
				if e.Message.Role == "user" || e.Message.Role == "assistant" {
					s.Messages++
				}
				if e.Message.Model != "" {
					s.Model = e.Message.Model
				}
				s.Cost += e.Message.Usage.Cost.Total
			}
		}
		if err != nil {
			break
		}
	}
	if s.Name == "" {
		s.Name = first
	}
	return s, nil
}

// checkSession refuses what would hang or exhaust pic, such as a named pipe.
func checkSession(root *os.Root, file string) (fs.FileInfo, error) {
	info, err := root.Stat(file)
	if err == nil && (!info.Mode().IsRegular() || info.Size() > 256<<20) {
		err = fs.ErrInvalid
	}
	return info, err
}

// firstText reads message content, which is a string or a list of blocks.
func firstText(content json.RawMessage) string {
	var text string
	var blocks []struct{ Text string }
	if json.Unmarshal(content, &text) != nil && json.Unmarshal(content, &blocks) == nil && len(blocks) > 0 {
		text = blocks[0].Text
	}
	text, _, _ = strings.Cut(strings.TrimSpace(text), "\n")
	if r := []rune(text); len(r) > 100 {
		text = string(r[:100]) + "…"
	}
	return text
}

// ImportSession copies a transcript from elsewhere, such as a host Pi's
// ~/.pi/agent/sessions, to where boxes of its project find it.
func (c *Core) ImportSession(file string) error {
	data, err := os.ReadFile(file)
	if err != nil {
		return err
	}
	header, _, _ := bytes.Cut(data, []byte("\n"))
	var e sessionEntry
	if json.Unmarshal(header, &e) != nil || e.Type != "session" || e.Cwd == "" {
		return fmt.Errorf("%s is not a Pi session", file)
	}
	dir := c.path("sessions", folderID(e.Cwd))
	dest := filepath.Join(dir, filepath.Base(file))
	if _, err := os.Lstat(dest); err == nil {
		return fmt.Errorf("%s is already there", dest)
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	return writeFile(dest, data)
}

func (c *Core) ReadSession(file string) ([]byte, error) {
	return withSession(c, file, func(root *os.Root) ([]byte, error) {
		if _, err := checkSession(root, file); err != nil {
			return nil, err
		}
		return root.ReadFile(file)
	})
}

func (c *Core) DeleteSession(file string) error {
	_, err := withSession(c, file, func(root *os.Root) (any, error) { return nil, root.Remove(file) })
	return err
}

func withSession[T any](c *Core, file string, do func(*os.Root) (T, error)) (none T, err error) {
	if ok, _ := path.Match("*/*.jsonl", file); !ok {
		return none, fs.ErrNotExist
	}
	root, err := os.OpenRoot(c.path("sessions"))
	if err != nil {
		return none, err
	}
	defer root.Close()
	return do(root)
}
