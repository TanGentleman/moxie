package core

import (
	"bufio"
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"syscall"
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
	Offline  bool      `json:"offline"`
	Name     string    `json:"name"`
	Model    string    `json:"model"`
	Messages int       `json:"messages"`
	Cost     float64   `json:"cost"`
	Updated  time.Time `json:"updated"`
}

// sessionEntry has the fields moxie reads from a line of Pi's session format.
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

var sessionID = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_-]*$`)

func summarise(root *os.Root, file string) (Session, error) {
	f, info, err := openSession(root, file)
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
				if cost := e.Message.Usage.Cost.Total; cost > 0 && cost < 1e6 {
					s.Cost += cost
				}
			}
		}
		if err != nil {
			break
		}
	}
	if s.Name == "" {
		s.Name = first
	}
	if !sessionID.MatchString(s.ID) { // the GUI puts it in a command to paste
		return Session{}, fs.ErrInvalid
	}
	// Resuming shares s.Dir, so a box may only claim the folder it was given.
	s.Offline = path.Dir(file) == sessionFolder(s.Dir, true)
	if !s.Offline && path.Dir(file) != sessionFolder(s.Dir, false) {
		return Session{}, fs.ErrInvalid
	}
	return s, nil
}

// sessionFolder names where a project's sessions are. Those of offline boxes
// are apart, so that no other box can read them or send them on.
func sessionFolder(dir string, offline bool) string {
	sum := sha256.Sum256([]byte(dir))
	name := fmt.Sprintf("%s-%x", slug(dir), sum[:16]) // readable, and too long to forge
	if offline {
		name += "-offline"
	}
	return name
}

// openSession refuses what would hang or exhaust moxie, such as a named pipe.
func openSession(root *os.Root, file string) (*os.File, fs.FileInfo, error) {
	if ok, _ := path.Match("*/*.jsonl", file); !ok {
		return nil, nil, fs.ErrNotExist
	}
	f, err := root.OpenFile(file, os.O_RDONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, nil, err
	}
	info, err := f.Stat()
	if err == nil && (!info.Mode().IsRegular() || info.Size() > 64<<20) {
		err = fs.ErrInvalid
	}
	if err != nil {
		f.Close()
	}
	return f, info, err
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
	dir := c.path("sessions", sessionFolder(e.Cwd, false))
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
	root, err := os.OpenRoot(c.path("sessions"))
	if err != nil {
		return nil, err
	}
	defer root.Close()
	f, _, err := openSession(root, file)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	return io.ReadAll(f)
}

func (c *Core) DeleteSession(file string) error {
	root, err := os.OpenRoot(c.path("sessions"))
	if err != nil {
		return err
	}
	defer root.Close()
	return root.Remove(file)
}
