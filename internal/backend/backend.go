// Package backend is the one place that knows which program runs boxes.
//
// A backend knows nothing about Pi, profiles or egress. It must keep one
// promise: a box has no network. Its only link out is a Unix socket among
// its mounts. A backend that cannot promise that must return an error.
package backend

import (
	"context"
	"io"
	"time"
)

type Backend interface {
	// Run starts a box, attaches it to stdio, and returns its exit status
	// when it ends. The box is deleted then.
	Run(ctx context.Context, s Spec, stdio Stdio) (int, error)
	// Boxes lists the running boxes.
	Boxes(ctx context.Context) ([]Box, error)
	Stop(ctx context.Context, name string) error

	Build(ctx context.Context, b Build, out io.Writer) error
	Images(ctx context.Context) ([]Image, error)
	RemoveImage(ctx context.Context, tag string) error
}

// Spec is everything a box is made of.
type Spec struct {
	Name    string
	Image   string
	CPUs    int
	Memory  string // "4G"
	Dir     string // working directory inside the box
	Mounts  []Mount
	EnvFile string // NAME=value lines, taken literally
	Command []string
}

// Mount shares a host folder, or a Unix socket the host listens on.
type Mount struct {
	Host, Box string
	ReadOnly  bool
}

type Stdio struct {
	In       io.Reader
	Out, Err io.Writer
	TTY      bool
}

type Box struct {
	Name    string    `json:"name"`
	Started time.Time `json:"started"`
}

type Build struct {
	Tag        string
	Dockerfile string // contents; there is no build context
	Labels     map[string]string
}

type Image struct {
	Tag     string
	Labels  map[string]string
	Created time.Time
	Size    int64
}
