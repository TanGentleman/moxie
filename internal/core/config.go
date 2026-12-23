package core

import (
	"bytes"
	"cmp"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"maps"
	"net/netip"
	"net/url"
	"os"
	"regexp"
	"slices"
	"strings"

	"moxie/internal/egress"
)

// Config is config.json. It is read again on every use, so an edit by hand
// or in the GUI applies at once, to running boxes too.
type Config struct {
	Default  string             `json:"default,omitempty"` // the profile when none is named; empty means "default"
	Profiles map[string]Profile `json:"profiles"`
	Services map[string]Service `json:"services"`
}

// Profile is a kind of box: what it is made of and what it may reach.
type Profile struct {
	About    string            `json:"about,omitempty"`
	Offline  bool              `json:"offline,omitempty"` // refuse a config that reaches beyond this Mac
	Image    string            `json:"image"`
	Model    string            `json:"model,omitempty"` // SERVICE/MODEL; empty lets Pi pick
	Services []string          `json:"services"`
	Allow    []string          `json:"allow"`         // hosts tunnelled untouched
	Env      map[string]string `json:"env,omitempty"` // $NAME takes a secret into the box
	CPUs     int               `json:"cpus"`
	Memory   string            `json:"memory"`
}

// Service is an API a box may call without holding its key.
type Service struct {
	Upstream string `json:"upstream"`
	// Auth is the header added on the way out: "Header: value". $NAME is a
	// secret, and base64(...) is encoded.
	Auth string `json:"auth,omitempty"`
	// Pi makes the service a Pi model provider of the same name. It is the
	// provider's entry in Pi's models.json, without baseUrl and apiKey.
	Pi json.RawMessage `json:"pi,omitempty"`
	// Git sends git's traffic for the upstream through the service.
	Git bool `json:"git,omitempty"`
}

func (c *Core) Config() (Config, error) {
	data, err := os.ReadFile(c.path("config.json"))
	if err != nil {
		return Config{}, err
	}
	cfg, err := ParseConfig(data)
	if err != nil {
		return Config{}, fmt.Errorf("%s: %w", c.path("config.json"), err)
	}
	return cfg, nil
}

// SetConfig replaces config.json with data if it is valid.
func (c *Core) SetConfig(data []byte) error {
	if _, err := ParseConfig(data); err != nil {
		return err
	}
	var pretty bytes.Buffer
	if err := json.Indent(&pretty, data, "", "  "); err != nil {
		return err
	}
	return writeFile(c.path("config.json"), append(pretty.Bytes(), '\n'))
}

// Allow adds a host, or the host of a pasted URL, to a profile. The warning, if
// any, says what that opens.
func (c *Core) Allow(profile, host string) (warning string, err error) {
	host = strings.ToLower(strings.TrimSpace(host))
	host = strings.TrimPrefix(strings.TrimPrefix(host, "https://"), "http://")
	if i := strings.IndexAny(host, "/?#"); i >= 0 {
		host = host[:i]
	}
	host = strings.TrimSuffix(host, ":443")
	cfg, p, err := c.profile(profile)
	if err != nil {
		return "", err
	}
	for _, name := range p.Services {
		u, _ := url.Parse(cfg.Services[name].Upstream) // ParseConfig checked it
		if s := u.Hostname(); egress.Allowed([]string{host}, s) || strings.HasSuffix(host, "."+s) {
			warning = fmt.Sprintf("%s is now open to profile %q, and it covers or belongs to service %q (%s): "+
				"a box can log in there as someone else and send your files to them. git, gh and Pi do not need it; moxie ui can remove it", host, profile, name, s)
			break
		}
	}
	if slices.Contains(p.Allow, host) {
		return warning, nil
	}
	p.Allow = append(p.Allow, host)
	cfg.Profiles[profile] = p
	data, err := json.Marshal(cfg)
	if err != nil {
		return "", err
	}
	if err := c.SetConfig(data); err != nil {
		return "", err
	}
	return warning, nil
}

// DefaultProfile names the profile to use when none is given.
func (cfg Config) DefaultProfile() string { return cmp.Or(cfg.Default, "default") }

// profile reads the config and one of its profiles.
func (c *Core) profile(name string) (Config, Profile, error) {
	cfg, err := c.Config()
	if err != nil {
		return cfg, Profile{}, err
	}
	if p, ok := cfg.Profiles[name]; ok {
		return cfg, p, nil
	}
	return cfg, Profile{}, fmt.Errorf("no profile %q; there are: %s", name, strings.Join(slices.Sorted(maps.Keys(cfg.Profiles)), ", "))
}

// local reports whether a service runs on this Mac.
func (s Service) local() bool {
	u, err := url.Parse(s.Upstream)
	if err != nil {
		return false
	}
	ip, err := netip.ParseAddr(u.Hostname())
	return u.Hostname() == "localhost" || err == nil && ip.Unmap().IsLoopback()
}

var (
	validName   = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{0,31}$`)
	validHost   = regexp.MustCompile(`^(\*|(\*\.)?[a-z0-9-]+(\.[a-z0-9-]+)+)$`)
	validMemory = regexp.MustCompile(`^[1-9][0-9]*[MG]$`)
	validEnv    = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_]*$`)
)

