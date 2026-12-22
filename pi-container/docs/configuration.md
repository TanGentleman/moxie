# Configuration

Source of truth for user-facing `pi-container` configuration. When adding a
flag, environment variable, generated file, pack, or build
argument, update this file, `run.sh --help` / `clear.sh help`, and the tests
in the same change. Commands run from `pi-container/`.

## Run settings

Three settings decide what a run is: the image, the egress profile, and where
model calls go. Each comes from a flag, then an env var in the shell, then
[`machine.env`](#machine-file), then the default. Set them for one Mac in
`machine.env`, or for one kind of run in an alias:

| Setting | Flag | Env var | Values | Default |
| --- | --- | --- | --- | --- |
| image | `--image PACK` | `PI_IMAGE` | `min`, `full`, `zig` ([packs](#image-packs)); the flag also takes `tools` and `editor` for `--manual` | `full` |
| egress | `--egress PROFILE` | `PI_EGRESS` | `standard`, `offline` ([egress](#egress-profiles)) | `standard` |
| model_url | `--model-url URL` | `PI_MODEL_URL` | a [provider](#model-providers): `openrouter`, `anthropic`, `openai`, `google`, or your own (each needs its key); or `http://HOST:PORT` with no path (needs no key) | `openrouter` |

```sh
alias opic='PI_IMAGE=min PI_EGRESS=offline PI_MODEL_URL=http://gateway:8090 pic --instance offline'
```

- Bad values and pairs that cannot work (offline with a provider) are
  refused before anything starts, by every command.
- `HOST` may be `gateway`: `run.sh` resolves it to the default container
  network's IPv4 gateway, the Mac's side of the bridge (e.g. `192.168.64.1`).
  A local model server for containers listens there on port 8090 and serves
  OpenAI-compatible `/v1` and `/health`.
- With an http `model_url`, Pi is told the model server's context window
  (`PI_MODEL_CONTEXT`, else `LOCAL_MODEL_CONTEXT`, else 65536 tokens), so it
  compacts before the server refuses a prompt: see [Model context](#model-context).
- Secrets never go here; they stay in the [env file](#host-env-file).
- `run.sh config` prints the effective values and the source of each (`flag`,
  `env`, `machine`, `default`); `run.sh config --json` prints
  `{"v":1,"image","tag","egress","model_url","model_context","source":{...}}`
  (`model_context` is null with a provider; `source.model_context` names
  the variable and where it came from, e.g. `LOCAL_MODEL_CONTEXT, machine`)
  and `provider` (`{"name","file","hosts","key","key_name","placeholder"}`;
  `key` is null with an http `model_url`, which needs none).
  `run.sh check` starts with the same summary.
- A fleet node is `machine.env` plus the env `pic serve` was started with.
  fleetd reads `run.sh config --json` once at start, reports it in
  `GET /v1/node`, records it in each turn's input event, and passes the
  image, egress, model_url and model context to every `pi-ctr` turn, which
  runs with exactly those. A session's model is passed to Pi with
  `--provider` set to the node's provider (`openrouter` for an http
  `model_url`). A valid edit to `machine.env` has no effect until
  `pic serve` restarts. Each turn's `run.sh` still checks the file, so an edit
  that makes it invalid or writable by others fails every turn, with
  `run.sh`'s message in the session's `stderr-N.log`, while `GET /v1/node`
  still shows the config from the start.

### Machine file

`$PIC_HOME/machine.env` (default `~/.pic/machine.env`) holds what differs
between Macs: the run settings and the sizes of the local model server. You
write it; no tool does. `run.sh`, `pic serve` (through `run.sh config`),
fleet turns and `spikes/local-model`'s `model` read it. A value in the shell
wins over the file's, and a flag wins over both.

```sh
# pic machine v1, 128 GB Mac with a local model
PI_IMAGE=min
PI_EGRESS=offline
PI_MODEL_URL=http://gateway:8090
LOCAL_MODEL_CONTEXT=262144
LOCAL_MODEL_REQUESTS=2
```

- Line 1 starts `# pic machine v1`; text after a comma is a note. Then blank
  lines, `#` comments and `NAME=value` lines. A value is the rest of the line:
  no quotes, no `export`, no expansion. An empty value sets nothing.
- Names: `PI_IMAGE`, `PI_EGRESS`, `PI_MODEL_URL`, `PI_MODEL_CONTEXT`,
  `LOCAL_MODEL`, `LOCAL_MODEL_CONTEXT`, `LOCAL_MODEL_REQUESTS`,
  `LOCAL_MODEL_SERVER_ARGS`, each once.
  Every command refuses another name, a second line for a name, another
  version, and names that look like secrets (`*_KEY`, `*_TOKEN`, `*_SECRET`,
  `*_PASSWORD`): secrets stay in the [env file](#host-env-file).
- Values are checked as the shell's are; a refusal names the file.
- `LOCAL_MODEL_SERVER_ARGS` adds flags for `spikes/local-model`'s server,
  after the model file's `server_args`, so the last value of a flag wins
  (`--memory-guard balanced` replaces the file's `aggressive`). It is split
  on whitespace and takes no quotes (`"` or `'` is refused), so no argument
  can hold a space. A flag the `model` command sets itself, or a prefix of
  one, is refused.
- `PI_MODEL_URL` sends every prompt, and the code Pi reads, to the host it
  names, so whoever can write this file decides where your work goes. Every
  command refuses it unless you own it and group and others cannot write it
  (fix: `chmod go-w ~/.pic/machine.env`). For a symlink, the target is
  checked; a dangling link, or an owner or mode that cannot be read, is
  refused. It holds no secrets, so others may read it.

### Model providers

A provider is a cloud API that `pi-proxy` sends Pi's model calls to, adding
the key from the [env file](#host-env-file). `model_url` names it. Pi holds
a placeholder in the key's variable, so Pi starts on that provider. The real
key stays in `pi-proxy`.

| Provider | Key in the env file | Host `pi-proxy` intercepts | Header it adds |
| --- | --- | --- | --- |
| `openrouter` (default) | `OPENROUTER_API_KEY` | `openrouter.ai`, `*.openrouter.ai` | `Authorization: Bearer KEY` |
| `anthropic` | `ANTHROPIC_API_KEY` | `api.anthropic.com` | `x-api-key: KEY` |
| `openai` | `OPENAI_API_KEY` | `api.openai.com` | `Authorization: Bearer KEY` |
| `google` (Gemini) | `GEMINI_API_KEY` | `generativelanguage.googleapis.com` | `x-goog-api-key: KEY` |

```sh
printf 'ANTHROPIC_API_KEY=sk-ant-...\n' >> ~/.pic/config/env   # mode 600
printf '# pic machine v1\nPI_MODEL_URL=anthropic\n' > ~/.pic/machine.env
pic check you/your-repo     # "pi-proxy routes anthropic", "api.anthropic.com answers /v1/models"
```

- One provider per run. `pi-proxy` intercepts only that provider's hosts and
  holds only its key; every other provider's host is refused like any other
  host. Changing `model_url` recreates `pi-proxy`. Its CA stays, so a running
  Pi keeps trusting it.
- Pi gets `KEY=PLACEHOLDER` (`pi-proxy-placeholder`; `sk-or-v1-placeholder`
  for openrouter) and no other provider's variable. Pi uses its settings
  file's `defaultProvider` only when it holds that provider's key. Otherwise
  it starts on its own default model for this provider. `/model` lists only
  this provider's models. `check` warns when `defaultProvider` differs. Set
  `defaultProvider` and `defaultModel` in the [settings file](#settings-file),
  or pass `pi --model`.
- `pi-proxy` removes Pi's `Authorization`, `x-api-key`, `x-goog-api-key` and
  `api-key` headers and adds the provider's own. Only header auth is
  supported; a key in the URL is not.
- `--allow-egress` gives the VM the provider's real key (in
  `private/egress.env`) instead of the placeholder.
- An http `model_url` is not a provider: Pi's openrouter calls go to that
  server with the placeholder, and no key is read.
- `check` asks `pi-proxy` which provider it routes (`/route`). It checks
  that Pi holds the placeholder and lists the provider's models, then asks
  the provider's `check` path through `pi-proxy`, and fails on a 401 or 403.

Your own provider is `$PI_CONFIG_DIR/providers/NAME.json`, where `NAME` is
Pi's provider id (`pi --list-models` shows them; fleet passes it as
`--provider`). A built-in name always means the built-in. `lib/provider.sh`
checks it:

```json
{"v": 1, "about": "DeepSeek's API", "hosts": ["api.deepseek.com"],
 "key": "DEEPSEEK_API_KEY", "header": "Authorization", "prefix": "Bearer ",
 "check": {"path": "/models"}}
```

- `hosts`: 1 to 16 lowercase host names that `pi-proxy` intercepts; `*.DOMAIN`
  matches one more label, as a certificate's wildcard does. A host can't be
  both intercepted and tunnelled: a run is refused when the egress profile or
  `PI_EXTRA_TUNNEL` tunnels one of them.
- `key`: the env-file name of the key, and the variable Pi reads for this
  provider (its `envApiKeyAuth` name; `check` fails when Pi then lists no
  models for `NAME`). Capitals, ending in `_KEY` or `_TOKEN`; never
  `GITHUB_TOKEN`.
- `header` and `prefix`: the request gets `HEADER: PREFIX KEY`. `Host`,
  `Cookie`, `Connection` and other hop-by-hop headers are refused.
- `placeholder` (optional): what Pi holds; 8 to 64 of `A-Za-z0-9._-`.
- `check` (optional): `{"path": "/v1/models", "headers": {"name": "value"}}`,
  a GET that answers 2xx with a good key. Without it, `check` only warns.

### Model context

Pi takes a model's context window from its catalog: 1,048,576 tokens for
`deepseek/deepseek-v4.1-flash-1214`, the cloud model. Pi compacts the
conversation 16384 tokens below that window. A model on the Mac holds far
fewer tokens, because its KV cache must fit in memory beside the weights. Past
that point the server refuses the prompt, and Pi stops.

So with an http `model_url`, `run.sh` mounts a `models.json` read-only at
`/root/.pi/agent/models.json`. It sets `contextWindow` to `PI_MODEL_CONTEXT`
for every openrouter model Pi offers, so a model picked with `/model` gets it
too: each id in `pi-container/pi-openrouter-models.txt` (Pi's catalog for
`PI_VERSION`; the image build fails if they differ), the settings file's
`defaultModel`, and each `--model` in the command (fleet passes a session's
model that way). It also caps one reply at `maxTokens`, a quarter of the
window and at most 32768. Pi then compacts below the window, and its summary
request fits too. With `openrouter`, no file is mounted, so Pi keeps its
catalog's window.

`pi-proxy` sends only openrouter calls to the model server, so with an http
`model_url` a run is refused when the settings file is not a JSON object or
its `defaultProvider` is not `openrouter`.

| Variable | Default | Values |
| --- | --- | --- |
| `PI_MODEL_CONTEXT`: context window, in tokens, of the model behind an http `model_url` | `LOCAL_MODEL_CONTEXT`, else `65536` | 32768–1048576 |

It must match the model server's own limit. For `spikes/local-model`, that
limit is `LOCAL_MODEL_CONTEXT` when set, so set only that, in
[`machine.env`](#machine-file): the server and Pi then read the same line. Set
`PI_MODEL_CONTEXT` only for another server. Without either, 65536 matches the
default model file's `context`. `run.sh check` compares Pi's value with the
server's `context_length`. A larger value means Pi compacts too late and stops
when the server refuses the prompt; a smaller one compacts earlier than
needed.

## Design decisions

| Decision | Default | Why |
| --- | --- | --- |
| Image | `full`: Pi, `gh`, enforcer | Zig, zigpeek, Neovim and ZLS are opt-in (`zig`); `min` is the smallest Pi image. |
| Provider key | Required for the provider model_url names (`OPENROUTER_API_KEY` for the default) | The proxy holds the real key; it goes only to that provider's hosts, and Pi holds a placeholder. An http `model_url` needs no key, so the proxy holds none. |
| Providers per run | One | `pi-proxy` intercepts one provider's hosts and holds one key; the others are refused like any host. |
| GitHub token | Optional | Pi can work on a mounted repo; without a token `--clone` takes a local mirror the Mac's own git credentials made, else a public repo, and pushes nothing. `min` has no `gh`, so it gets no token; `offline` never passes it. |
| Pi hook | Installed but disabled | `enforcer on` is per instance; no prompt is blocked by surprise. |
| Agent state | Per instance, in a volume | Sessions and extensions survive restarts and stay isolated. |
| Settings | Shared per profile, read-only | Pi cannot persist preference or install changes. |
| Manual mode | Default network, no proxy | Editor work is separate from the locked Pi path. |
| Egress | `standard` | `offline` is for local models with no internet route. |
| `--allow-egress` | Off | Runs Pi on the default network when the allowlist is too narrow; the real key enters the VM. |
| Pack capability check | Refuse missing `pi` in normal mode | A clear error beats a container that cannot start its command. |
| Egress lock | On in normal mode, `check`, and `--fleet-state` | `pi-locked` alone reaches the Mac and Tailscale's resolver. See the [network boundary](../../README.md#network-boundary). |
| `nuke all` image scope | The effective image only | Other pack tags are not deleted implicitly. |
| Build context | Repo root | Every pack but `min` compiles `../enforcer`; the Zig packs also `../zigpeek`. |
| `machine.env` trust | Yours, not writable by group or others; others may read | It decides where prompts go. A symlink's target is checked. Not checked: whether others can write its parent directory, macOS ACLs, or a change between the check and the read. |

## Host env file

The env file stays on the Mac, mode 600 or 400. The default path is
`$PI_CONFIG_DIR/env`; set `PI_ENV_FILE` to use another file. It holds only
secrets, so it is optional: only a [provider](#model-providers) model_url
and `--allow-egress` require it, for that provider's key. Without it, Pi gets no GitHub token and
no commit identity. A file that exists must be mode 600 or 400 in every mode
that reads it, even when no key is needed.

| Key | Used by | Notes |
| --- | --- | --- |
| `OPENROUTER_API_KEY` | `pi-proxy`, `--allow-egress` | Required with model_url `openrouter` (normal Pi, `check`, `proxy`, `serve`) and for `--allow-egress` on it; not read with another provider or an http `model_url`. Pi receives `sk-or-v1-placeholder` in normal mode; the proxy adds the real key. Egress mode passes the real key in `private/egress.env`. Set a credit limit. |
| `ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `GEMINI_API_KEY`, or your provider's `key` | `pi-proxy`, `--allow-egress` | The same, for model_url `anthropic`, `openai`, `google` or your own [provider](#model-providers); Pi receives `pi-proxy-placeholder`. Only the run's provider's key is read. Set a spending limit. |
| `GITHUB_TOKEN` | Pi, `check` | Optional; without it, or on `min`, which has no `gh` and gets no token, `--clone` takes a [local mirror](#egress-profiles) or a public repo and nothing is pushed. Fine-grained, **Only select repositories**, **Contents: Read and write**, nothing else: not Workflows, not Administration (Metadata: Read is added for you). Add **Pull requests: Read and write** only if Pi should open PRs with `gh`; fleet doesn't. Anything in the VM can use it to push any branch of those repos, so protect your default branch with a ruleset. |
| `GIT_AUTHOR_NAME`, `GIT_AUTHOR_EMAIL` | Pi | Optional commit identity. |
| `GIT_COMMITTER_NAME`, `GIT_COMMITTER_EMAIL` | Pi | Optional; set only when the committer differs from the author. |
| `PI_EXTRA_TUNNEL` | `pi-proxy` | Optional, not a secret: extra hosts to tunnel. A shell `PI_EXTRA_TUNNEL` wins. See [Extra tunnel hosts](#extra-tunnel-hosts). |

`run.sh` writes filtered copies. Do not edit these; edit the host env file.

- `$PI_CONFIG_DIR/private/proxy.env`: the run's provider's key only, mounted
  only into `pi-proxy`; empty with an http `model_url`, so no key stays in
  the proxy.
- `$PI_CONFIG_DIR/private/egress.env`: the provider's key plus the `pi.env`
  values, passed only to `--allow-egress`. See [Egress mode](egress.md).
- `$PI_CONFIG_DIR/private/route.pem`, `route.key`, `route.pem.hosts`: the
  certificate `pi-proxy` shows Pi for the provider's hosts, signed by
  `certs/ca.pem` and reissued when the hosts change.
- `$PI_CONFIG_DIR/pi-models/models-<checksum>.json`: Pi's
  [models.json](#model-context) for a run with an http `model_url`, mounted
  read-only. One file per content, never rewritten; deleting the folder is
  safe when no run is starting.
- `$PI_CONFIG_DIR/pi.env`: the GitHub token and commit identity, passed only to
  Pi. With egress `offline`, or a pack without `gh` (`min`), it holds the
  commit identity only. It is created only when at least one value is present; removing a token
  from the host file removes the generated file on the next normal run or
  manual clone.

Pi never receives a real provider key outside `--allow-egress`. Pi has no install ping since 1.7.0
(an older `PI_VERSION` would send one), and `gh` telemetry is off.

## Settings file

`run.sh` creates `$PI_SETTINGS_FILE` (default
`$PI_CONFIG_DIR/settings.json`) if missing, starting on the run's provider,
and mounts it read-only at `/root/.pi/agent/settings.json`. Every instance in a profile shares it. Edit it
on the Mac; changes apply on the next launch.

| Setting | Default | Notes |
| --- | --- | --- |
| `defaultProvider` | The run's provider (`openrouter` for an http `model_url`) | Pi provider. Pi uses it only when it holds that provider's key; see [Model providers](#model-providers). |
| `defaultModel` | `deepseek/deepseek-v4.1-flash-1214` with `openrouter`; unset otherwise, so Pi picks its default | Pi model. |
| `lastChangelogVersion` | Image Pi version | Set from `PI_CONTAINER_PI_VERSION`, or the Dockerfile version when the image records none. Stops Pi from updating it. |

If you rebuild with another `PI_VERSION`, update `lastChangelogVersion` in an
existing host settings file, or delete the file so `run.sh` re-seeds it;
`run.sh check` warns when it is stale.

Because settings are read-only, Pi cannot persist preference changes. These
work for the current session where applicable but do not survive a restart:

- `/settings`
- `/model` then `Ctrl+S` (plain `/model` still changes the current session)
- `/thinking` then `Ctrl+S`
- `/scoped-models` then `Ctrl+S`
- `pi install`, `pi remove`, and `pi config` resource changes

Use a one-off flag for temporary changes, and edit the host file for permanent
ones:

```bash
pic pi --model openrouter/<model>:high
```

## Image packs

One Dockerfile builds every pack. `./build.sh PACK` builds one from the repo
root context and tags it; `./build.sh all` builds all five. `run.sh images`
lists them, marks the effective one, and says which are built and which are
`stale` or `nohash`.

### Stale images

`build.sh` records what a pack was built from in the image's
`pi-container.source-hash` label: a hash of each source file's path and
contents, as the build context sees them. The sources are
`pi-container/Dockerfile` for every pack, `enforcer/` for every pack with
enforcer, and `zigpeek/` for `zig`, `tools` and `editor`. A pull that moves a
pin, the Dockerfile or the enforcer source therefore changes the hash. A
comment-only edit to the Dockerfile changes it too.

The hash is deliberately coarse: it reads every file in those folders, as the
Dockerfile's `COPY enforcer` and `COPY zigpeek` do, so it cannot miss a file
the build reads. Only `.zig-cache`, `zig-out` and `.DS_Store` are left out;
untracked and gitignored files count (`zigpeek/dist/`, say). So editing a
README, test or fixture there, or leaving a stray file there, marks the image
stale even when a rebuild would install the same tools, and two checkouts of
one commit agree only if those folders hold the same files.

Every command that runs the image (Pi, `check`, `--manual`, fleet turns)
compares the label with the checkout and refuses with exit 2 when they
differ (`stale`), or when the image records no hash (`nohash`: built before
`build.sh` recorded one, or not by `build.sh`, so not known to be current).
No run builds an image; the refusal names the command:

```sh
./build.sh stale     # rebuild each built pack that is stale or nohash; unbuilt packs stay unbuilt
```

`PI_ALLOW_STALE_IMAGE=1` runs a `stale` or `nohash` image as it is, for a
Mac that cannot rebuild now, or after an edit that changes nothing the image
holds. Fleet turns never get it, so `pic serve --check` fails on either.

| Pack | Tag | Contents | Capabilities |
| --- | --- | --- | --- |
| `min` | `pi-min:local` | Pi, git, jq, ripgrep, fd; no enforcer, `gh` or Zig build stage | `netlock,pi` |
| `full` | `pi-full:local` | min + `gh` + enforcer; the default | `enforcer,netlock,pi,gh` |
| `zig` | `pi-zig:local` | full + Zig, zigpeek and its Pi skill, Neovim, ZLS | `zig,zigpeek,enforcer,netlock,pi,gh,nvim,zls` |
| `tools` | `pi-tools:local` | Zig, zigpeek, enforcer, git, jq, ripgrep, fd; no Pi | `zig,zigpeek,enforcer,netlock` |
| `editor` | `pi-editor:local` | tools + Neovim + ZLS; no Pi | `zig,zigpeek,enforcer,netlock,nvim,zls` |

`min` is the only pack whose build never waits for the Zig stage. `tools`
and `editor` run only with `--manual --image PACK`.

`./build.sh fleet` is not a pack: it runs `fleet`'s `go vet` and tests, then
cross-compiles `fleetd` for macOS arm64 into `fleet/bin/fleetd`, all in a
`golang` image pinned by digest with `GOPROXY=off` and `GOTOOLCHAIN=local`.
If a check fails, nothing is built. `pic serve` runs that binary.

Pass extra `container build` options after the pack, for example
`./build.sh min --build-arg PI_VERSION=1.11.0`. Rebuilding replaces the tag
and reuses the layer cache; `--no-cache` forces a clean build. Such an image
still records the checkout's source hash, so `run.sh` takes it as current.

`run.sh` prints the instance, image, pack, capabilities, egress and model_url
to stderr before it starts. Images record `PI_CONTAINER_CAPABILITIES`; each
mode refuses an image that lacks what it needs:

| Mode | Needs |
| --- | --- |
| normal Pi, `--fleet-state` | `pi`, `netlock` (iptables for the egress lock) |
| `check` | `pi`, `netlock` |
| `pic serve --check` | `pi`, `netlock`, and capability metadata |

`check` tests Zig and zigpeek only in an image that lists `zig`, and enforcer
only in one that lists `enforcer`. `run.sh` and `pic serve --check` refuse an
image with no metadata: it predates the egress lock, so rebuild it. `pi-ctr` scans staged changes with enforcer when the
image has it, and always with its own GitHub token patterns.

## Flags

### `run.sh`

| Flag or command | Effect |
| --- | --- |
| `--image PACK`, `--egress PROFILE`, `--model-url URL` | Override `PI_IMAGE`, `PI_EGRESS`, `PI_MODEL_URL` for this run. See [Run settings](#run-settings). |
| `--instance NAME` | Isolate sessions and the agent volume. Defaults to `PI_INSTANCE` or `default`. |
| `--scratch` | Mount no agent volume: Pi's agent dir is the container's own disk, so sessions and installs end with the run, as in a fleet turn. The current folder (or `--clone` volume) is still mounted. Normal mode only. |
| `--clone O/R` | Use a clone kept in a volume instead of the current folder. Defaults to `PI_CLONE`. Refused offline. |
| `--manual [CMD]` | Open a shell without Pi or the proxy. See [Manual mode](manual.md). |
| `--allow-egress` | Run Pi or `COMMAND` on the default network with the provider's real key. Needs a provider model_url (not http) and egress `standard`. See [Egress mode](egress.md). |
| `COMMAND [ARG...]` | Run inside the normal Pi container instead of `pi`; for example, `run.sh bash`. |
| `check [O/R]` | Print the config summary (and, when Pi cannot push, `O/R`'s mirror or the command to make it), then check the egress profile, keys, the proxy, the model server's `context_length` against `PI_MODEL_CONTEXT` (http `model_url`), GitHub (with a usable token, `gh auth status`; without one, that `pi-proxy` opens the tunnel; offline, that it is refused and the token absent), the egress lock, and enforcer when the image lists it. |
| `config [--json]` | Print the effective image, egress and model_url and their sources. Needs no container. |
| `images` | List the packs: tag, built or not, capabilities. |
| `proxy` / `proxy-stop` | Follow / stop the profile's proxy. |
| `--help` | Print usage. |

A trailing command uses normal mode: it has the proxy, settings, and agent
volume mounted, unlike `--manual`. `run.sh bash` is therefore the way to run
`enforcer on` in a persistent agent volume.

### Egress profiles

A profile is a file: the built-ins are `egress/standard.json` and
`egress/offline.json`; your own is `$PI_CONFIG_DIR/egress/NAME.json` (a
built-in name always means the built-in). `lib/egress.sh` checks it:

```json
{"v": 1, "about": "one line", "tunnel": ["github.com"], "model_url": "any", "github_token": true}
```

- `tunnel`: exact host names `pi-proxy` passes through on port 443.
  Everything else is refused. A run is refused when the tunnel lists a host
  its [provider](#model-providers) intercepts to add the key.
- `model_url`: `any`, or `private` (model calls only to an http `model_url`
  on `gateway` or a private IPv4 address).
- `github_token`: whether Pi gets `GITHUB_TOKEN`.

Every profile runs behind `pi-proxy` and the egress lock. The built-ins:

| Route | `standard` | `offline` |
| --- | --- | --- |
| GitHub (`github.com`, `api.github.com`, ...) | Tunnelled | Refused (403) |
| Model calls (the provider's hosts, e.g. `openrouter.ai`) | To the provider with its real key, or to an http `model_url` with the placeholder | Only to `model_url`, with the placeholder |
| Every other host, direct IPs, DNS | Refused | Refused |
| `GITHUB_TOKEN` in `pi.env` | When set and the pack has `gh` | Never |

`offline` needs an http `model_url` on `gateway` or a private IPv4 address
(10/8, 172.16/12, 192.168/16, 169.254/16); a provider, a host name, loopback or
a public address is refused before anything starts, and `pi-proxy` refuses
to start without one. Any profile but `standard` refuses `--manual` and
`--allow-egress`.

Behind `pi-proxy`, `--clone O/R` and fleet repo sessions push only when Pi
can: `github.com` in `tunnel`, `github_token` true, a `GITHUB_TOKEN` in the
env file, and a pack with `gh` (git's credential helper for the token; `min`
has none and gets no token). Otherwise nothing is pushed: commits stay in the clone volume,
and fleet turns keep theirs in the session's `repo.bundle`. The clone then
comes from `$PI_CONFIG_DIR/mirrors/O/R.git`, mounted read-only, if it
exists, else from GitHub (public repos only); without a GitHub route the
mirror is required. Make the mirror on the Mac, with its own git
credentials, and refresh it there:

```sh
git clone --mirror https://github.com/O/R.git ~/.pic/config/mirrors/O/R.git
git -C ~/.pic/config/mirrors/O/R.git fetch --prune
```

`run.sh config` prints which (`clone`), and `check O/R` names the mirror or
the command to make it. A kept clone volume's `origin` follows the source of
each run. A fleet session keeps its work when this changes between turns: a
turn that can push pushes the bundled commits and drops the bundle; one that
cannot starts from the bundle, else the clone's `fleet/<sid>`. After a push,
refresh the mirror before a turn that cannot push: that turn refuses to start
from a mirror without the session's last commit. `--manual` and
`--allow-egress` clone from GitHub, with the token if there is one.

### Extra tunnel hosts

`PI_EXTRA_TUNNEL` adds hosts to the effective profile's `tunnel` for runs
behind `pi-proxy`, e.g. an API one agent needs, without a profile of its own.
It is read from the shell, else from a `PI_EXTRA_TUNNEL=` line in the
[env file](#host-env-file):

```sh
PI_EXTRA_TUNNEL=https://NAME.convex.site run.sh --egress offline --model-url http://gateway:8090 pi
```

- Comma-separated host names, or `https://HOST` URLs with no path or port
  (so a site URL variable works as is). The same rules as a profile's
  `tunnel` apply: lowercase host names, none the provider intercepts, at most
  64 hosts in all. A bad entry is refused, and named, before anything starts.
- `run.sh config` shows the hosts and their source (`env` or `env file`);
  `config --json` adds `extra_tunnel` and `source.extra_tunnel`, and
  `egress_profile.tunnel` is the merged list.
- `--manual` and `--allow-egress` have no proxy, so they ignore it.

Changing the egress, the extra tunnel hosts or model_url recreates `pi-proxy` from the same image.
`check` asks `pi-proxy` which profile it enforces and which provider it
routes, and fails on a mismatch.

### `clear.sh`

| Flag | Effect |
| --- | --- |
| `list` | Show profiles, instances, sessions, and clone volumes. |
| `save` | Save session JSONL files under `PI_BACKUP_DIR`. |
| `nuke agent` | Save sessions, then delete the selected instance's agent volume. Without the agent image the backup is skipped, not fatal. |
| `nuke clones` | Delete the selected instance's clone volumes in this profile. |
| `nuke profile` | Delete this profile: every instance's agent volume, its clone volumes, proxy, network, and proxy image. The shared image and builder cache stay. |
| `nuke all` | `nuke profile`, then the effective image and the builder cache. See [Operations](operations.md). |
| `--image PACK` | The image `nuke all` deletes and `save` reads with. Defaults to `PI_IMAGE`, else `full`. |
| `--instance NAME` | Scope `save`, `nuke agent`, or `nuke clones`. Defaults to `PI_INSTANCE` or `default`. `nuke profile` and `nuke all` refuse it. |
| `--yes` | Skip the `nuke` confirmation. |
| `help` | Print usage. |

## Environment variables

Most runs need only `PI_IMAGE`, `PI_EGRESS`, `PI_MODEL_URL`
([run settings](#run-settings)), `PI_INSTANCE`, `PI_CONFIG_DIR` and
`PI_ENV_FILE`. The rest override derived names, sizes and timeouts.

### Profile and paths

| Variable | Default | Effect |
| --- | --- | --- |
| `PIC_HOME` | `~/.pic` | Root for the default profile, backups, fleet data, the lock, `overrides.env` and `machine.env`. Profiles under another root don't share this root's lock. |
| `PI_CONFIG_DIR` | `~/.pic/config` | Profile directory. A different path gets its own proxy, network, subnet, settings, env file, and volumes. |
| `PI_ENV_FILE` | `$PI_CONFIG_DIR/env` | Host env file. |
| `PI_SETTINGS_FILE` | `$PI_CONFIG_DIR/settings.json` | Host settings file. |
| `PI_AGENT_VOLUME` | Profile/instance-derived | Override the agent volume name. |
| `PI_BACKUP_DIR` | `~/.pic/backups` | `clear.sh` backup root. |
| `PI_INSTANCE` | `default` | Default for `--instance`. |
| `PI_CLONE` | Unset | Default for `--clone`. |

Everything pi-container and fleetd write is below `PIC_HOME`:

| Path | Holds |
| --- | --- |
| `config/` | The default profile: `env`, `pi.env`, `settings.json`, `certs/`, `egress/`, `mirrors/`, `nvim*/`, `private/` |
| `profiles/NAME/` | Other profiles, by convention; `PI_CONFIG_DIR` may name any path |
| `backups/` | `clear.sh` session backups |
| `fleet/` | fleetd sessions, blobs and logs; `run.sh --fleet-state` mounts only from `fleet/sessions/` |
| `lock` | Serializes image, network and builder-cache changes |
| `overrides.env` | Paths `pic migrate` left in place |
| `machine.env` | This Mac's run settings and model sizes; see [Machine file](#machine-file) |

`run.sh` refuses to mount a project inside `PIC_HOME`. Only `~/.pic/config`
keeps the default names (`pi-proxy`, `pi-locked`, `pi-agent-home`); another
root's `config/` hashes its path like any other profile.

`overrides.env` (mode 600) starts with `# pic overrides v1`, then holds
`PI_BACKUP_DIR=` or `PI_ENV_FILE=` lines with absolute paths; a leading
`$HOME` is expanded, and `pic migrate` writes paths that way. An env var of
the same name wins. It is read like `machine.env`, with its own names: no name
is valid in both. `run.sh`, `clear.sh` and `pic serve` refuse any other key,
version or mode.

While a v7 path (`~/.config/pi-container`, `~/pi-backups` or `~/.fleet`)
exists and isn't kept by `overrides.env`, `run.sh`, `clear.sh` and `pic serve`
exit 2 and name `pic migrate`; see
[operations.md](operations.md#moving-from-v7).

### Names and network

| Variable | Default | Effect |
| --- | --- | --- |
| `PI_PROXY_IMAGE` | Profile-derived | Proxy image for this profile. |
| `PI_PROXY_NAME` | Profile-derived | Proxy container name. |
| `PI_NETWORK_NAME` | Profile-derived | Host-only network name. |
| `PI_LOCKED_SUBNET` | Profile-derived | Host-only subnet. Must match an existing profile network. |
| `PI_PROXY_PORT` | `8888` | Proxy port. Must be 1–65535. |

### Runtime and editor

| Variable | Default | Effect |
| --- | --- | --- |
| `PI_ALLOW_STALE_IMAGE` | unset | `1` runs an image whose source hash differs from the checkout, or that records none. See [Stale images](#stale-images). |
| `PI_CPUS` | `4` | CPUs for normal and manual containers. |
| `PI_MEMORY` | `4G` | Memory for normal and manual containers. |
| `PI_MODEL_CONTEXT` | `LOCAL_MODEL_CONTEXT`, else `65536` | Context window Pi is told for the model behind an http `model_url`. See [Model context](#model-context). |
| `LOCAL_MODEL_CONTEXT` | unset | The local model server's context (`spikes/local-model`); Pi's too, when `PI_MODEL_CONTEXT` is unset. |
| `LOCAL_MODEL_SERVER_ARGS` | unset | This Mac's flags for the local model server (`spikes/local-model`), after the model file's `server_args`. See the [machine file](#machine-file); `run.sh` ignores it. |
| `PI_NVIM_CONFIG` | `$PI_CONFIG_DIR/nvim` | Neovim config path on the Mac. |
| `PI_NVIM_DATA` | `$PI_CONFIG_DIR/nvim-data` | Neovim data path on the Mac. |
| `PI_NVIM_STATE` | `$PI_CONFIG_DIR/nvim-state` | Neovim state path on the Mac. |
| `PI_NVIM_CACHE` | `$PI_CONFIG_DIR/nvim-cache` | Neovim cache path on the Mac. |

Neovim paths are mounted in manual mode only. `TZ` and `COLORTERM` pass through
to the container when set on the host.

### Timeouts and tools

| Variable | Default | Effect |
| --- | --- | --- |
| `PI_PROXY_WAIT` | `90` | Seconds to wait for the proxy to answer. |
| `PI_LOCK_WAIT` | `120` | Seconds to wait for the host setup lock. |
| `CONTAINER_CLI` | `container` | CLI used by `run.sh`, `clear.sh`, `build.sh`, and `record-fixtures.sh`. |

Internal, not settings: `PI_SOURCE_ONLY`, `PI_SKIP_HOST_SETUP`,
`PI_SKIP_PROXY_IP` and fleetd's `FLEET_PI_CTR_BIN` are test hooks;
`PI_PROXY_*` inside the proxy container, `PI_CLONE_SOURCE` inside an offline
clone, and `PI_CTR_*` inside a fleet turn are set by `run.sh` and `pi-ctr`. Do
not set them for normal runs.

## Image build arguments

Pass these to `./build.sh PACK --build-arg ...`; defaults are in `Dockerfile`.

| Argument | Default | Effect |
| --- | --- | --- |
| `PI_VERSION` | `1.11.0` | Pi package version and settings stamp. |
| `ZIG_VERSION` | `0.17.0` | Zig toolchain; CI checks this pin. |
| `ZIG_PUBKEY` | Pinned | Zig minisign public key. |
| `NVIM_VERSION` | `0.12.6` | Neovim release. |
| `NVIM_SHA256` | Pinned | Neovim tarball checksum. |
| `ZLS_VERSION` | `0.17.0` | ZLS release. Must equal `ZIG_VERSION`. |
| `ZLS_SHA256` | Pinned | ZLS tarball checksum. |

Update the matching checksum when changing Neovim or ZLS. Base image digests are
pinned directly in `Dockerfile` and `Dockerfile.proxy`.
