# pi-container

`pic` runs the [Pi](https://pi.dev) coding agent in a box: a VM on your Mac
that has **no network card and none of your keys**. Its only way out is a
socket answered by `pic`, which adds the keys, passes the sites you allow,
refuses the rest, and shows you all of it.

![The GUI: running and past boxes, and what each one reached or was refused](docs/gui-boxes.png)

## Set up

You need an Apple silicon Mac on macOS 26 with Apple's
[`container`](https://github.com/apple/container/releases) 1.7.1 or later
(install the signed `.pkg`). There is no download of `pic` yet; build it:

```sh
container system start
git clone -b container-bootstrap-10 https://github.com/TanGentleman/tan-toolchains ~/code/pic
cd ~/code/pic && scripts/build.sh       # uses Go if you have it, else a container
mkdir -p ~/.local/bin && ln -sf ~/code/pic/pic ~/.local/bin/pic   # any folder on your PATH will do
pic build                               # the image: needs the internet, takes minutes
```

Then choose a model:

- **On your Mac, with no key and nothing sent out:** see [below](#a-model-on-your-mac).
- **OpenRouter:** run `pic` in a project. It asks for your key.
- **Anthropic, OpenAI or Google:** `pic secret ANTHROPIC_API_KEY` (or
  `OPENAI_API_KEY`, `GEMINI_API_KEY`), then change the profile's model in `pic ui`.

For GitHub, run `pic secret GITHUB_TOKEN`; without it Pi can only read public
repos. Use a fine-grained token for only the repos you need, with *Contents* and
*Pull requests* read and write. Give model keys a spending limit.

## A model on your Mac

The `offline` profile reaches a model server on your Mac and nothing else.

1. Start a server with an OpenAI-compatible API.
2. If it is not the first one below, open `pic ui`, *Services*, and fill in
   `local`: address, model, and the context the server gives it (32768 tokens or
   more). If the server wants a key, press *It needs one*.
3. In your project:

   ```sh
   pic check -p offline    # shows what the box may reach, and tests it
   pic run -p offline
   ```

| Server | Address | Model |
| --- | --- | --- |
| [`model serve`](https://github.com/TanGentleman/tan-toolchains/tree/container-bootstrap-9/spikes/local-model), this repo's oMLX setup | as shipped, `http://127.0.0.1:8090/v1` | any name works |
| [oMLX](https://github.com/jundot/omlx) | `http://127.0.0.1:8000/v1` | its folder name |
| Ollama | `http://127.0.0.1:11434/v1` | as in `ollama list` |

pic calls the server from your Mac, so it can stay on `127.0.0.1`.

**What offline promises.** pic refuses to start an offline box, or to answer a
running one, if its profile allows a site or uses a service that is not on this
Mac. `pic allow` cannot change that. Its sessions are kept apart, so other boxes
cannot read them. When a box ends, pic prints what it reached; `pic ui` lists
every request. **What it does not:** the model server is outside the box, and
what it sends is up to it. Do not pick a cloud model in Ollama; set
`HF_HUB_OFFLINE=1` for servers that load from Hugging Face.

To make `offline` what plain `pic` uses, press *Make default* in its profile.
After a pic upgrade, run `pic build` once while online.

## Use

```sh
cd ~/code/my-project
pic                              # Pi here; its edits land in this folder
pic run "fix the failing test"   # with a first prompt
pic run -- --continue            # Pi's own flags go after --
pic run -p open                  # another profile; flags go before the prompt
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
| `offline` | only a model server on this Mac; [the details](#a-model-on-your-mac) |

![A profile: the box on the left, its way out on the right](docs/gui-profiles.png)

Edit them in the GUI, which writes `~/.pic/config.json`; new services, `env` and
`"offline": true` go in that file by hand. Egress changes reach running boxes at
once, but connections already open stay open.

- **`allow`** lists sites passed through untouched: `pypi.org`, `*.npmjs.org`
  or `*`. pic sees the name, not the content. Only public addresses, only https.
- **`services`** names APIs pic calls for the box, adding the key if there is one.
  Another one is a few lines:

  ```json
  "deepseek": {"upstream": "https://api.deepseek.com", "auth": "Authorization: Bearer $DEEPSEEK_API_KEY", "pi": {}}
  ```

  `$NAME` is a secret. `pi` makes it a model provider in Pi: `{}` if Pi already
  knows that name, otherwise its entry for Pi's
  [`models.json`](https://pi.dev/docs/latest/models-configuration.md) without
  `baseUrl` and `apiKey`, as `local` has.
- **`env`** puts variables in the box. `{"NPM_TOKEN": "$NPM_TOKEN"}` hands Pi
  the real secret, so use it only for what no service covers.

## Your files

All of it is in `~/.pic`:

| Path | What |
| --- | --- |
| `config.json` | profiles and services |
| `secrets.env` | keys, readable only by you |
| `agent/` | Pi's folder for every box: `AGENTS.md`, `skills/`, `extensions/`, `settings.json` |
| `images/NAME.Dockerfile` | lines added to the base image, such as `RUN apt-get update && apt-get install -y golang`; use it with `"image": "NAME"` |
| `sessions/` | every conversation, one folder per project, and one for its offline boxes |
| `runs/` | per box: what it was given, and `egress.jsonl`, for 30 days |

`pic import ~/.pi/agent/sessions/*/*.jsonl` adopts sessions from a Pi on the Mac.

pic never changes an existing `config.json`. To get the profiles of a newer pic,
rename it and run pic; keys and sessions stay.

## What the box does and does not protect

It protects your other files, your keys, your Mac's services, your LAN and
your tailnet, even if Pi or something it installs turns hostile.

It does not protect:

- **The folder you share.** Pi can change anything in it, `.git/hooks` and
  build scripts included, and those run on your Mac when you use them. Review
  changes, or share a clone you only pull from.
- **What Pi reads.** It can send it to any service or site you allow. GitHub
  counts: anyone can own a repo there. If that matters, use the `offline` profile.
- **What your keys allow.** Pi cannot copy a key, but it can use it while it runs.
- **Your Mac's time and disk.** A box is limited in CPU and memory, not in how
  much it writes to the shared folder.

## More

[docs/DESIGN.md](docs/DESIGN.md) says how it works and why, and what is left
to do. [docs/REFERENCES.md](docs/REFERENCES.md) links what it is built on.
[AGENTS.md](AGENTS.md) is for changing it.

**Coming from tan-toolchains v10?** First push any work in clone volumes and run
`clear.sh save` for each instance. Then `cp ~/.pic/config/env ~/.pic/secrets.env`,
and `pic import` the `.jsonl` files under `~/.pic/backups`. The rest of it stays
on the branch `container-bootstrap-9`.
