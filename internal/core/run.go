package core

import (
	"cmp"
	"context"
	"crypto/rand"
	_ "embed"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"log"
	"maps"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"sync"
	"syscall"
	"time"

	"moxie/internal/backend"
	"moxie/internal/egress"
)

//go:embed files/boot.sh
var bootScript []byte

//go:embed files/check.sh
var checkScript []byte

const (
	boxProxy   = "http://127.0.0.1:3128" // boot.sh listens here
	dummyKey   = "held-by-moxie"         // what a box has in place of each key
	runHistory = 30 * 24 * time.Hour

	maxEgressLines = 20_000 // per run
)

// Run is the record of one box, kept in runs/ID/run.json.
type Run struct {
	ID      string    `json:"id"` // the box's name
	Profile string    `json:"profile"`
	Image   string    `json:"image"`
	Dir     string    `json:"dir"`
	Command []string  `json:"command"`
	Started time.Time `json:"started"`
	Ended   time.Time `json:"ended,omitzero"`
	Exit    int       `json:"exit"`
	Git     []string  `json:"git,omitempty"` // see gitChanges
}

type RunOptions struct {
	Profile string
	Dir     string
	Command []string
	Stdio   backend.Stdio
	Check   bool // for Check: start even if the model has no key, and print no summary
}

// Run starts a box; nothing else does. It returns the command's exit status.
func (c *Core) Run(ctx context.Context, o RunOptions) (int, error) {
	cfg, profile, err := c.profile(o.Profile)
	if err != nil {
		return 0, err
	}
	secrets, err := c.secrets()
	if err != nil {
		return 0, err
	}
	dir, err := c.workspace(o.Dir)
	if err != nil {
		return 0, err
	}
	env, err := boxEnv(cfg, o.Profile, secrets)
	if err != nil {
		return 0, err
	}
	model := profile.Model
	if profile.Model, err = cfg.usableModel(profile, secrets); err != nil && !o.Check {
		return 0, err
	}
	if profile.Model != model {
		fmt.Fprintf(o.Stdio.Err, "moxie: no key for %s, so Pi picks a model of a provider that has one\n", model)
	}
	models, settings, err := c.piFiles(cfg, profile, secrets)
	if err != nil {
		return 0, err
	}
	if err := c.ensureImage(ctx, profile.Image, o.Stdio.Err); err != nil {
		return 0, err
	}

	// What the box is given: box/ is mounted, the rest stays on the host.
	c.pruneRuns(ctx)
	random := make([]byte, 3)
	rand.Read(random)
	id := fmt.Sprintf("moxie-%s-%x", slug(dir), random)
	sessions := c.path("sessions", sessionFolder(dir, profile.Offline))
	if err := errors.Join(os.MkdirAll(c.path("runs", id, "box"), 0o700), os.MkdirAll(sessions, 0o700)); err != nil {
		return 0, err
	}
	envFile := c.path("runs", id, "env")
	defer os.Remove(envFile)
	for path, data := range map[string][]byte{
		envFile:                                 env,
		c.path("runs", id, "box/boot.sh"):       bootScript,
		c.path("runs", id, "box/check.sh"):      checkScript,
		c.path("runs", id, "box/models.json"):   models,
		c.path("runs", id, "box/settings.json"): settings,
	} {
		if err := writeFile(path, data); err != nil {
			return 0, err
		}
	}

	// The box's way out. It must listen before the box starts.
	socket := c.path("runs", id, "proxy.sock")
	seen := &tally{}
	stopProxy, err := c.serveProxy(id, o.Profile, socket, seen)
	if err != nil {
		return 0, err
	}
	defer stopProxy()

	run := Run{ID: id, Profile: o.Profile, Image: profile.Image, Dir: dir, Command: o.Command, Started: time.Now().UTC()}
	if err := c.saveRun(run); err != nil {
		return 0, err
	}
	repos, scanErr := gitFiles(dir)
	exit, err := c.Backend.Run(ctx, backend.Spec{
		Name: id, Image: imageTag(profile.Image), CPUs: profile.CPUs, Memory: profile.Memory,
		Dir: dir, EnvFile: envFile,
		Mounts: []backend.Mount{
			{Host: dir, Box: dir},
			{Host: sessions, Box: "/moxie/sessions"},
			{Host: c.path("runs", id, "box"), Box: "/moxie/run", ReadOnly: true},
			{Host: c.path("agent"), Box: "/moxie/agent", ReadOnly: true},
			{Host: socket, Box: "/moxie/proxy.sock"},
		},
		Command: append([]string{"bash", "/moxie/run/boot.sh"}, o.Command...),
	}, o.Stdio)
	stopProxy() // counts what open connections sent
	if scanErr == nil {
		// Even if moxie is being ended: this is when a box would like to go unseen.
		run.Git, scanErr = gitChanges(context.WithoutCancel(ctx), repos, dir)
	}
	if scanErr != nil {
		run.Git = append(run.Git, "not all was checked: "+printable(scanErr.Error()))
	}
	if len(run.Git) > 0 {
		fmt.Fprintf(o.Stdio.Err, "moxie: careful: these git settings or hooks changed while the box ran, in %s:\n  %s\n"+
			"moxie: they can make git run commands on this Mac; read them before you use git there, or an editor or prompt that does\n", dir, strings.Join(run.Git, "\n  "))
	}
	if o.Stdio.TTY && !o.Check && err == nil { // tell a person what the box reached
		fmt.Fprintln(o.Stdio.Err, "moxie: this box "+seen.String())
	}
	run.Ended, run.Exit = time.Now().UTC(), exit
	return exit, errors.Join(err, c.saveRun(run))
}

