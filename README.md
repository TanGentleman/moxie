<div align="center">

<img src="docs/moxie.svg" alt="A cat in a box with no network and no keys. Its one door leads to moxie, which adds a key or refuses." width="820">

# moxie

**Run a coding agent without giving it your keys or your network.**

[![test](https://github.com/TanGentleman/moxie/actions/workflows/test.yml/badge.svg)](https://github.com/TanGentleman/moxie/actions/workflows/test.yml)
![macOS 26, Apple silicon](https://img.shields.io/badge/macOS_26-Apple_silicon-1f6f5c?logo=apple)
![Docker: not needed](https://img.shields.io/badge/Docker-not_needed-1f6f5c?logo=docker&logoColor=white)
![Go dependencies: 0](https://img.shields.io/badge/Go_dependencies-0-1f6f5c?logo=go&logoColor=white)

</div>

With Apple's [`container`](https://github.com/apple/container/releases) 1.7.1 or later:

```sh
container system start
git clone https://github.com/TanGentleman/moxie ~/code/moxie
cd ~/code/moxie && scripts/build.sh
mkdir -p ~/.local/bin && ln -sf ~/code/moxie/moxie ~/.local/bin/moxie   # or anywhere on your PATH
```

```sh
cd ~/code/my-project
moxie                   # Pi, in this folder; the first run builds its VM image, which takes minutes
moxie allow pypi.org    # let it reach a site
moxie run -p offline    # only a model on your Mac
moxie ui                # every request, allowed or refused
```

![moxie ui: each box, and what it reached or was refused](docs/gui-boxes.png)

[Guide](docs/GUIDE.md) · [Limits](docs/GUIDE.md#limits) · [Design](docs/DESIGN.md) · [Working on moxie](AGENTS.md)
