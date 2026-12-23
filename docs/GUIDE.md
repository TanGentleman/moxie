# Guide

`moxie help` lists the commands. The first box builds the image, which needs the
internet and takes minutes; so does the first one after a moxie upgrade changes
it. `moxie build` does it ahead of time.

## Models and keys

- **OpenRouter:** `moxie` asks for the key.
- **Anthropic, OpenAI or Google:** `moxie secret ANTHROPIC_API_KEY` (or
  `OPENAI_API_KEY`, `GEMINI_API_KEY`), then change the profile's model in `moxie ui`.
- **GitHub:** `moxie secret GITHUB_TOKEN`. Without it Pi can only read public repos.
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

moxie calls the server from your Mac, so it can stay on `127.0.0.1`.

**What offline promises.** moxie refuses to start an offline box, or to answer a
running one, if its profile allows a site or uses a service that is not on this
Mac. `moxie allow` cannot change that. Its sessions are kept apart, so other boxes
cannot read them. When a box ends, moxie prints what it reached; `moxie ui` lists
every request.

**What it does not.** It cannot hold back the server itself. Do not pick a cloud
model in Ollama; set `HF_HUB_OFFLINE=1` for servers that load from Hugging Face.

To make `offline` what plain `moxie` uses, press *Make default* in its profile.

## Everyday use

```sh
moxie run "fix the failing test"   # with a first prompt
moxie run -p open                  # another profile; flags go before the prompt
moxie run -- --continue            # Pi's own flags go after --
moxie sh                           # a shell in the same kind of box
```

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
`"offline": true` go in that file by hand. Egress changes reach running boxes at
once, but connections already open stay open.

- **`allow`** lists sites passed through untouched: `pypi.org`, `*.npmjs.org`
  or `*`. moxie sees the name, not the content. Only public addresses, only https.
- **`services`** names APIs moxie calls for the box, adding the key if there is one.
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

All of it is in `~/.moxie`:

| Path | What |
| --- | --- |
| `config.json` | profiles and services |
| `secrets.env` | keys, readable only by you |
| `agent/` | Pi's folder for every box: `AGENTS.md`, `skills/`, `extensions/`, `settings.json` |
| `images/NAME.Dockerfile` | lines added to the base image, such as `RUN apt-get update && apt-get install -y golang`; use it with `"image": "NAME"` |
| `sessions/` | every conversation, by project |
| `runs/` | per box: what it was given, and `egress.jsonl`, for 30 days |

`moxie import ~/.pi/agent/sessions/*/*.jsonl` adopts sessions from a Pi on the Mac.

An upgrade never changes your `config.json`. To get the profiles of a newer moxie,
rename it and run moxie; keys and sessions stay.

## What the box protects

Your other files, your keys, your Mac's services, your LAN and your tailnet, even
if Pi or something it installs turns hostile.

## Limits

- Pi can change anything in the folder you share, git hooks and build scripts
  included. Review before you run it, or share a clone you only pull from.
- Pi can send what it reads to anything you allow. GitHub counts.
- Pi can't copy a key, but can use it while it runs.
- Your model server is outside the box. What it sends is up to it.
- A box is limited in CPU and memory, not in how much it writes to that folder.