// Check says what a profile may reach, then runs check.sh in a box of it.
func (c *Core) Check(ctx context.Context, name string, stdio backend.Stdio) (int, error) {
	cfg, profile, err := c.profile(name)
	if err != nil {
		return 0, err
	}
	policy, err := c.policy(name)
	if err != nil {
		return 0, err
	}
	fmt.Fprintf(stdio.Out, "profile %q may reach:\n", name)
	for _, s := range profile.Services {
		note := ""
		if missing := policy.Services[s].Missing; missing != "" {
			note = "   (no key: moxie secret " + missing + ")"
		}
		fmt.Fprintf(stdio.Out, "      %s at %s%s\n", s, cfg.Services[s].Upstream, note)
	}
	for _, host := range profile.Allow {
		fmt.Fprintf(stdio.Out, "      %s, over https\n", host)
	}
	if len(profile.Services)+len(profile.Allow) == 0 {
		fmt.Fprintln(stdio.Out, "      nothing")
	}
	asOffline := profile
	asOffline.Offline = true
	if !profile.Offline && cfg.checkProfile(name, asOffline) == nil {
		fmt.Fprintln(stdio.Out, `note  only this Mac, for now; "offline": true in the profile would keep it so`)
	}
	expect := "refused"
	if egress.Allowed(profile.Allow, "example.com") {
		expect = "allowed"
	}

	tmp, err := os.MkdirTemp("", "moxie-")
	if err != nil {
		return 0, err
	}
	defer os.RemoveAll(tmp)
	if tmp, err = filepath.EvalSymlinks(tmp); err != nil {
		return 0, err
	}
	dir := filepath.Join(tmp, "check") // names the box
	defer os.Remove(c.path("sessions", sessionFolder(dir, profile.Offline)))
	if err := os.Mkdir(dir, 0o700); err != nil {
		return 0, err
	}
	exit, err := c.Run(ctx, RunOptions{Profile: name, Dir: dir, Command: []string{"bash", "/moxie/run/check.sh", expect}, Stdio: stdio, Check: true})
	if err == nil && exit == 0 && profile.Offline {
		fmt.Fprintln(stdio.Out, "ok    offline: this box can reach the services above and nothing else")
	}
	return exit, err
}

