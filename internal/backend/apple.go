package backend

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

// Apple runs boxes with Apple's `container` CLI, each in its own VM.
//
// The JSON shapes below were recorded from container 1.7.1; the structs name
// only the fields pic reads. docs/REFERENCES.md links the source of each.
type Apple struct {
	CLI string // "container"
}

const boxLabel = "pic.box"

func (a Apple) Run(ctx context.Context, s Spec, stdio Stdio) (int, error) {
	args := []string{"run", "--rm", "-i", "--init", "--name", s.Name, "--label", boxLabel + "=" + s.Name,
		"--network", "none", "--no-dns", // the promise in backend.go
		"--cpus", strconv.Itoa(s.CPUs), "--memory", s.Memory,
		"--env-file", s.EnvFile, "--workdir", s.Dir}
	if stdio.TTY {
		args = append(args, "-t")
	}
	for _, m := range s.Mounts {
		v := m.Host + ":" + m.Box
		if m.ReadOnly {
			v += ":ro"
		}
		args = append(args, "-v", v)
	}
	cmd := exec.CommandContext(ctx, a.CLI, append(append(args, s.Image), s.Command...)...)
	cmd.Stdin, cmd.Stdout, cmd.Stderr = stdio.In, stdio.Out, stdio.Err
	cmd.Cancel = func() error { return a.Stop(context.WithoutCancel(ctx), s.Name) }
	cmd.WaitDelay = 15 * time.Second
	err := cmd.Run()
	// Closing a terminal kills the CLI too, perhaps before it stopped the box.
	a.Stop(context.WithoutCancel(ctx), s.Name)
	var exit *exec.ExitError
	if errors.As(err, &exit) && exit.ExitCode() >= 0 {
		return exit.ExitCode(), nil
	}
	return 0, explain(err, nil)
}

func (a Apple) Boxes(ctx context.Context) ([]Box, error) {
	var list []struct {
		ID            string
		Configuration struct{ Labels map[string]string }
		Status        struct{ StartedDate time.Time }
	}
	if err := a.json(ctx, &list, "list", "--format", "json"); err != nil {
		return nil, err
	}
	boxes := []Box{}
	for _, c := range list {
		if c.Configuration.Labels[boxLabel] != "" {
			boxes = append(boxes, Box{c.ID, c.Status.StartedDate})
		}
	}
	return boxes, nil
}

func (a Apple) Stop(ctx context.Context, name string) error {
	_, err := a.output(ctx, "stop", name)
	return err
}

func (a Apple) Build(ctx context.Context, b Build, out io.Writer) error {
	dir, err := os.MkdirTemp("", "pic-build-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(dir)
	file := filepath.Join(dir, "Dockerfile")
	if err := os.WriteFile(file, []byte(b.Dockerfile), 0o644); err != nil {
		return err
	}
	args := []string{"build", "--progress", "plain", "-t", b.Tag, "-f", file}
	for k, v := range b.Labels {
		args = append(args, "--label", k+"="+v)
	}
	cmd := exec.CommandContext(ctx, a.CLI, append(args, dir)...)
	cmd.Stdout, cmd.Stderr = out, out
	return explain(cmd.Run(), nil)
}

func (a Apple) Images(ctx context.Context) ([]Image, error) {
	var list []struct {
		Configuration struct {
			Name         string
			CreationDate time.Time
		}
		Variants []struct {
			Size   int64
			Config struct {
				Config struct{ Labels map[string]string }
			}
		}
	}
	if err := a.json(ctx, &list, "image", "list", "--format", "json"); err != nil {
		return nil, err
	}
	images := []Image{}
	for _, i := range list {
		img := Image{Tag: strings.TrimPrefix(i.Configuration.Name, "docker.io/library/"), Created: i.Configuration.CreationDate}
		for _, v := range i.Variants {
			if v.Config.Config.Labels != nil {
				img.Labels, img.Size = v.Config.Config.Labels, v.Size
			}
		}
		images = append(images, img)
	}
	return images, nil
}

func (a Apple) RemoveImage(ctx context.Context, tag string) error {
	_, err := a.output(ctx, "image", "delete", tag)
	return err
}

func (a Apple) json(ctx context.Context, into any, args ...string) error {
	out, err := a.output(ctx, args...)
	if err != nil {
		return err
	}
	if err := json.Unmarshal(out, into); err != nil {
		return fmt.Errorf("%s %s: unexpected JSON: %w", a.CLI, strings.Join(args, " "), err)
	}
	return nil
}

func (a Apple) output(ctx context.Context, args ...string) ([]byte, error) {
	cmd := exec.CommandContext(ctx, a.CLI, args...)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	return out, explain(err, stderr.Bytes())
}

// explain turns a failed call into something a person can act on.
func explain(err error, stderr []byte) error {
	switch msg := string(bytes.TrimSpace(stderr)); {
	case err == nil:
		return nil
	case errors.Is(err, exec.ErrNotFound):
		return errors.New("Apple `container` is not installed: https://github.com/apple/container/releases")
	case msg != "":
		return fmt.Errorf("container: %s (is it running? `container system start`)", msg)
	default:
		return fmt.Errorf("container: %w", err)
	}
}
