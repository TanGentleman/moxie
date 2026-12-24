# Guide

`moxie help` lists the commands. The first run builds the image, and so does the
first after an upgrade changes it. That needs the internet; `moxie build` does it
ahead of time.

## Models and keys

- **A model provider:** `moxie` asks for an OpenRouter key; press Enter to give
  one for Anthropic, OpenAI or Google instead. Any one is enough. Without
  OpenRouter's, Pi picks a model of a provider that has a key; to choose, set
  the profile's model in `moxie ui`.
- **GitHub:** `moxie secret GITHUB_TOKEN`. Without it git can read public repos, and gh does not work.
  Use a fine-grained token for only the repos you need, with *Contents* and
  *Pull requests* read and write.

Give model keys a spending limit. `/login` inside a box is lost with it.

## A model on your Mac

1. Start a server with an OpenAI-compatible API.
2. Open `moxie ui`, *Services*, and fill in `local`: address, model, and the
   context the server gives it (32768 tokens or more). If the server wants a key,
   press *It needs one*.
3. `moxie check -p offline`, then `moxie run -p offline`.

| Server | Address | Model |
| --- | --- | --- |
| [oMLX](https://github.com/jundot/omlx) | `http://127.0.0.1:8000/v1` | its folder name |
| Ollama | `http://127.0.0.1:11434/v1` | as in `ollama list` |

Leave it on `127.0.0.1`: moxie calls it from your Mac.

**What offline promises.** moxie refuses to start an offline box, or to answer a
running one, if its profile allows a site or uses a service that is not on this
Mac. Only offline boxes can read its sessions.

The server itself is [not contained](#limits): do not pick a cloud model in Ollama,
and set `HF_HUB_OFFLINE=1` for servers that load from Hugging Face.

To make plain `moxie` offline, press *Make default* in that profile.

## Everyday use

| | |
| --- | --- |
| `moxie run "fix the failing test"` | with a first prompt |
| `moxie run -p open` | another profile; flags go before the prompt |
| `moxie run -- --continue` | Pi's own flags go after `--` |
| `moxie sh` | a shell in the same kind of box |

Quitting Pi deletes the box; the folder and the session stay.

## Profiles

A profile is a kind of box and what it may reach. Three come ready:

| Profile | Reaches |
| --- | --- |
| `default` | model providers you have a key for, and GitHub |
| `open` | the same, and any public https site |
| `offline` | only a model server on this Mac |

![A profile: the box on the left, its way out on the right](gui-profiles.png)

Edit them in the GUI, which writes `~/.moxie/config.json`; new services, `env` and
`"offline": true` go in that file by hand. Egress edits reach running boxes at
once; open connections stay open.

- **`allow`** lists sites passed through untouched: `pypi.org`, `*.npmjs.org`
  or `*`. moxie sees the name, not the content. Only public addresses, only https.
  Do not allow the host of a service, such as `github.com`: a box could then
  send your files to an account of its own there. git and gh do not need it, and
  curl can use `http://github.com`. `moxie allow` warns about it. For raw files and release downloads, allow
  `raw.githubusercontent.com` and `release-assets.githubusercontent.com`.
- **`services`** names APIs moxie calls for the box, adding the key if there is one.
  To add one:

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

All of it is in `~/.moxie`:

| Path | What |
| --- | --- |
| `config.json` | profiles and services |
| `secrets.env` | keys, readable only by you |
| `agent/` | Pi's folder for every box: `AGENTS.md`, `skills/`, `extensions/`, `settings.json` |
| `images/NAME.Dockerfile` | lines added to the base image, such as `RUN apt-get update && apt-get install -y golang`; use it with `"image": "NAME"` |
| `sessions/` | every conversation, by project |
| `runs/` | per box: what it was given, and `egress.jsonl`, with the bytes it sent, for 30 days |

`moxie import ~/.pi/agent/sessions/*/*.jsonl` adopts sessions from a Pi on the Mac.
It refuses a damaged one, says which line is wrong, and leaves the original alone.

An upgrade never changes your `config.json`. To get the profiles of a newer moxie,
rename it and run moxie; keys and sessions stay. If yours is from before
2026-12-23, remove the GitHub sites from `default`.

## What the box protects

Your other files, your keys, your Mac's services, your LAN and your tailnet, even
if Pi or something it installs turns hostile.

## Limits

- Pi can change anything in the folder you share: build scripts, editor settings,
  and `.git`, whose settings can make a mere `git status` run a command on your
  Mac. When a box ends, moxie names the git hooks and settings that changed; read
  those files before you use git there. Until then, and if moxie was killed,
  nothing warns you. To be safe, share a clone you only pull from.
- Pi can also change, delete or make up the saved sessions of that folder; those
  of offline boxes, only from an offline box. moxie marks a damaged one, but cannot
  tell whether a sound one is true, and a resumed Pi believes what it reads there.
  For what a box reached, trust `egress.jsonl`, which it cannot edit.
- Pi can send what it reads to anything you allow. GitHub counts, as far as your
  token reaches.
- Model providers count too: some fetch web pages or call other servers when a
  request [asks them to](REFERENCES.md#providers). If nothing may leave, use `offline`.
- Pi can use a service's key while it runs, but not copy it. A key in `env` it can.
- Your model server is outside the box. What it sends is up to it.
- A box is limited in CPU and memory, not in how much it writes to your disk.