// serveProxy answers a box's socket and writes its egress log.
func (c *Core) serveProxy(id, profile, socket string, seen *tally) (stop func(), err error) {
	quiet := log.New(io.Discard, "", 0) // the terminal is Pi's
	log, err := os.OpenFile(c.path("runs", id, "egress.jsonl"), os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		return nil, err
	}
	// The lock tells pruneRuns that this moxie lives; it goes when moxie does.
	if err := syscall.Flock(int(log.Fd()), syscall.LOCK_EX); err != nil {
		return nil, errors.Join(err, log.Close())
	}
	listener, err := net.Listen("unix", socket)
	if err != nil {
		return nil, errors.Join(err, log.Close())
	}
	var mu sync.Mutex
	lines := 0
	ctx, cancel := context.WithCancel(context.Background())
	proxy := &egress.Proxy{
		Ended:  ctx,
		Policy: func() (egress.Policy, error) { return c.policy(profile) },
		Log: func(e egress.Event) {
			mu.Lock()
			defer mu.Unlock()
			seen.add(e)
			// The box chooses these strings and how often it asks.
			if lines++; lines == maxEgressLines {
				e = egress.Event{Time: e.Time, Verdict: "error", Host: "moxie", Detail: "the log is full; later requests are not listed"}
			}
			if lines <= maxEgressLines {
				e.Host, e.Request, e.Detail = clip(e.Host), clip(e.Request), clip(e.Detail)
				json.NewEncoder(log).Encode(e)
			}
		},
	}
	var busy sync.RWMutex // held for reading by each request
	server := &http.Server{
		ReadHeaderTimeout: 30 * time.Second, MaxHeaderBytes: 64 << 10, ErrorLog: quiet,
		BaseContext: func(net.Listener) context.Context { return ctx },
		Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			busy.RLock()
			defer busy.RUnlock()
			proxy.ServeHTTP(w, r)
		}),
	}
	go server.Serve(listener)
	return func() {
		cancel() // closes tunnels, which server.Close does not
		server.Close()
		busy.Lock() // each has logged what it sent
		defer busy.Unlock()
		log.Close()
	}, nil
}

// tally counts what a box asked for, by host.
type tally struct {
	mu               sync.Mutex
	reached, refused map[string]int
	sent             map[string]int64
}

func (t *tally) add(e egress.Event) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.reached == nil {
		t.reached, t.refused, t.sent = map[string]int{}, map[string]int{}, map[string]int64{}
	}
	hosts := t.reached
	if e.Verdict != "allow" && e.Verdict != "end" {
		hosts = t.refused
	}
	host := e.Host
	// The box chooses the name, and this goes to a terminal.
	if !printableHost.MatchString(host) || hosts[host] == 0 && len(hosts) >= 1000 {
		host = "other"
	}
	t.sent[host] += e.Sent
	if e.Verdict != "end" { // it was counted when it began
		hosts[host]++
	}
}

var printableHost = regexp.MustCompile(`^[A-Za-z0-9.:_\[\]-]{1,100}$`)

func (t *tally) String() string {
	t.mu.Lock()
	defer t.mu.Unlock()
	list := func(hosts map[string]int, sent map[string]int64) string {
		names := slices.Sorted(maps.Keys(hosts))
		slices.SortStableFunc(names, func(a, b string) int { return hosts[b] - hosts[a] })
		var out []string
		for i, name := range names {
			if i == 5 {
				out = append(out, fmt.Sprintf("%d more", len(names)-i))
				break
			}
			note := ""
			if n := sent[name]; n > 0 {
				note = ", sent " + size(n)
			}
			out = append(out, fmt.Sprintf("%s (%d×%s)", name, hosts[name], note))
		}
		return cmp.Or(strings.Join(out, ", "), "nothing")
	}
	return "reached " + list(t.reached, t.sent) + "; refused or failed: " + list(t.refused, nil)
}

