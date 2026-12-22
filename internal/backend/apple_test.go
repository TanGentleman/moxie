package backend

import (
	"os"
	"path/filepath"
	"testing"
)

// testdata was captured from container 1.7.1 on a Mac, then trimmed. Refresh
// it with: container list --all --format json; container image list --format json
func recorded(t *testing.T, file string) Apple {
	abs, _ := filepath.Abs("testdata/" + file)
	cli := filepath.Join(t.TempDir(), "container")
	os.WriteFile(cli, []byte("#!/bin/sh\ncat '"+abs+"'\n"), 0o755)
	return Apple{CLI: cli}
}

func TestBoxes(t *testing.T) {
	boxes, err := recorded(t, "list.json").Boxes(t.Context())
	if err != nil || len(boxes) != 1 {
		t.Fatalf("%v, %+v", err, boxes)
	}
	if b := boxes[0]; b.Name != "pi-proxy" || b.State != "running" || b.Started.IsZero() {
		t.Errorf("%+v", b)
	}
}

func TestImages(t *testing.T) {
	images, err := recorded(t, "image-list.json").Images(t.Context())
	if err != nil || len(images) != 1 {
		t.Fatalf("%v, %+v", err, images)
	}
	if i := images[0]; i.Tag != "pi-full:local" || i.Labels["pi-container.pi-version"] != "1.10.0" || i.Size == 0 || i.Created.IsZero() {
		t.Errorf("%+v", i)
	}
}
