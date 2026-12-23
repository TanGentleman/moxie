package core

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"strings"
)

// MissingSecret says that a box cannot start before a secret is set.
type MissingSecret struct {
	Name, For string
	InBox     bool     // the profile's env puts it in the box
	Others    []string // any of these would do instead
}

func (e MissingSecret) Error() string {
	msg := fmt.Sprintf("%s needs a key; set it with: moxie secret %s", e.For, e.Name)
	if len(e.Others) > 0 {
		msg += "\nAnother provider's key will do: " + strings.Join(e.Others, ", ")
	}
	if !e.InBox {
		msg += "\nNo key? Run a model on this Mac: moxie run -p offline"
	}
	return msg
}

// secrets reads secrets.env: NAME=value lines, taken literally.
func (c *Core) secrets() (map[string]string, error) {
	path := c.path("secrets.env")
	secrets := map[string]string{}
	info, err := os.Stat(path)
	if errors.Is(err, fs.ErrNotExist) {
		return secrets, nil
	}
	if err != nil {
		return nil, err
	}
	if info.Mode().Perm()&0o077 != 0 {
		return nil, fmt.Errorf("others can read %s; run: chmod 600 %s", path, path)
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	for line := range strings.Lines(string(data)) {
		if name, value, ok := strings.Cut(strings.TrimSpace(line), "="); ok && !strings.HasPrefix(name, "#") {
			secrets[name] = value
		}
	}
	return secrets, nil
}

// SetSecret stores a secret, or removes it when value is empty. Nothing in
// moxie reads one back out, except to put it in a request or a profile's env.
func (c *Core) SetSecret(name, value string) error {
	if !validEnv.MatchString(name) || strings.ContainsAny(value, "\r\n") {
		return errors.New("a secret is NAME=value on one line")
	}
	if _, err := c.secrets(); err != nil { // refuse to touch a file others can read
		return err
	}
	data, err := os.ReadFile(c.path("secrets.env"))
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	var out strings.Builder
	for line := range strings.Lines(string(data)) {
		if !strings.HasPrefix(strings.TrimSpace(line), name+"=") {
			out.WriteString(strings.TrimRight(line, "\r\n") + "\n")
		}
	}
	if value != "" {
		out.WriteString(name + "=" + value + "\n")
	}
	return writeFile(c.path("secrets.env"), []byte(out.String()))
}

// MissingSecrets names the secrets that the config refers to and are not set.
func (c *Core) MissingSecrets() ([]string, error) {
	cfg, err := c.Config()
	if err != nil {
		return nil, err
	}
	secrets, err := c.secrets()
	missing := []string{}
	for _, s := range cfg.Services {
		_, m := expand(s.Auth, secrets)
		missing = append(missing, m...)
	}
	for _, p := range cfg.Profiles {
		for _, value := range p.Env {
			_, m := expand(value, secrets)
			missing = append(missing, m...)
		}
	}
	return missing, err
}
