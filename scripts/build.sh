#!/bin/bash
# Builds ./moxie: with Go if this machine has it, else inside a container.
set -euo pipefail
cd "$(dirname "$0")/.."
build="go build -trimpath -o moxie ./cmd/moxie"
if command -v go >/dev/null; then $build
else container run --rm -v "$PWD:/src" -w /src -e CGO_ENABLED=0 -e GOFLAGS=-buildvcs=false -e GOOS=darwin -e GOARCH=arm64 golang:1.25 $build
fi
echo "built $PWD/moxie"
