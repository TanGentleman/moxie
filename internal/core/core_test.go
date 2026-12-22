package core

import (
	"os"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"testing"
)

func testCore(t *testing.T) *Core {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("PIC_HOME", "")
	c, err := Open(nil)
	if err != nil {
		t.Fatal(err)
	}
	return c
}

func TestDefaultConfigIsValid(t *testing.T) {
	if _, err := testCore(t).Config(); err != nil {
		t.Fatal(err)
	}
}

func TestConfigRefusals(t *testing.T) {
	good := string(defaultConfig)
	for name, bad := range map[string]string{
		"unknown field":       strings.Replace(good, `"allow"`, `"alow"`, 1),
		"unknown service":     strings.Replace(good, `"github-api"]`, `"gihtub-api"]`, 1),
		"not a host":          strings.Replace(good, `"github.com"`, `"https://github.com"`, 1),
		"model not a service": strings.Replace(good, `"openrouter/`, `"github/`, 1),
		"no default":          strings.Replace(good, `"default"`, `"main"`, 1),
		"bad memory":          strings.Replace(good, `"4G"`, `"lots"`, 1),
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

func TestAllow(t *testing.T) {
	c := testCore(t)
	before, _ := c.Config()
	if err := c.Allow("default", "https://pypi.org"); err == nil {
		t.Error("allowed something that is not a host")
	}
	if err := c.Allow("default", "pypi.org"); err != nil {
		t.Fatal(err)
	}
	after, _ := c.Config()
	if !slices.Contains(after.Profiles["default"].Allow, "pypi.org") {
		t.Errorf("got %v", after.Profiles["default"].Allow)
	}
	if len(after.Services) != len(before.Services) || after.Services["openrouter"].Pi == nil || len(after.Profiles["open"].Allow) != 1 {
		t.Errorf("the rest of the config changed: %+v", after)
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

func TestSessions(t *testing.T) {
	c := testCore(t)
	app := folderID("/code/app")
	dir := c.path("sessions", app)
	os.MkdirAll(dir, 0o700)
	os.WriteFile(filepath.Join(dir, "a.jsonl"), []byte(`{"type":"session","id":"s1","cwd":"/code/app"}
{"type":"message","id":"1","message":{"role":"user","content":[{"type":"text","text":"Fix it\nplease"}]}}
{"type":"message","id":"2","message":{"role":"assistant","model":"m","content":[],"usage":{"cost":{"total":0.5}}}}
not json
`), 0o600)
	// What a hostile box could leave behind.
	os.WriteFile(filepath.Join(os.Getenv("HOME"), "private"), []byte("secret"), 0o600)
	os.Symlink(filepath.Join(os.Getenv("HOME"), "private"), filepath.Join(dir, "b.jsonl"))
	syscall.Mkfifo(filepath.Join(dir, "c.jsonl"), 0o600)
	os.WriteFile(filepath.Join(dir, "d.jsonl"), []byte(`{"type":"session","id":"s2","cwd":"/code"}`+"\n"), 0o600) // to be resumed with more shared

	got, err := c.Sessions()
	if err != nil || len(got) != 1 {
		t.Fatalf("%v, %+v", err, got)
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
	if got, _ := c.Sessions(); len(got) != 1 {
		t.Errorf("after importing: %+v", got)
	}
}
