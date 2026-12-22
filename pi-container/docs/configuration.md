# Configuration

The reference for every setting, file, flag and variable. A change to one
updates this file, the `--help` text and the tests together. Commands run from
`pi-container/`.

## Run settings

Three settings decide a run. Each comes from its flag, then the env var in the
shell, then [`machine.env`](#machine-file), then the default:

| Setting | Flag | Env var | Values | Default |
| --- | --- | --- | --- | --- |
| image | `--image PACK` | `PI_IMAGE` | `min`, `full`, `zig` ([packs](#image-packs)); the flag also takes `tools` and `editor` with `--manual` | `full` |
| egress | `--egress PROFILE` | `PI_EGRESS` | `standard`, `offline`, or [your own](#egress-profiles) | `standard` |
| model_url | `--model-url URL` | `PI_MODEL_URL` | a [provider](#model-providers): `openrouter`, `anthropic`, `openai`, `google`, or your own; or `http://HOST:PORT` with no path (no key) | `openrouter` |

- Bad values, and pairs that cannot work, are refused before anything starts.
- `HOST` may be `gateway`: the default container network's IPv4 gateway, which
  is the Mac. The server there must speak OpenAI-compatible `/v1` and `/health`.
- `run.sh config` prints the values and the source of each; `config --json`
  is the same for programs. `check` starts with it.
- A fleet node reads its config once, when `pic serve` starts, and every turn
  runs with exactly that. A turn still checks `machine.env`, so an edit that
  makes it invalid fails every turn; a valid edit waits for a restart.

### Machine file

`$PIC_HOME/machine.env` (default `~/.pic/machine.env`) holds what differs
between Macs. `run.sh`, `pic serve` and `spikes/local-model` read it; no tool
writes it.

```sh
# pic machine v1, 128 GB Mac with a local model
PI_IMAGE=min
PI_EGRESS=offline
PI_MODEL_URL=http://gateway:8090
LOCAL_MODEL_CONTEXT=262144
LOCAL_MODEL_REQUESTS=2
```

- Line 1 starts `# pic machine v1`. Then blank lines, `#` comments and
  `NAME=value`: no quotes, `export` or expansion. An empty value sets nothing.
- Names, each once: `PI_IMAGE`, `PI_EGRESS`, `PI_MODEL_URL`,
  `PI_MODEL_CONTEXT`, `LOCAL_MODEL`, `LOCAL_MODEL_CONTEXT`,
  `LOCAL_MODEL_REQUESTS`, `LOCAL_MODEL_SERVER_ARGS`. Anything else is refused.
- It decides where your prompts go, so it is refused unless you own it and
  group and others cannot write it (`chmod go-w`). A symlink's target is
  checked. It holds no secrets.

### Model providers

A provider is a cloud API. `pi-proxy` intercepts its hosts and adds the key
from the [env file](#host-env-file); Pi holds a placeholder in the key's
variable.

| Provider | Key | Hosts | Header |
| --- | --- | --- | --- |
| `openrouter` | `OPENROUTER_API_KEY` | `openrouter.ai`, `*.openrouter.ai` | `Authorization: Bearer KEY` |
| `anthropic` | `ANTHROPIC_API_KEY` | `api.anthropic.com` | `x-api-key: KEY` |
| `openai` | `OPENAI_API_KEY` | `api.openai.com` | `Authorization: Bearer KEY` |
| `google` | `GEMINI_API_KEY` | `generativelanguage.googleapis.com` | `x-goog-api-key: KEY` |

- One provider per run: the others' hosts are refused, and `/model` lists only
  this provider's models.
- Pi starts on the settings file's `defaultModel` only when `defaultProvider`
  is this provider; `check` warns when it is not.
- With an http `model_url`, Pi's openrouter calls go to that server with the
  placeholder, and no key is read.

Your own provider is `$PI_CONFIG_DIR/providers/NAME.json`, `NAME` being Pi's
provider id (`pi --list-models`). It cannot replace a built-in:

```json
{"v": 1, "about": "DeepSeek's API", "hosts": ["api.deepseek.com"],
 "key": "DEEPSEEK_API_KEY", "header": "Authorization", "prefix": "Bearer ",
 "check": {"path": "/models"}}
```

| Field | Meaning |
| --- | --- |
| `hosts` | 1 to 16 lowercase host names; `*.DOMAIN` matches one label. None may also be tunnelled. |
| `key` | The variable Pi reads for this provider, also its env-file name. Ends in `_KEY` or `_TOKEN`; never `GITHUB_TOKEN`. |
| `header`, `prefix` | The request gets `HEADER: PREFIX KEY`. Pi's own auth headers are removed. Keys in the URL are not supported. |
| `placeholder` | Optional: what Pi holds, 8 to 64 of `A-Za-z0-9._-`. |
| `check` | Optional: `{"path", "headers"}`, a GET that answers 2xx with a good key. Without it, `check` only warns. |

### Model context

Pi compacts a conversation as it nears the model's context window, which it
takes from its catalog. A model on the Mac holds far fewer tokens. So with an
http `model_url`, `run.sh` mounts a read-only `models.json` that gives every
openrouter model Pi offers a window of `PI_MODEL_CONTEXT` tokens, and caps a
reply at a quarter of it (at most 32768).

It is `PI_MODEL_CONTEXT`, else `LOCAL_MODEL_CONTEXT`, else 65536; 32768 to
1048576. For `spikes/local-model`, set only `LOCAL_MODEL_CONTEXT`, in
`machine.env`: the server and Pi then agree. `check` fails when Pi's value is
larger than the server's `context_length`.

A run with an http `model_url` is refused when the settings file's
`defaultProvider` is not `openrouter`, since only those calls are routed.

## Host env file

`$PI_CONFIG_DIR/env`, or `PI_ENV_FILE`: secrets only, mode 600 or 400. It is
optional when no provider key is needed.

| Key | Notes |
| --- | --- |
| `OPENROUTER_API_KEY`, `ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `GEMINI_API_KEY`, or your provider's | Only the run's provider's key is read. Set a spending limit. |
| `GITHUB_TOKEN` | Optional. Fine-grained, **Only select repositories**, **Contents: Read and write**, nothing else; add **Pull requests: Read and write** only if Pi should open PRs. Anything in the VM can use it to push any branch of those repos, so protect your default branch with a ruleset. |
| `GIT_AUTHOR_NAME`, `GIT_AUTHOR_EMAIL` | Optional commit identity. `GIT_COMMITTER_*` only when the committer differs. |
| `PI_EXTRA_TUNNEL` | Optional, not a secret: [extra tunnel hosts](#extra-tunnel-hosts). |

`run.sh` writes filtered copies, below `$PI_CONFIG_DIR`:

| File | Holds |
| --- | --- |
| `proxies/ID/private/proxy.env` | The provider's key, for that route's proxy; empty with an http `model_url` |
| `proxies/ID/certs/ca.pem` | That proxy's CA, the only file of it Pi sees |
| `private/run-PID.env` | One run's commit identity and GitHub token, plus the real key with `--allow-egress`. Removed by the next start after the run ends. |
| `pi-models/` | [Model context](#model-context) files |

## Settings file

`$PI_CONFIG_DIR/settings.json`, or `PI_SETTINGS_FILE`, is Pi's settings for
every instance of a profile. `run.sh` creates it, starting on the run's
provider, and mounts it read-only. Edit it on the Mac; changes apply on the
next launch. What Pi would save there (`/settings`, `Ctrl+S` in `/model`,
`/thinking` and `/scoped-models`, `pi install`) lasts for the session at most.

After a `PI_VERSION` bump, set `lastChangelogVersion` to the new version, or
delete the file if you never edited it; `check` warns when it is stale.

## Image packs

`./build.sh PACK` builds one pack, `all` every pack.

| Pack | Tag | Contents |
| --- | --- | --- |
| `min` | `pi-min:local` | Pi, git, jq, ripgrep, fd |
| `full` | `pi-full:local` | min + `gh` + enforcer |
| `zig` | `pi-zig:local` | full + Zig, zigpeek and its Pi skill, Neovim, ZLS |
| `tools` | `pi-tools:local` | Zig, zigpeek, enforcer, git, jq, ripgrep, fd; no Pi |
| `editor` | `pi-editor:local` | tools + Neovim, ZLS; no Pi |

`run.sh images` lists them with their capabilities, and which are built or
stale. Each mode refuses an image that lacks what it needs. Extra
`container build` options go after the pack: `./build.sh min --no-cache`.

`./build.sh fleet` is not a pack: it tests `fleet`, then builds
`fleet/bin/fleetd` for macOS in a Go image pinned by digest.

### Stale images

`build.sh` labels an image with a hash of its sources: `Dockerfile`, all of
`enforcer/` for packs with it, and all of `zigpeek/` for the Zig packs. Every
command that runs an image refuses one whose hash is missing or differs from
the checkout. `./build.sh stale` rebuilds those.

Every file in those folders counts, untracked ones too, as in the build
itself (not `.zig-cache`, `zig-out` or `.DS_Store`). After an edit that changes
nothing in the image, `PI_ALLOW_STALE_IMAGE=1` runs it as it is; fleet turns
never get it.

## Egress profiles

A profile is `egress/NAME.json`, or your own
`$PI_CONFIG_DIR/egress/NAME.json`, which cannot replace a built-in:

```json
{"v": 1, "about": "one line", "tunnel": ["github.com"], "model_url": "any", "github_token": true}
```

- `tunnel`: exact host names `pi-proxy` passes through on port 443.
- `model_url`: `any`, or `private`: only an http `model_url` on `gateway` or a
  private IPv4 address.
- `github_token`: whether Pi may get `GITHUB_TOKEN`.

`standard` tunnels GitHub, allows any model_url and gives Pi the token.
`offline` tunnels nothing, requires a private model_url and gives no token.
Only `standard` allows `--manual` and `--allow-egress`.

Each route (tunnel, provider or model server, network) has its own proxy,
`pi-proxy[-PROFILE]-ID`, with its own port, CA and key file. Runs on different
routes work side by side. A proxy stays up after its runs end;
`run.sh proxy-stop` deletes them all. A changed key or `proxy.py` replaces the
route's proxy on its next use, and runs then using it lose their connection.

### Pushing and mirrors

Pi can push when the profile tunnels `github.com` and allows the token, the
env file has one, and the pack has `gh`. Otherwise commits stay in the clone
volume, or in a fleet session's `repo.bundle`, and `--clone O/R` clones
`$PI_CONFIG_DIR/mirrors/O/R.git`, mounted read-only, if it exists, else the
public repo from GitHub. How to make a mirror and take work out:
[playbook 5](../../docs/playbooks.md#5-no-github-token).

`--manual` and `--allow-egress` always clone from GitHub.

### Extra tunnel hosts

`PI_EXTRA_TUNNEL`, in the shell or else the env file, adds hosts to the
profile's `tunnel`:

```sh
PI_EXTRA_TUNNEL=https://NAME.convex.site run.sh --egress offline --model-url http://gateway:8090 pi
```

Comma-separated host names, or `https://HOST` with no path or port; at most 64
hosts with the profile's. `config` shows them. `--manual` and `--allow-egress`
ignore it.

## Flags

### `run.sh`

| Flag or command | Effect |
| --- | --- |
| `COMMAND [ARG...]` | Run in the locked container instead of `pi`, e.g. `run.sh bash`. |
| `--image`, `--egress`, `--model-url` | [Run settings](#run-settings) for this run. |
| `--instance NAME` | Separate sessions and agent volume. |
| `--scratch` | No agent volume: sessions and installs end with the run. The folder or clone is still mounted. |
| `--clone O/R` | Work on a clone kept in a volume instead of the current folder. |
| `--manual [CMD]` | Shell without Pi or the lock. See [Manual mode](manual.md). |
| `--allow-egress` | Pi with full network and the real key. See [Egress mode](egress.md). |
| `--fleet-state DIR` | One fleet turn, used by `pi-ctr`: keeps no volume and mounts only `DIR`. |
| `check [O/R]` | Check the config, keys, proxy, provider or model server, GitHub and the egress lock from inside a VM. |
| `config [--json]`, `images` | Print the effective settings; list the packs. |
| `proxy`, `proxy-stop` | Follow this route's proxy log; delete the profile's proxies. |
| `serve [--check]` | Run a [fleet](../../fleet/README.md) node; `--check` only checks. |

### `clear.sh`

| Command | Effect |
| --- | --- |
| `list` | Profiles, instances, sessions and clone volumes. |
| `save` | Copy an instance's session files to `PI_BACKUP_DIR`. |
| `export`, `import DIR` | Back up every pi volume, without `auth.json`; recreate them. |
| `nuke agent` | Save, then delete an instance's agent volume. |
| `nuke clones` | Delete an instance's clone volumes. |
| `nuke profile` | Delete the profile's volumes (sessions saved first), proxies, network and proxy image. |
| `nuke all` | `nuke profile`, then the effective agent image and the builder cache. |

`--instance NAME` scopes `save`, `nuke agent` and `nuke clones`; `--image PACK`
picks the image; `--yes` skips the confirmation.

## Environment variables

| Variable | Default | Effect |
| --- | --- | --- |
| `PIC_HOME` | `~/.pic` | Root of everything below. Another root does not share this one's lock. |
| `PI_CONFIG_DIR` | `~/.pic/config` | The [profile](operations.md#profiles-and-instances). |
| `PI_ENV_FILE`, `PI_SETTINGS_FILE` | in the profile | Env and settings files. |
| `PI_BACKUP_DIR` | `~/.pic/backups` | `clear.sh`'s backups. |
| `PI_INSTANCE`, `PI_CLONE` | `default`, unset | Defaults for `--instance` and `--clone`. |
| `PI_ALLOW_STALE_IMAGE` | unset | `1` runs a [stale image](#stale-images). |
| `PI_CPUS`, `PI_MEMORY` | `4`, `4G` | Size of Pi's VM. |
| `PI_MODEL_CONTEXT` | see [Model context](#model-context) | Context window for an http `model_url`. |
| `LOCAL_MODEL*` | | `spikes/local-model`'s settings: [its guide](../../spikes/local-model/GUIDE.md#8-model-file-reference). |
| `PI_NVIM_CONFIG`, `PI_NVIM_DATA`, `PI_NVIM_STATE`, `PI_NVIM_CACHE` | in the profile | [Neovim paths](manual.md). |
| `PI_AGENT_VOLUME`, `PI_PROXY_IMAGE`, `PI_NETWORK_NAME`, `PI_LOCKED_SUBNET` | from the profile | Names and subnet. |
| `PI_PROXY_PORT` | from the route | One fixed proxy port. Setting it lets a run left over from one route reach another route's proxy if that proxy takes its address. |
| `PI_PROXY_WAIT`, `PI_LOCK_WAIT` | `90`, `120` | Seconds to wait for the proxy, and for the host lock. |
| `CONTAINER_CLI` | `container` | The CLI to run. |

`TZ` and `COLORTERM` pass through to the VM.

| Path in `PIC_HOME` | Holds |
| --- | --- |
| `config/` | The default profile: `env`, `settings.json`, `egress/`, `providers/`, `mirrors/`, `nvim*/`, and what `run.sh` generates |
| `profiles/NAME/` | Other profiles, by convention |
| `backups/`, `fleet/` | Session backups; fleetd's sessions, blobs and logs |
| `machine.env`, `lock` | [Machine file](#machine-file); the lock for image, network and cache changes |

`run.sh` refuses to mount a project inside `PIC_HOME`.

## Image build arguments

`./build.sh PACK --build-arg NAME=VALUE`; defaults are in `Dockerfile`:
`PI_VERSION`, `ZIG_VERSION`, `ZIG_PUBKEY`, `NVIM_VERSION`, `NVIM_SHA256`,
`ZLS_VERSION` (must equal `ZIG_VERSION`) and `ZLS_SHA256`.