func size(n int64) string {
	switch {
	case n < 1000:
		return fmt.Sprintf("%d B", n)
	case n < 1e6:
		return fmt.Sprintf("%d kB", n/1000)
	default:
		return fmt.Sprintf("%.1f MB", float64(n)/1e6)
	}
}

// boxEnv is the box's environment file.
func boxEnv(cfg Config, profile string, secrets map[string]string) ([]byte, error) {
	p := cfg.Profiles[profile]
	env := map[string]string{
		"MOXIE_PROFILE": profile,
		"HTTP_PROXY":    boxProxy, "HTTPS_PROXY": boxProxy, "NO_PROXY": "localhost,127.0.0.1,::1",
		"http_proxy": boxProxy, "https_proxy": boxProxy, "no_proxy": "localhost,127.0.0.1,::1",
		"NODE_USE_ENV_PROXY":          "1",
		"GH_TOKEN":                    dummyKey, // gh wants one; boot.sh points it at the proxy
		"PI_CODING_AGENT_SESSION_DIR": "/moxie/sessions",
	}
	if p.Offline {
		env["MOXIE_OFFLINE"] = "1"
	}
	for _, name := range []string{"TERM", "COLORTERM", "TZ"} {
		if v := os.Getenv(name); v != "" {
			env[name] = v
		}
	}

	git := [][2]string{{"safe.directory", "*"}}
	for _, key := range []string{"user.name", "user.email"} {
		if out, err := exec.Command("git", "config", "--global", key).Output(); err == nil {
			git = append(git, [2]string{key, strings.TrimSpace(string(out))})
		}
	}
	for _, name := range p.Services {
		if s := cfg.Services[name]; s.Git {
			// Over plain http, git's requests reach the proxy readable, and
			// it can add the token. It goes on to the upstream over https.
			host := strings.TrimPrefix(s.Upstream, "https://")
			route := "url.http://" + host + "/.insteadOf"
			git = append(git, [2]string{route, s.Upstream + "/"},
				[2]string{route, "git@" + host + ":"}, [2]string{route, "ssh://git@" + host + "/"})
		}
	}
	env["GIT_CONFIG_COUNT"] = fmt.Sprint(len(git))
	for i, kv := range git {
		env[fmt.Sprintf("GIT_CONFIG_KEY_%d", i)], env[fmt.Sprintf("GIT_CONFIG_VALUE_%d", i)] = kv[0], kv[1]
	}

	for name, value := range p.Env {
		value, missing := expand(value, secrets)
		if len(missing) > 0 {
			return nil, MissingSecret{Name: missing[0], For: "the profile's " + name, InBox: true}
		}
		env[name] = value
	}
	var out strings.Builder
	for _, name := range slices.Sorted(maps.Keys(env)) {
		if strings.ContainsAny(env[name], "\r\n") {
			return nil, fmt.Errorf("%s has a line break", name)
		}
		fmt.Fprintf(&out, "%s=%s\n", name, env[name])
	}
	return []byte(out.String()), nil
}

// usableModel returns the profile's model, or none, which lets Pi pick, when
// only other providers of the profile have their key: any one key is enough.
func (cfg Config) usableModel(p Profile, secrets map[string]string) (string, error) {
	provider, _, _ := strings.Cut(p.Model, "/")
	_, missing := expand(cfg.Services[provider].Auth, secrets)
	if len(missing) == 0 {
		return p.Model, nil
	}
	var others []string
	for _, name := range p.Services {
		s := cfg.Services[name]
		if name == provider || s.Pi == nil || s.Auth == "" {
			continue
		}
		_, unset := expand(s.Auth, secrets)
		if len(unset) == 0 {
			return "", nil
		}
		others = append(others, unset[0])
	}
	return p.Model, MissingSecret{Name: missing[0], For: "model " + p.Model, Others: others}
}

