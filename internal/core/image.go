package core

import (
	"context"
	"crypto/sha256"
	_ "embed"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/TanGentleman/pi-container/internal/backend"
)

//go:embed files/Dockerfile
var baseDockerfile string

const (
	baseImage   = "pi"
	sourceLabel = "pic.source" // hash of the Dockerfile an image was built from
	imageSuffix = ".Dockerfile"
)

// Image is a named Dockerfile and what was built from it.
type Image struct {
	Name       string    `json:"name"`
	State      string    `json:"state"` // ready, stale or missing
	Created    time.Time `json:"created,omitzero"`
	Size       int64     `json:"size"`
	Dockerfile string    `json:"dockerfile"`
}

// dockerfile returns the base, plus the lines of images/NAME.Dockerfile.
func (c *Core) dockerfile(name string) (string, error) {
	if name == baseImage {
		return baseDockerfile, nil
	}
	if !validName.MatchString(name) {
		return "", fmt.Errorf("bad image name %q", name)
	}
	extra, err := os.ReadFile(c.path("images", name+imageSuffix))
	if errors.Is(err, fs.ErrNotExist) {
		return "", fmt.Errorf("no image %q: put the lines it adds to the base image in %s", name, c.path("images", name+imageSuffix))
	}
	return baseDockerfile + "\n" + string(extra), err
}

// imageTag has no slash on purpose: such names belong to Docker's own library,
// so a missing image can never be pulled from a stranger.
func imageTag(name string) string { return "pic-" + name + ":local" }

func sourceHash(dockerfile string) string {
	sum := sha256.Sum256([]byte(dockerfile))
	return hex.EncodeToString(sum[:8])
}

func (c *Core) Images(ctx context.Context) ([]Image, error) {
	built, err := c.Backend.Images(ctx)
	if err != nil {
		return nil, err
	}
	names := []string{baseImage}
	files, _ := filepath.Glob(c.path("images", "*"+imageSuffix))
	for _, f := range files {
		if name := strings.TrimSuffix(filepath.Base(f), imageSuffix); validName.MatchString(name) && name != baseImage {
			names = append(names, name)
		}
	}
	images := []Image{}
	for _, name := range names {
		src, err := c.dockerfile(name)
		if err != nil {
			return nil, err
		}
		img := Image{Name: name, State: "missing", Dockerfile: src}
		for _, b := range built {
			if b.Tag == imageTag(name) {
				img.State, img.Created, img.Size = "stale", b.Created, b.Size
				if b.Labels[sourceLabel] == sourceHash(src) {
					img.State = "ready"
				}
			}
		}
		images = append(images, img)
	}
	return images, nil
}

// BuildImage builds an image from its current Dockerfile.
func (c *Core) BuildImage(ctx context.Context, name string, out io.Writer) error {
	src, err := c.dockerfile(name)
	if err != nil {
		return err
	}
	return c.Backend.Build(ctx, backend.Build{
		Tag: imageTag(name), Dockerfile: src, Labels: map[string]string{sourceLabel: sourceHash(src)},
	}, out)
}

func (c *Core) RemoveImage(ctx context.Context, name string) error {
	return c.Backend.RemoveImage(ctx, imageTag(name))
}

// ensureImage builds an image that is missing or whose Dockerfile changed.
func (c *Core) ensureImage(ctx context.Context, name string, out io.Writer) error {
	if _, err := c.dockerfile(name); err != nil {
		return err
	}
	images, err := c.Images(ctx)
	if err != nil {
		return err
	}
	for _, img := range images {
		if img.Name == name && img.State != "ready" {
			fmt.Fprintf(out, "pic: building image %q (%s)\n", name, img.State)
			return c.BuildImage(ctx, name, out)
		}
	}
	return nil
}
