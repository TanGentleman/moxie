# pi-container

`pic` runs the [Pi](https://pi.dev) coding agent in a box: a VM on your Mac
that has **no network card and none of your keys**. Its only way out is a
socket answered by `pic`, which adds the keys, passes the sites you allow,
refuses the rest, and shows you all of it.

![The GUI: running and past boxes, and what each one reached or was refused](docs/gui-boxes.png)

## Set up

You need an Apple silicon Mac on macOS 26 with Apple's
[`container`](https://github.com/apple/container/releases) 1.7.1 or later
(install the signed `.pkg`).

```sh
container system start
mkdir -p ~/.local/bin            # any folder on your PATH will do
curl -fsSL https://github.com/TanGentleman/pi-container/releases/latest/download/pic-darwin-arm64 -o ~/.local/bin/pic
chmod +x ~/.local/bin/pic
cd ~/code/my-project && pic      # asks for your OpenRouter key, builds the image once, starts Pi
```

OpenRouter is only the default. For Anthropic, OpenAI or Google, run
`pic secret ANTHROPIC_API_KEY` (or `OPENAI_`, `GEMINI_`) and change the
profile's model in `pic ui`. For no key at all, see
[a model on your Mac](#a-model-on-your-mac). For GitHub, run
`pic secret GITHUB_TOKEN`; without it Pi can only read public repos. `pic check`
proves the seal and the keys. From source: `scripts/build.sh`.

Give keys a spending limit, and the GitHub token only the repos you need
(fine-grained; *Contents* and *Pull requests*: read and write).

## Use

```sh
cd ~/code/my-project
pic                              # Pi here; its edits land in this folder
pic run "fix the failing test"   # with a first prompt
pic run -- --continue            # Pi's own flags go after --
pic run -p open                  # another profile
pic sh                           # a shell in the same kind of box
pic allow pypi.org               # let boxes reach a site, running ones too
pic ui                           # the GUI
```

`pic help` lists the rest. Quitting Pi deletes the box; the folder and the
session stay. `/login` inside a box is lost with it, so use `pic secret`.

## Profiles

A profile is a kind of box and what it may reach. Three come ready:

| Profile | Reaches |
| --- | --- |
| `default` | model providers you have a key for, and GitHub |
| `open` | the same, and any public https site |
| `offline` | only a model server on this Mac |

![A profile: the box on the left, its way out on the right](docs/gui-profiles.png)

Edit them in the GUI or in `~/.pic/config.json`; it is the same file. Egress
changes reach running boxes at once.

- **`allow`** lists sites passed through untouched: `pypi.org`, `*.npmjs.org`
  or `*`. pic sees the name, not the content. Only public addresses, only https.
- **`services`** names APIs pic calls for the box, adding the key itself.
  Another one is a few lines:

  ```json
  "deepseek": {"upstream": "https://api.deepseek.com", "auth": "Authorization: Bearer $DEEPSEEK_API_KEY", "pi": {}}
  ```

  `$NAME` is a secret. `pi` makes it a Pi model provider: `{}` for one Pi
  knows by that name, else its entry in Pi's
  [`models.json`](https://pi.dev/docs/latest/models-configuration.md).
- **`env`** puts variables in the box. `{"NPM_TOKEN": "$NPM_TOKEN"}` hands Pi
  the real secret, so use it only for what no service covers.

## A model on your Mac

Start any server with an OpenAI-compatible API: llama.cpp, Ollama, LM Studio.
In `pic ui`, under *Services*, set the address of `local` (Ollama's is
`http://127.0.0.1:11434/v1`), the model's name as the server knows it, and the
context the server gives it. Then:

```sh
pic run -p offline
```

`127.0.0.1` is your Mac: pic makes the call, not the box, so the server need
not listen on a network. For a local model with GitHub, add the `github`
services to the profile, or `local` to `default`.

## Your files

All of it is in `~/.pic`:

| Path | What |
| --- | --- |
| `config.json` | profiles and services |
| `secrets.env` | keys, readable only by you |
| `agent/` | Pi's folder for every box: `AGENTS.md`, `skills/`, `extensions/`, `settings.json` |
| `images/NAME.Dockerfile` | lines added to the base image, such as `RUN apt-get update && apt-get install -y golang`; use it with `"image": "NAME"` |
| `sessions/` | every conversation, one folder per project |
| `runs/` | per box: what it was given, and `egress.jsonl`, for 30 days |

`pic import ~/.pi/agent/sessions/*/*.jsonl` adopts sessions from a Pi on the Mac.

## What the box does and does not protect

It protects your other files, your keys, your Mac's services, your LAN and
your tailnet, even if Pi or something it installs turns hostile.

It does not protect:

- **The folder you share.** Pi can change anything in it, `.git/hooks` and
  build scripts included, and those run on your Mac when you use them. Review
  changes, or share a clone you only pull from.
- **What Pi reads.** It can send it to any service or site you allow. GitHub
  counts: anyone can own a repo there. When that matters, use only a local model.
- **What your keys allow.** Pi cannot copy a key, but it can use it while it runs.
- **Your Mac's time and disk.** A box is limited in CPU and memory, not in how
  much it writes to the shared folder.

## More

[docs/DESIGN.md](docs/DESIGN.md) says how it works and why, and what is left
to do. [docs/REFERENCES.md](docs/REFERENCES.md) links what it is built on.
[AGENTS.md](AGENTS.md) is for changing it.

**Coming from tan-toolchains v10?** Before switching, run `clear.sh save` for
each instance. Then `cp ~/.pic/config/env ~/.pic/secrets.env` and
`pic import` the `.jsonl` files it saved under `~/.pic/backups`. Work in clone
volumes must be pushed first. Fleet, enforcer, zigpeek and the local-model
server are not part of this project; they remain on
`claude/trusting-thompson-3mde36`, and that model server works as `local`, above.
