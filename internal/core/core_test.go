package core

import (
	"context"
	"errors"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"testing"
	"time"

	"moxie/internal/backend"
	"moxie/internal/egress"
)

func testCore(t *testing.T) *Core {
	home, err := os.MkdirTemp("/tmp", "moxie") // t.TempDir is too long for a socket on a Mac
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(home) })
	t.Setenv("HOME", home)
	t.Setenv("MOXIE_HOME", "")
	c, err := Open(nil)
	if err != nil {
		t.Fatal(err)
	}
	return c
}

func TestConfigRefusals(t *testing.T) {
	good := string(defaultConfig)
	for name, bad := range map[string]string{
		"unknown field":       strings.Replace(good, `"allow"`, `"alow"`, 1),
		"unknown service":     strings.Replace(good, `"github-api"]`, `"gihtub-api"]`, 1),
		"not a host":          strings.Replace(good, `["*"]`, `["https://github.com"]`, 1),
		"model not a service": strings.Replace(good, `"openrouter/`, `"github/`, 1),
		"no default":          strings.Replace(good, `"default"`, `"main"`, 1),
		"bad memory":          strings.Replace(good, `"4G"`, `"lots"`, 1),
		"missing default":     strings.Replace(good, `{`, `{"default": "gone",`, 1),
		"no context":          strings.Replace(good, `"contextWindow": 65536`, `"contextWindow": 0`, 1),
		"offline, remote":     strings.Replace(good, `http://127.0.0.1:8000`, `https://example.com`, 1),
		"offline, by a name":  strings.Replace(good, `http://127.0.0.1:8000`, `http://127.0.0.1.example.com`, 1),
		"offline, a site":     strings.Replace(good, "[\"local\"],\n      \"allow\": []", "[\"local\"],\n      \"allow\": [\"a.com\"]", 1),
		"offline, a service":  strings.Replace(good, `["local"]`, `["local", "github"]`, 1),
	} {
		if bad == good {
			t.Errorf("%s: the test changed nothing", name)
		}
		if _, err := ParseConfig([]byte(bad)); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
}

func TestPolicyAddsSecrets(t *testing.T) {
	c := testCore(t)
	for name, value := range map[string]string{"GITHUB_TOKEN": "tok", "ANTHROPIC_API_KEY": "key"} {
		if err := c.SetSecret(name, value); err != nil {
			t.Fatal(err)
		}
	}
	p, err := c.policy("default")
	if err != nil {
		t.Fatal(err)
	}
	if up := p.Services["github"]; up.Value != "Basic eC1hY2Nlc3MtdG9rZW46dG9r" { // x-access-token:tok
		t.Errorf("github: %+v", up)
	}
	if up := p.Services["anthropic"]; up.Header != "x-api-key" || up.Value != "key" {
		t.Errorf("anthropic: %+v", up)
	}
	if up := p.Services["openai"]; up.Missing != "OPENAI_API_KEY" {
		t.Errorf("openai has no key, yet goes out: %+v", up)
	}
}

// In a tunnel to GitHub or a provider, a box could use an account of its own.
func TestDefaultProfileOpensNoTunnel(t *testing.T) {
	c := testCore(t)
	if p, err := c.policy("default"); err != nil || len(p.Allow) > 0 || p.Services["github"].URL == nil {
		t.Errorf("%v, %+v", err, p)
	}
}

func TestAnyProviderKeyIsEnough(t *testing.T) {
	c := testCore(t)
	fake := &fakeBackend{}
	c.Backend = fake
	run := func() (string, error) {
		var notes strings.Builder
		_, err := c.Run(t.Context(), RunOptions{Profile: "default", Dir: t.TempDir(), Stdio: backend.Stdio{Err: &notes}})
		return notes.String(), err
	}
	settings := func() string {
		for _, m := range fake.spec.Mounts {
			if m.Box == "/moxie/run" {
				data, _ := os.ReadFile(filepath.Join(m.Host, "settings.json"))
				return string(data)
			}
		}
		return ""
	}

	c.SetSecret("GITHUB_TOKEN", "not a provider's")
	var missing MissingSecret
	if _, err := run(); !errors.As(err, &missing) || missing.Name != "OPENROUTER_API_KEY" ||
		!slices.Equal(missing.Others, []string{"ANTHROPIC_API_KEY", "OPENAI_API_KEY", "GEMINI_API_KEY"}) {
		t.Errorf("without a key: %#v", err)
	}
	c.SetSecret("ANTHROPIC_API_KEY", "k")
	if notes, err := run(); err != nil || !strings.Contains(notes, "Pi picks") || strings.Contains(settings(), "defaultModel") {
		t.Errorf("with another key: %v, %q, %s", err, notes, settings())
	}
	c.SetSecret("OPENROUTER_API_KEY", "k")
	if notes, err := run(); err != nil || notes != "" || !strings.Contains(settings(), `"defaultProvider": "openrouter"`) {
		t.Errorf("with its key: %v, %q, %s", err, notes, settings())
	}
}

func TestAllow(t *testing.T) {
	c := testCore(t)
	before, _ := c.Config()
	for _, bad := range []string{"", "localhost", "a.com:22", "user@a.com"} {
		if _, err := c.Allow("default", bad); err == nil {
			t.Errorf("allowed %q", bad)
		}
	}
	if _, err := c.Allow("offline", "pypi.org"); err == nil {
		t.Error("allowed a site for an offline profile")
	}
	for _, good := range []string{"pypi.org", "https://PyPI.org/simple?x"} {
		if warning, err := c.Allow("default", good); err != nil || warning != "" {
			t.Fatal(warning, err)
		}
	}
	after, _ := c.Config()
	if len(after.Profiles["default"].Allow) != len(before.Profiles["default"].Allow)+1 || !slices.Contains(after.Profiles["default"].Allow, "pypi.org") {
		t.Errorf("got %v", after.Profiles["default"].Allow)
	}
	if len(after.Services) != len(before.Services) || after.Services["openrouter"].Pi == nil || len(after.Profiles["open"].Allow) != 1 {
		t.Errorf("the rest of the config changed: %+v", after)
	}
}

func TestAllowWarnsOfAServiceHost(t *testing.T) {
	c := testCore(t)
	for host, want := range map[string]bool{"github.com": true, "gist.github.com": true, "*.github.com": true, "api.openai.com": true, "*": true,
		"raw.githubusercontent.com": false, "notgithub.com": false} {
		for range 2 { // also when it was allowed before
			if warning, err := c.Allow("default", host); err != nil || (warning != "") != want {
				t.Errorf("%s: %q, %v", host, warning, err)
			}
		}
	}
}

func TestMissingSecretsIncludesEnv(t *testing.T) {
	c := testCore(t)
	c.SetConfig([]byte(strings.Replace(string(defaultConfig), `"offline": true,`, `"offline": true, "env": {"A": "$IN_BOX"},`, 1)))
	if got, err := c.MissingSecrets(); err != nil || !slices.Contains(got, "IN_BOX") {
		t.Errorf("%v, %v", got, err)
	}
}

// fakeBackend records the box it is asked for.
type fakeBackend struct {
	backend.Backend
	spec backend.Spec
	box  func(backend.Spec) // what the box does, if anything
}

func (f *fakeBackend) Images(context.Context) ([]backend.Image, error) {
	return []backend.Image{{Tag: imageTag("pi"), Labels: map[string]string{sourceLabel: sourceHash(baseDockerfile)}}}, nil
}
func (f *fakeBackend) Run(_ context.Context, s backend.Spec, _ backend.Stdio) (int, error) {
	f.spec = s
	if f.box != nil {
		f.box(s)
	}
	return 0, nil
}

func TestOfflineSessionsAreKeptApart(t *testing.T) {
	c := testCore(t)
	fake := &fakeBackend{}
	c.Backend = fake
	c.SetSecret("OPENROUTER_API_KEY", "k")
	dir, mounted := t.TempDir(), map[string]string{}
	for _, profile := range []string{"default", "offline"} {
		if _, err := c.Run(t.Context(), RunOptions{Profile: profile, Dir: dir, Stdio: backend.Stdio{Err: io.Discard}}); err != nil {
			t.Fatal(err)
		}
		for _, m := range fake.spec.Mounts {
			if m.Box == "/moxie/sessions" {
				mounted[profile] = m.Host
			}
		}
	}
	if mounted["offline"] != mounted["default"]+"-offline" {
		t.Errorf("mounted %v", mounted)
	}
}

func TestTallyPrintsNothingHostile(t *testing.T) {
	seen := &tally{}
	seen.add(egress.Event{Verdict: "allow", Host: "127.0.0.1:8090"})
	seen.add(egress.Event{Verdict: "deny", Host: "\x1b]0;owned\x07"})
	seen.add(egress.Event{Verdict: "end", Host: "127.0.0.1:8090", Sent: 2500})
	if got := seen.String(); got != "reached 127.0.0.1:8090 (1×, sent 2 kB); refused or failed: other (1×)" {
		t.Errorf("%q", got)
	}
}

func TestSecretsMustBePrivate(t *testing.T) {
	c := testCore(t)
	os.WriteFile(c.path("secrets.env"), []byte("A=b\n"), 0o644)
	if _, err := c.secrets(); err == nil {
		t.Error("read a secrets file that others can read")
	}
}

func TestSetSecretKeepsTheRest(t *testing.T) {
	c := testCore(t)
	os.WriteFile(c.path("secrets.env"), []byte("# mine\nA=1\nB=2"), 0o600)
	c.SetSecret("A", "3")
	c.SetSecret("B", "")
	if data, _ := os.ReadFile(c.path("secrets.env")); string(data) != "# mine\nA=3\n" {
		t.Errorf("got %q", data)
	}
}

func TestWorkspaceRefusals(t *testing.T) {
	c := testCore(t)
	home := os.Getenv("HOME")
	for _, d := range []string{"code/app", ".ssh/keys"} {
		os.MkdirAll(filepath.Join(home, d), 0o755)
	}
	os.Symlink(filepath.Join(home, ".ssh"), filepath.Join(home, "code/innocent"))
	if _, err := c.workspace(filepath.Join(home, "code/app")); err != nil {
		t.Errorf("a project: %v", err)
	}
	for _, d := range []string{"/", home, filepath.Dir(home), c.Home, c.path("runs"),
		filepath.Join(home, ".ssh"), filepath.Join(home, ".ssh/keys"), filepath.Join(home, "code/innocent"), filepath.Join(home, "missing")} {
		if _, err := c.workspace(d); err == nil {
			t.Errorf("shared %s", d)
		}
	}
}

// A box that can replace moxie runs on the Mac the next time moxie does.
func TestWorkspaceRefusesMoxieItself(t *testing.T) {
	c := testCore(t)
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := c.workspace(filepath.Dir(exe)); err == nil || !strings.Contains(err.Error(), "replace the moxie") {
		t.Errorf("got %v", err)
	}
}

func TestSessions(t *testing.T) {
	c := testCore(t)
	app := sessionFolder("/code/app", false)
	dir := c.path("sessions", app)
	os.MkdirAll(dir, 0o700)
	os.WriteFile(filepath.Join(dir, "a.jsonl"), []byte(`{"type":"session","id":"s1","cwd":"/code/app"}
{"type":"message","id":"1","message":{"role":"user","content":[{"type":"text","text":"Fix it\nplease"}]}}
{"type":"message","id":"2","message":{"role":"assistant","model":"m","content":[],"usage":{"cost":{"total":0.5}}}}
not json
`), 0o600)
	offline := c.path("sessions", sessionFolder("/code/app", true))
	os.MkdirAll(offline, 0o700)
	os.WriteFile(filepath.Join(offline, "o.jsonl"), []byte(`{"type":"session","id":"s3","cwd":"/code/app"}`+"\n"), 0o600)
	os.Chtimes(filepath.Join(offline, "o.jsonl"), time.Unix(1, 0), time.Unix(1, 0))
	// What a hostile box could leave behind.
	os.WriteFile(filepath.Join(os.Getenv("HOME"), "private"), []byte("secret"), 0o600)
	os.Symlink(filepath.Join(os.Getenv("HOME"), "private"), filepath.Join(dir, "b.jsonl"))
	syscall.Mkfifo(filepath.Join(dir, "c.jsonl"), 0o600)
	os.WriteFile(filepath.Join(dir, "d.jsonl"), []byte(`{"type":"session","id":"s2","cwd":"/code"}`+"\n"), 0o600)                       // to be resumed with more shared
	os.WriteFile(filepath.Join(dir, "e.jsonl"), []byte(`{"type":"session","id":"x\u0003touch owned\n","cwd":"/code/app"}`+"\n"), 0o600) // to be pasted
	if hash := app[strings.LastIndex(app, "-")+1:]; len(hash) < 32 {
		t.Errorf("a box could find another folder with the hash %s", hash)
	}

	got, err := c.Sessions()
	if err != nil || len(got) != 2 {
		t.Fatalf("%v, %+v", err, got)
	}
	if got[0].Offline || !got[1].Offline || got[1].ID != "s3" {
		t.Errorf("offline sessions are not told apart: %+v", got)
	}
	if s := got[0]; s.ID != "s1" || s.Dir != "/code/app" || s.Name != "Fix it" || s.Model != "m" || s.Messages != 2 || s.Cost != 0.5 {
		t.Errorf("%+v", s)
	}
	for _, path := range []string{app + "/b.jsonl", app + "/c.jsonl", "../secrets.env", app + "/../../config.json"} {
		if _, err := c.ReadSession(path); err == nil {
			t.Errorf("read %s", path)
		}
	}

	// Move it out and back in.
	data, _ := c.ReadSession(app + "/a.jsonl")
	if err := c.DeleteSession(app + "/a.jsonl"); err != nil {
		t.Error(err)
	}
	outside := filepath.Join(os.Getenv("HOME"), "a.jsonl")
	os.WriteFile(outside, data, 0o600)
	if err := c.ImportSession(outside); err != nil {
		t.Error(err)
	}
	if got, _ := c.Sessions(); len(got) != 2 {
		t.Errorf("after importing: %+v", got)
	}
}