func ParseConfig(data []byte) (Config, error) {
	var cfg Config
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.DisallowUnknownFields() // a typo must not silently change what a box may do
	if err := dec.Decode(&cfg); err != nil {
		return cfg, err
	}
	for name, s := range cfg.Services {
		u, err := url.Parse(s.Upstream)
		header, _, hasValue := strings.Cut(s.Auth, ": ")
		switch {
		case !validName.MatchString(name):
			return cfg, fmt.Errorf("service %q: use lowercase letters, digits and dashes", name)
		case err != nil || u.Host == "" || u.Scheme != "https" && u.Scheme != "http":
			return cfg, fmt.Errorf("service %q: upstream must be an http(s) URL", name)
		case s.Auth != "" && (!hasValue || strings.ContainsAny(header, " \t")):
			return cfg, fmt.Errorf(`service %q: auth must look like "Header: value"`, name)
		}
		if s.Pi != nil {
			var entry map[string]any
			if json.Unmarshal(s.Pi, &entry) != nil || entry == nil {
				return cfg, fmt.Errorf("service %q: pi must be an object", name)
			}
			var pi struct {
				Models []struct {
					ID            string
					ContextWindow *int
				}
			}
			if err := json.Unmarshal(s.Pi, &pi); err != nil {
				return cfg, fmt.Errorf("service %q: pi: %w", name, err)
			}
			for _, m := range pi.Models {
				if m.ID == "" || m.ContextWindow != nil && *m.ContextWindow < 1 {
					return cfg, fmt.Errorf("service %q: a model needs a name, and a context of at least 1 token", name)
				}
			}
		}
	}
	if _, ok := cfg.Profiles[cfg.DefaultProfile()]; !ok {
		return cfg, fmt.Errorf("there must be a profile named %q: it is the default", cfg.DefaultProfile())
	}
	for name, p := range cfg.Profiles {
		p.Services, p.Allow = append([]string{}, p.Services...), append([]string{}, p.Allow...) // never null
		cfg.Profiles[name] = p
		if err := cfg.checkProfile(name, p); err != nil {
			return cfg, fmt.Errorf("profile %q: %w", name, err)
		}
	}
	return cfg, nil
}

func (cfg Config) checkProfile(name string, p Profile) error {
	for _, n := range []string{name, p.Image} {
		if !validName.MatchString(n) {
			return fmt.Errorf("%q: use lowercase letters, digits and dashes", n)
		}
	}
	for _, s := range p.Services {
		if _, ok := cfg.Services[s]; !ok {
			return fmt.Errorf("there is no service %q", s)
		}
		if p.Offline && !cfg.Services[s].local() {
			return fmt.Errorf("it is offline, and service %q is not on this Mac (%s)", s, cfg.Services[s].Upstream)
		}
	}
	if p.Offline && len(p.Allow) > 0 {
		return fmt.Errorf("it is offline, so it cannot allow sites")
	}
	for _, h := range p.Allow {
		if !validHost.MatchString(h) {
			return fmt.Errorf("%q is not a host: use a.com, *.a.com or *", h)
		}
	}
	for n := range p.Env {
		if !validEnv.MatchString(n) {
			return fmt.Errorf("%q is not an environment variable name", n)
		}
	}
	if provider, _, _ := strings.Cut(p.Model, "/"); p.Model != "" &&
		(!slices.Contains(p.Services, provider) || cfg.Services[provider].Pi == nil) {
		return fmt.Errorf(`model %q must be SERVICE/MODEL, where SERVICE is one of the profile's services and has a "pi" entry`, p.Model)
	}
	if p.CPUs < 1 || !validMemory.MatchString(p.Memory) {
		return fmt.Errorf(`cpus must be at least 1, and memory like "4G"`)
	}
	return nil
}

// policy is what the proxy enforces for a profile right now.
func (c *Core) policy(profile string) (egress.Policy, error) {
	cfg, p, err := c.profile(profile)
	if err != nil {
		return egress.Policy{}, err
	}
	secrets, err := c.secrets()
	if err != nil {
		return egress.Policy{}, err
	}
	policy := egress.Policy{Profile: profile, Offline: p.Offline, Allow: p.Allow, Services: map[string]egress.Upstream{}}
	for _, name := range p.Services {
		s := cfg.Services[name]
		up := egress.Upstream{}
		up.URL, _ = url.Parse(s.Upstream) // ParseConfig checked it
		if auth, missing := expand(s.Auth, secrets); len(missing) == 0 {
			up.Header, up.Value, _ = strings.Cut(auth, ": ")
			up.Value = encodeBase64(up.Value)
		} else if !s.Git { // git reads public repos without a token
			up.Missing = missing[0]
		}
		policy.Services[name] = up
	}
	return policy, nil
}

var (
	secretRef  = regexp.MustCompile(`\$[A-Za-z_][A-Za-z0-9_]*`)
	base64Call = regexp.MustCompile(`base64\((.*)\)`)
)

// expand replaces each $NAME with its secret and names those not set.
func expand(s string, secrets map[string]string) (out string, missing []string) {
	out = secretRef.ReplaceAllStringFunc(s, func(ref string) string {
		value := secrets[ref[1:]]
		if value == "" {
			missing = append(missing, ref[1:])
		}
		return value
	})
	return out, missing
}

func encodeBase64(s string) string {
	return base64Call.ReplaceAllStringFunc(s, func(call string) string {
		return base64.StdEncoding.EncodeToString([]byte(call[len("base64(") : len(call)-1]))
	})
}
