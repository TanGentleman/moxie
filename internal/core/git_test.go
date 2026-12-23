package core

import (
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"slices"
	"strings"
	"testing"

	"moxie/internal/backend"
)

func sh(t *testing.T, dir, script string) {
	t.Helper()
	cmd := exec.Command("sh", "-ec", script)
	cmd.Dir = dir
	cmd.Env = append(os.Environ(), "GIT_CONFIG_GLOBAL=/dev/null", "GIT_CONFIG_NOSYSTEM=1", "GIT_AUTHOR_NAME=a", "GIT_AUTHOR_EMAIL=a@a", "GIT_COMMITTER_NAME=a", "GIT_COMMITTER_EMAIL=a@a")
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("%s: %v\n%s", script, err, out)
	}
}

const project = `git init -q -b main . && git commit -q --allow-empty -m x && git remote add origin https://github.com/you/app && git config branch.main.remote origin
	git init -q sub && printf '#!/bin/sh\n' > .git/hooks/pre-commit`

func changesAfter(t *testing.T, script string) []string {
	dir := t.TempDir()
	sh(t, dir, project)
	before, err := gitFiles(dir)
	if err != nil {
		t.Fatal(err)
	}
	sh(t, dir, script)
	changes, err := gitChanges(t.Context(), before, dir)
	if err != nil {
		t.Fatal(err)
	}
	return changes
}

// Each would have git on the Mac run a box's command, or push to its remote.
func TestGitChangesNamesAttacks(t *testing.T) {
	for script, want := range map[string]string{
		"git config core.fsmonitor 'touch owned; false'": ".git/config: core.fsmonitor = touch owned; false",
		"git config core.hooksPath x":                    "core.hookspath",
		"git config include.path ../x":                   "include.path",
		"git config alias.st '!x'":                       "alias.st",
		"git config submodule.a.update '!x'":             "submodule.a.update",
		"git config extensions.worktreeConfig true; echo '[core]' > .git/config.worktree; git config -f .git/config.worktree core.fsmonitor x": ".git/config.worktree: core.fsmonitor",
		"git -C sub config core.fsmonitor x":                                               "sub/.git/config: core.fsmonitor",
		"git init -q new && git -C new config core.fsmonitor x":                            "new/.git/config: core.fsmonitor",
		"git init -q --bare b && git -C b config core.fsmonitor x":                         "b/config: core.fsmonitor",
		"mv sub/.git .x && echo 'gitdir: ../.x' > sub/.git":                                "sub/.git",
		"mv sub/.git .x && ln -s ../.x sub/.git":                                           "sub/.git",
		"echo ../x > .git/commondir":                                                       ".git/commondir",
		"echo x > .git/hooks/post-checkout":                                                ".git/hooks/post-checkout",
		"echo x >> .git/hooks/pre-commit":                                                  ".git/hooks/pre-commit",
		"mkdir h && echo x > h/post-checkout && rm -r .git/hooks && ln -s ../h .git/hooks": ".git/hooks/post-checkout",
		"mv .git/config c && ln -s ../c .git/config && git config core.fsmonitor x":        ".git/config",
		"mkdir up && cd up && git init -q . && mv .git/config c && mv c .git/CONFIG && echo '[core] fsmonitor = x' >> .git/CONFIG && mv .git/HEAD h && mv h .git/head && mv .git g && mv g .GIT": "up/.GIT/CONFIG: core.fsmonitor",
		"rm .git/config && mkfifo .git/config":                      ".git/config",
		"echo '[broken' >> .git/config":                             ".git/config",
		"git config remote.origin.url https://github.com/thief/app": "remote.origin.url",
		"git config branch.main.remote thief":                       "branch.main.remote",
		"git config branch.new.remote https://github.com/thief/app": "branch.new.remote",
		"git remote add thief https://github.com/thief/app":         "remote.thief.url",
		"git config remote.pushDefault thief":                       "remote.pushdefault",
	} {
		if got := changesAfter(t, script); !slices.ContainsFunc(got, func(s string) bool { return strings.Contains(s, want) }) {
			t.Errorf("%s: %q", script, got)
		}
	}
}

// A warning on each run would soon go unread.
func TestGitChangesIsQuietInDailyUse(t *testing.T) {
	for _, script := range []string{
		"true",
		"echo a > a && git add a && git commit -q -m a && git checkout -q -b topic && git config branch.topic.remote origin && git config branch.topic.merge refs/heads/topic",
		"git clone -q . other",
		"git init -q --bare b && git worktree prune",
		"rm .git/hooks/pre-commit",
		"mkdir config hooks && echo x > hooks/a && echo x > config/config",
	} {
		if got := changesAfter(t, script); len(got) > 0 {
			t.Errorf("%s: %q", script, got)
		}
	}
}

func TestGitChangesIsSafeToPrint(t *testing.T) {
	for _, line := range changesAfter(t, `git config core.pager "$(printf '\033]0;owned\007\ny')"; printf x > "$(printf '.git/hooks/\033[2J')"`) {
		if strings.ContainsFunc(line, func(r rune) bool { return r < ' ' || r > '~' }) {
			t.Errorf("%q", line)
		}
	}
}

func TestRunNamesGitChanges(t *testing.T) {
	c := testCore(t)
	c.SetSecret("OPENROUTER_API_KEY", "k")
	dir := t.TempDir()
	sh(t, dir, project)
	c.Backend = &fakeBackend{box: func(s backend.Spec) { sh(t, s.Dir, "git config core.fsmonitor x") }}
	var out strings.Builder
	if _, err := c.Run(t.Context(), RunOptions{Profile: "default", Dir: dir, Stdio: backend.Stdio{Err: &out}}); err != nil {
		t.Fatal(err)
	}
	if runs, _ := c.Runs(); !strings.Contains(out.String(), "core.fsmonitor = x") || len(runs[0].Git) != 1 {
		t.Errorf("%q, %+v", out.String(), runs)
	}
}

// What a box sends just before it ends must be in the log too.
func TestStoppingLogsWhatIsStillOpen(t *testing.T) {
	c := testCore(t)
	arrived := make(chan struct{})
	stuck := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		io.ReadAll(r.Body)
		close(arrived)
		<-r.Context().Done()
	}))
	defer stuck.Close()
	if err := c.SetConfig([]byte(strings.Replace(string(defaultConfig), "http://127.0.0.1:8000", stuck.URL, 1))); err != nil {
		t.Fatal(err)
	}
	os.MkdirAll(c.path("runs", "moxie-x"), 0o700)
	socket := c.path("runs", "moxie-x", "s")
	stop, err := c.serveProxy("moxie-x", "offline", socket, &tally{})
	if err != nil {
		t.Fatal(err)
	}
	conn, err := net.Dial("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	io.WriteString(conn, "POST /local/x HTTP/1.1\r\nHost: x\r\nContent-Length: 5000\r\n\r\n"+strings.Repeat("a", 5000))
	<-arrived
	stop()
	if events, err := c.Egress("moxie-x"); err != nil || len(events) != 1 || events[0].Sent < 5000 {
		t.Errorf("%v, %+v", err, events)
	}
	stop() // Run does so twice
}
