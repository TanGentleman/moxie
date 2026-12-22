#!/bin/bash
# Builds ./pic: with Go if this machine has it, else inside a container.
set -euo pipefail
cd "$(dirname "$0")/.."
build="go build -trimpath -o pic ./cmd/pic"
if command -v go >/dev/null; then $build
else container run --rm -v "$PWD:/src" -w /src -e CGO_ENABLED=0 -e GOFLAGS=-buildvcs=false -e GOOS=darwin -e GOARCH=arm64 golang:1.25 $build
fi
echo "built $PWD/pic; put it on your PATH: sudo ln -sf $PWD/pic /usr/local/bin/pic"
