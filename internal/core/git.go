package core

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"path"
	"regexp"
	"slices"
	"strings"
	"syscall"
	"time"
)

// git runs commands that a repo's own settings name: core.fsmonitor on a mere
// `git status`, which editors and prompts run by themselves. A box can write
// those settings, and none show in `git diff`, so Run compares them before and
// after and says what changed.

// gitScanTime bounds the walk, whose size a box chooses.
const gitScanTime = 10 * time.Second

// gitFile is a file that can make git run something, or look elsewhere for its settings.
type gitFile struct {
	link string // where it leads, if it is a symlink
	text string
	odd  bool // not a file that can be read
}

// gitFiles finds them in every repo below dir, by path. Names are compared as
// a Mac does, where .GIT is .git.
func gitFiles(dir string) (map[string]gitFile, error) {
	root, err := os.OpenRoot(dir)
	if err != nil {
		return nil, err
	}
	defer root.Close()
	files := map[string]gitFile{}
	deadline := time.Now().Add(gitScanTime)
	err = fs.WalkDir(root.FS(), ".", func(name string, d fs.DirEntry, err error) error {
		switch {
		case time.Now().After(deadline):
			return errors.New("it holds too many files")
		case err != nil && name == ".":
			return err
		case err != nil: // what moxie cannot read, git cannot either
			return nil
		case strings.EqualFold(d.Name(), ".git") && !d.IsDir(): // leads to a repo elsewhere
			files[name] = readGitFile(root, name)
		case strings.EqualFold(d.Name(), "HEAD"): // every git folder has one, bare or not
			addGitFolder(root, path.Dir(name), files)
		}
		return nil
	})
	return files, err
}

func addGitFolder(root *os.Root, dir string, files map[string]gitFile) {
	entries, _ := fs.ReadDir(root.FS(), dir)
	for _, e := range entries {
		name := path.Join(dir, e.Name())
		switch strings.ToLower(e.Name()) {
		case "config", "config.worktree", "commondir":
			files[name] = readGitFile(root, name)
		case "hooks":
			if e.Type()&fs.ModeSymlink != 0 {
				files[name] = readGitFile(root, name)
			}
			hooks, _ := fs.ReadDir(root.FS(), name)
			for _, h := range hooks {
				if !strings.HasSuffix(h.Name(), ".sample") {
					files[path.Join(name, h.Name())] = readGitFile(root, path.Join(name, h.Name()))
				}
			}
		}
	}
}

func readGitFile(root *os.Root, name string) (g gitFile) {
	g.link, _ = root.Readlink(name)
	f, err := root.OpenFile(name, os.O_RDONLY|syscall.O_NONBLOCK, 0) // a named pipe must not hang moxie
	if err != nil {
		g.odd = true
		return g
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Size() > 1<<20 {
		g.odd = true
		return g
	}
	data, err := io.ReadAll(io.LimitReader(f, 1<<20))
	g.text, g.odd = string(data), err != nil
	return g
}

// gitChanges says what in dir changed since before that git on the Mac would
// act on. What everyday git writes, such as a new branch or a clone, is left out.
func gitChanges(ctx context.Context, before map[string]gitFile, dir string) ([]string, error) {
	after, err := gitFiles(dir)
	ctx, cancel := context.WithTimeout(ctx, gitScanTime)
	defer cancel()
	changes := []string{}
	for name, now := range after {
		was := before[name]
		if was == now {
			continue
		}
		base := strings.ToLower(path.Base(name))
		if base == "config" || base == "config.worktree" {
			old, err1 := gitSettings(ctx, was)
			settings, err2 := gitSettings(ctx, now)
			if err1 == nil && err2 == nil && was.link == now.link {
				for key, value := range settings {
					if past, existed := old[key]; past != value && !everyday(key, value, existed, was == gitFile{}) {
						changes = append(changes, printable(name+": "+key+" = "+value))
					}
				}
				continue
			}
		}
		changes = append(changes, printable(name))
	}
	slices.Sort(changes)
	if more := len(changes) - 20; more > 0 {
		changes = append(changes[:20], fmt.Sprintf("%d more", more))
	}
	return changes, err
}

// everyday reports whether a changed setting is one that git writes in daily
// use, and that neither runs anything nor sends the next push elsewhere.
func everyday(key, value string, existed, newRepo bool) bool {
	return plainSetting.MatchString(key) ||
		// push -u and checkout -b; a remote can also be given as an address
		!existed && branchRemote.MatchString(key) && !strings.ContainsAny(value, ":/") ||
		newRepo && remoteURL.MatchString(key) // a clone
}

var (
	plainSetting = regexp.MustCompile(`(?s)^(branch\..*\.(merge|rebase)|remote\..*\.(fetch|promisor|partialclonefilter)|submodule\..*\.active|` +
		`user\.(name|email)|core\.(repositoryformatversion|filemode|bare|logallrefupdates|ignorecase|precomposeunicode|symlinks)|` +
		`extensions\.(objectformat|refstorage|worktreeconfig|partialclone))$`)
	branchRemote = regexp.MustCompile(`(?s)^branch\..*\.remote$`)
	remoteURL    = regexp.MustCompile(`(?s)^remote\..*\.url$`)
)

// gitSettings has git read a config file, as text: it acts on none of it.
func gitSettings(ctx context.Context, g gitFile) (map[string]string, error) {
	if g.odd {
		return nil, fs.ErrInvalid
	}
	cmd := exec.CommandContext(ctx, "git", "config", "--file", "-", "--no-includes", "--list", "-z")
	cmd.Dir = "/" // in no repo
	cmd.Stdin = strings.NewReader(g.text)
	out, err := cmd.Output()
	if err != nil {
		return nil, err
	}
	settings := map[string]string{}
	for entry := range bytes.SplitSeq(bytes.TrimSuffix(out, []byte{0}), []byte{0}) {
		key, value, ok := strings.Cut(string(entry), "\n")
		if !ok {
			value = "true"
		}
		if past, repeated := settings[key]; repeated {
			value = past + ", " + value
		}
		settings[key] = value
	}
	delete(settings, "") // an empty file
	return settings, nil
}

// printable makes what a box wrote safe to show in a terminal.
func printable(s string) string {
	quoted := fmt.Sprintf("%+q", clip(s))
	return strings.ReplaceAll(quoted[1:len(quoted)-1], `\"`, `"`)
}