// piFiles writes Pi's models.json, which sends each provider that has its key
// through the proxy, and settings.json, which starts Pi on the profile's model.
func (c *Core) piFiles(cfg Config, p Profile, secrets map[string]string) (models, settings []byte, err error) {
	provider, model, _ := strings.Cut(p.Model, "/")
	providers := map[string]map[string]any{}
	for _, name := range p.Services {
		s := cfg.Services[name]
		if s.Pi == nil {
			continue
		}
		if _, missing := expand(s.Auth, secrets); len(missing) > 0 {
			continue
		}
		entry := map[string]any{}
		if err := json.Unmarshal(s.Pi, &entry); err != nil {
			return nil, nil, fmt.Errorf("service %q: pi: %w", name, err)
		}
		entry["baseUrl"], entry["apiKey"] = boxProxy+"/"+name, dummyKey
		providers[name] = entry
	}

	set := map[string]any{}
	data, err := os.ReadFile(c.path("agent", "settings.json"))
	if err == nil {
		err = json.Unmarshal(data, &set)
	}
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return nil, nil, fmt.Errorf("%s: %w", c.path("agent", "settings.json"), err)
	}
	if _, ok := set["defaultProjectTrust"]; !ok {
		set["defaultProjectTrust"] = "always" // the box is the boundary, not a prompt
	}
	if p.Model != "" {
		set["defaultProvider"], set["defaultModel"] = provider, model
	}
	models, err = json.MarshalIndent(map[string]any{"providers": providers}, "", "  ")
	if err != nil {
		return nil, nil, err
	}
	settings, err = json.MarshalIndent(set, "", "  ")
	return models, settings, err
}

func (c *Core) saveRun(r Run) error {
	data, err := json.MarshalIndent(r, "", "  ")
	if err != nil {
		return err
	}
	return writeFile(c.path("runs", r.ID, "run.json"), data)
}

// Runs lists boxes past and present, newest first.
func (c *Core) Runs() ([]Run, error) {
	dirs, err := os.ReadDir(c.path("runs"))
	runs := []Run{}
	for _, d := range dirs {
		var r Run
		if data, err := os.ReadFile(c.path("runs", d.Name(), "run.json")); err == nil && json.Unmarshal(data, &r) == nil {
			runs = append(runs, r)
		}
	}
	slices.SortFunc(runs, func(a, b Run) int { return b.Started.Compare(a.Started) })
	return runs, err
}

// Egress returns a run's egress log, oldest first.
func (c *Core) Egress(id string) ([]egress.Event, error) {
	if !strings.HasPrefix(id, "moxie-") || strings.ContainsAny(id, `/\`) { // it comes from a URL
		return nil, fs.ErrNotExist
	}
	f, err := os.Open(c.path("runs", id, "egress.jsonl"))
	if err != nil {
		return nil, err
	}
	defer f.Close()
	events := []egress.Event{}
	for dec := json.NewDecoder(f); ; {
		var e egress.Event
		if dec.Decode(&e) != nil {
			return events, nil
		}
		events = append(events, e)
	}
}

// pruneRuns deletes runs that have asked for nothing in a while, and ends
// boxes whose moxie was killed: they have no way out, and nobody to stop them.
func (c *Core) pruneRuns(ctx context.Context) {
	logs, _ := filepath.Glob(c.path("runs", "*", "egress.jsonl"))
	for _, path := range logs {
		dir := filepath.Dir(path)
		if _, err := os.Stat(filepath.Join(dir, "proxy.sock")); err == nil && !locked(path) {
			c.Backend.Stop(ctx, filepath.Base(dir))
			os.Remove(filepath.Join(dir, "env"))
			os.Remove(filepath.Join(dir, "proxy.sock"))
		}
		if info, err := os.Stat(path); err == nil && time.Since(info.ModTime()) > runHistory {
			os.RemoveAll(dir)
		}
	}
}

func locked(path string) bool {
	f, err := os.Open(path)
	if err != nil {
		return true
	}
	defer f.Close()
	return syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB) != nil
}

func clip(s string) string { return s[:min(len(s), 300)] }
