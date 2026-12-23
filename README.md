# pic

**Run a coding agent without giving it your keys or your network.**

`pic` runs [Pi](https://pi.dev) in a VM on your Mac with no network card and none
of your keys. Its only way out is `pic`, which adds the keys, refuses what you
haven't allowed, and shows you every request.

![pic ui: each box, and what it reached or was refused](docs/gui-boxes.png)

## Install

On an Apple silicon Mac with macOS 26 and Apple's
[`container`](https://github.com/apple/container/releases) 1.7.1 or later:

```sh
container system start
git clone https://github.com/TanGentleman/tan-toolchains ~/code/pic
cd ~/code/pic && scripts/build.sh
mkdir -p ~/.local/bin && ln -sf ~/code/pic/pic ~/.local/bin/pic   # or anywhere on your PATH
```

## Use

```sh
cd ~/code/my-project
pic                   # Pi, in this folder; asks once for an OpenRouter key
pic allow pypi.org    # let it reach a site
pic ui                # watch it, and change what it may reach
```

The first run builds the VM image, which takes a few minutes.

## Zero egress

[Serve a model on your Mac](docs/GUIDE.md#a-model-on-your-mac) with oMLX, Ollama or the like. No key needed.

```sh
pic check -p offline  # test that the box reaches that server and nothing else
pic run -p offline
```

## Limits

- Pi can change anything in the folder you share, git hooks included. Review before you run it.
- Pi can send what it reads to anything you allow. GitHub counts.
- Pi can't copy a key, but can use it while it runs.
- Your model server is outside the box. What it sends is up to it.

[Guide](docs/GUIDE.md) · [Design](docs/DESIGN.md) · [References](docs/REFERENCES.md) · [Working on pic](AGENTS.md)
