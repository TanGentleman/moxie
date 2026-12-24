package core

import (
	"bufio"
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"errors"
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
	Damage   string    `json:"damage,omitempty"` // the first thing in it that Pi would not have written
}

const maxSession = 64 << 20 // bytes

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

// sessionID is Pi's own rule. The GUI puts an ID in a command to paste, and
// ImportSession in a file name.
var sessionID = regexp.MustCompile(`^[A-Za-z0-9]([A-Za-z0-9._-]*[A-Za-z0-9])?$`)

func summarise(root *os.Root, file string) (Session, error) {
	f, info, err := openSession(root, file)
	if err != nil {
		return Session{}, err
	}
	defer f.Close()
	s, _, err := readTranscript(io.LimitReader(f, maxSession)) // a box may still be adding to it
	if err != nil {
		return Session{}, err
	}
	s.Path, s.Updated = file, info.ModTime().UTC()
	// Resuming shares s.Dir, so a box may only claim the folder it was given.
	s.Offline = path.Dir(file) == sessionFolder(s.Dir, true)
	if !s.Offline && path.Dir(file) != sessionFolder(s.Dir, false) {
		return Session{}, fs.ErrInvalid
	}
	return s, nil
}

// readTranscript reads Pi's session format: a header, then entries that form a
// tree. Without a sound header it fails. Any other fault it names in Damage and
// reads on, as Pi does: a box killed as Pi writes leaves a line cut short, and
// Pi goes on below it.
//
// It cannot tell whether what a transcript says ever happened.
func readTranscript(from io.Reader) (s Session, started time.Time, err error) {
	version, first := 1.0, ""
	seen := map[string]bool{}
	r := bufio.NewReader(from)
	for n := 1; ; n++ {
		line, readErr := r.ReadBytes('\n')
		if readErr != nil && readErr != io.EOF {
			return s, started, readErr
		}
		damaged := func(what string) {
			if s.Damage == "" {
				s.Damage = fmt.Sprintf("line %d %s", n, what)
			}
		}
		// A map, since a struct would also take "Type" for "type", and Pi does not.
		var e map[string]json.RawMessage
		notJSON := json.Unmarshal(line, &e)
		switch kind := text(e["type"]); {
		case n == 1:
			s.ID, s.Dir = text(e["id"]), text(e["cwd"])
			if kind != "session" || !sessionID.MatchString(s.ID) || s.Dir == "" {
				return s, started, errors.New("it does not start with the header of a Pi session")
			}
			json.Unmarshal(e["version"], &version)
			started, _ = time.Parse(time.RFC3339, text(e["timestamp"]))
		case len(bytes.TrimSpace(line)) == 0:
		case notJSON != nil:
			damaged("is not a JSON object")
		case kind == "":
			damaged("has no type")
		case kind == "session":
			damaged("is a second header") // Pi goes by the first
		default:
			if version >= 2 { // before that, entries had no IDs
				id, parent := text(e["id"]), text(e["parentId"])
				switch {
				case id == "":
					damaged("has no ID")
				case seen[id]:
					damaged("has the ID of an earlier one")
				case parent == "" && string(e["parentId"]) != "null", parent != "" && !seen[parent]:
					damaged("follows an entry that is not above it")
				}
				seen[id] = true
			}
			if kind == "session_info" {
				s.Name = text(e["name"])
			}
			if kind == "message" {
				var m struct {
					Role, Model string
					Content     json.RawMessage
					Usage       struct{ Cost struct{ Total float64 } }
				}
				json.Unmarshal(e["message"], &m)
				if m.Role == "" {
					damaged("is a message without a role")
				}
				if first == "" && m.Role == "user" {
					first = firstText(m.Content)
				}
				if m.Role == "user" || m.Role == "assistant" {
					s.Messages++
				}
				if m.Model != "" {
					s.Model = m.Model
				}
				if cost := m.Usage.Cost.Total; cost > 0 && cost < 1e6 {
					s.Cost += cost
				}
			}
		}
		if readErr == io.EOF {
			break
		}
	}
	if s.Name == "" {
		s.Name = first
	}
	return s, started, nil
}

// text returns a JSON string, or "" for anything else.
func text(v json.RawMessage) (s string) {
	json.Unmarshal(v, &s)
	return s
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
	info, err := checkFile(f)
	return f, info, err
}

// checkFile closes what is not a regular file of a sane size.
func checkFile(f *os.File) (fs.FileInfo, error) {
	info, err := f.Stat()
	if err == nil && !info.Mode().IsRegular() {
		err = errors.New("it is not a regular file")
	}
	if err == nil && info.Size() > maxSession {
		err = fmt.Errorf("it is larger than %d MB", maxSession>>20)
	}
	if err != nil {
		f.Close()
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
// ~/.pi/agent/sessions, to where boxes of its project find it. It refuses a
// damaged one: the original stays where it is, to be mended or left.
func (c *Core) ImportSession(file string) error {
	refuse := func(err error) error { return fmt.Errorf("%s was not imported: %w", file, err) }
	f, err := os.OpenFile(file, os.O_RDONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		return err
	}
	if _, err := checkFile(f); err != nil {
		return refuse(err)
	}
	defer f.Close()
	data, err := io.ReadAll(io.LimitReader(f, maxSession))
	if err != nil {
		return err
	}
	s, started, err := readTranscript(bytes.NewReader(data))
	if err == nil && s.Damage != "" {
		err = errors.New(s.Damage)
	}
	if err == nil && started.IsZero() {
		err = errors.New("its header has no time")
	}
	if err != nil {
		return refuse(err)
	}
	dir := c.path("sessions", sessionFolder(s.Dir, false))
	// Pi's name for it, whatever the file was called.
	name := strings.NewReplacer(":", "-", ".", "-").Replace(started.UTC().Format("2006-01-02T15:04:05.000Z")) + "_" + s.ID + ".jsonl"
	dest := filepath.Join(dir, name)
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
	return io.ReadAll(io.LimitReader(f, maxSession))
}

func (c *Core) DeleteSession(file string) error {
	root, err := os.OpenRoot(c.path("sessions"))
	if err != nil {
		return err
	}
	defer root.Close()
	return root.Remove(file)
}
