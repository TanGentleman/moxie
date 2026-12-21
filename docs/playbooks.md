# Playbooks

Each recipe is the whole path for one use. Details live in the references
linked at the end.

## Set up once

An Apple silicon Mac on macOS 26 with the Command Line Tools and Apple
`container` installed ([Setup](../README.md#setup)), and a key for one model
provider (OpenRouter by default; [6](#6-another-model-provider)) unless you
use only a model on the Mac ([4](#4-github-with-a-local-model-no-cloud-key)).
The images build every other tool.

```sh
container system start
T=~/src/tan-toolchains     # your checkout; later blocks use $T
git clone https://github.com/TanGentleman/tan-toolchains $T
echo "alias pic=$T/pi-container/run.sh" >> ~/.zshrc && source ~/.zshrc
mkdir -p ~/.pic/config
printf 'OPENROUTER_API_KEY=\n# GITHUB_TOKEN=\n# GIT_AUTHOR_NAME=\n# GIT_AUTHOR_EMAIL=\n' > ~/.pic/config/env
chmod 600 ~/.pic/config/env && open -e ~/.pic/config/env
```

Only `model_url` `openrouter` needs `OPENROUTER_API_KEY`; another provider
needs its own key instead. `GITHUB_TOKEN` is
optional: without it nothing in the VM can push
([no GitHub token](#5-no-github-token)). With a model on this Mac and no
token, skip the env file entirely.

Pick the image, egress profile and model route with env vars, in aliases or
in `~/.pic/machine.env` for this Mac (a flag beats them, and the shell beats
the file;
[machine file](../pi-container/docs/configuration.md#machine-file)):

```sh
alias mpic='PI_IMAGE=min pic --instance min'
alias opic='PI_IMAGE=min PI_EGRESS=offline PI_MODEL_URL=http://gateway:8090 pic --instance offline'
```
 `pic config` prints what is in effect and where each value came from;
`pic images` lists the packs.

| Env var / key | Values |
| --- | --- |
| `image` | `min` (Pi, git, jq, rg, fd), `full` (min + gh + enforcer; default), `zig` |
| `egress` | `standard` (GitHub + the model provider; default), `offline` (local model only), or your own profile |
| `model_url` | a provider: `openrouter` (default; needs `OPENROUTER_API_KEY`), `anthropic`, `openai`, `google`, or your own; or `http://gateway:8090` (a model server on this Mac; no key) |

## 1. Pi on a repo on this Mac

```sh
cd $T/pi-container && ./build.sh full
pic check you/your-repo         # no FAIL lines
cd ~/code/your-repo && pic      # or: pic --clone you/your-repo
```

With `GITHUB_TOKEN` in the env file, `--clone` reaches private repos and Pi
can push. Without one, see [5](#5-no-github-token).

## 2. Several chats from your phone on the min image

No GitHub token needed: sessions with an empty repo are scratch chats.

```sh
cd $T/pi-container && ./build.sh min && ./build.sh fleet
export PI_IMAGE=min             # in the shell that runs pic serve
pic config                      # image min (env), egress standard
```

Tailscale, once: install the macOS app, log in as yourself, turn on its CLI
integration (menu bar → Settings), and enable MagicDNS and HTTPS
Certificates at https://login.tailscale.com/admin/dns. Then:

```sh
pic serve --check               # one ok line per check, then: ready
caffeinate -i $T/pi-container/run.sh serve
```

Open `https://<this Mac's tailnet name>` on the phone (Tailscale on), leave
repo empty, and spawn. Each session is one chat; a node runs 2 turns at
once and answers `node busy` to a third. Each turn's line in the session
shows the image and egress it ran with.

With a repo, sessions on `min` push nothing (it has no `gh`, so it gets no
token): they clone a local mirror or a public repo and keep their commits in
the session's `repo.bundle` ([5](#5-no-github-token)). On `full` with a
token they push to `fleet/<sid>`. The full fleet checklist
is [fleet/docs/macos.md](../fleet/docs/macos.md).

## 3. Offline with a local model

Pi reaches only a model server on this Mac: no GitHub, no openrouter.ai, no
token in the VM.

```sh
S=$T/spikes/local-model
$S/model install                  # once
$S/model serve --containers       # tab 1: owns the model; Ctrl-C unloads it
$S/model check && opic check && opic pi -p "say hi"    # tab 2
```

For a repo, make a local mirror first; offline turns clone it and keep
their commits in the session's `repo.bundle` (nothing is pushed):

```sh
git clone --mirror https://github.com/you/your-repo.git ~/.pic/config/mirrors/you/your-repo.git
git -C ~/.pic/config/mirrors/you/your-repo.git fetch --prune     # refresh later
git fetch ~/.pic/fleet/sessions/<sid>/state/repo.bundle 'refs/heads/*:refs/remotes/offline/*'   # take the work out
```

For fleet, export the three env vars before `pic serve`.

## 4. GitHub with a local model, no cloud key

Pi reaches GitHub as in 1, and every model call goes to the model on this
Mac. No OpenRouter key is needed, so `pi-proxy` holds none; with no
`GITHUB_TOKEN` either, there need be no env file, and you work on repos as in
[5](#5-no-github-token).

```sh
printf '# pic machine v1\nPI_MODEL_URL=http://gateway:8090\n' > ~/.pic/machine.env
S=$T/spikes/local-model
$S/model install                  # once
$S/model serve --containers       # tab 1: owns the model; Ctrl-C unloads it
pic check you/your-repo           # tab 2: no FAIL lines; the provider line is the local model
cd ~/code/your-repo && pic
```

`pic config` shows `model_url http://gateway:8090 machine`, `models
model_url only; no cloud key`, and the `context` Pi compacts below (65536
tokens, the default model file's `context`). `serve` keeps the Mac awake while
it runs. On a Mac with more memory, size the server in the same file, and Pi
follows, e.g. on 128GB:

```sh
printf 'LOCAL_MODEL_CONTEXT=262144\nLOCAL_MODEL_REQUESTS=2\n' >> ~/.pic/machine.env   # then restart model serve
```

`pic check` fails when the model server takes fewer tokens than Pi expects.
On a fleet node, `fleetd` reads the file once at start: restart `pic serve`
too. Adding `OPENROUTER_API_KEY` later lets one run
use `pic --model-url openrouter`.

## 5. No GitHub token

Pi gets no token, so nothing in the VM can push; you push from the Mac with
your own git. The same holds on the `min` image, which has no `gh` and so
gets no token. Either mount your checkout, where edits land on the Mac:

```sh
cd ~/code/your-repo && pic
```

or clone. `--clone` and fleet repo sessions take a mirror made on the Mac
with its git credentials, mounted read-only, or, without one, clone a public
repo from GitHub:

```sh
M=~/.pic/config/mirrors/you/your-repo.git
git clone --mirror https://github.com/you/your-repo.git $M    # once; needed for a private repo
git -C $M fetch --prune                       # refresh before new work
pic check you/your-repo                       # names the mirror, or says there is none
pic --clone you/your-repo
```

Take the work out of the clone volume as a bundle (it needs at least one
commit Pi made; with none, `git bundle` refuses and the file is empty):

```sh
pic --clone you/your-repo git bundle create - --branches --not --remotes=origin > /tmp/pi-work.bundle
git -C ~/code/your-repo fetch /tmp/pi-work.bundle 'refs/heads/*:refs/remotes/pi/*'
```

`pic config` shows `token` and where `--clone` clones from. Fleet turns
keep their commits in the session's `repo.bundle`; take them out as in 3.
Adding a token later (on `full` or `zig`) makes the session's next turn
push them to `fleet/<sid>`. Removing it again: run `git -C $M fetch --prune`
first, or the next turn refuses because the mirror lacks the pushed commits.

## 6. Another model provider

`model_url` names the provider. `pi-proxy` intercepts that provider's host
and adds its key; Pi holds a placeholder. Built in: `openrouter`,
`anthropic` (`ANTHROPIC_API_KEY`), `openai` (`OPENAI_API_KEY`) and `google`
(`GEMINI_API_KEY`).

```sh
printf 'ANTHROPIC_API_KEY=\n' >> ~/.pic/config/env && open -e ~/.pic/config/env
printf '# pic machine v1\nPI_MODEL_URL=anthropic\n' > ~/.pic/machine.env
pic check you/your-repo     # "pi-proxy routes anthropic"; the provider answers
pic --model-url openai      # one run on another provider
```

Pi starts on its default model for the provider unless the settings file's
`defaultProvider` names it (`check` warns otherwise). For an API that is not
built in, add `~/.pic/config/providers/NAME.json`
([model providers](../pi-container/docs/configuration.md#model-providers)).

## Your own egress profile

Copy a built-in from `pi-container/egress/` to
`~/.pic/config/egress/NAME.json`, edit `tunnel` (hosts Pi may
reach), `model_url` (`any` or `private`) and `github_token`, then use
`PI_EGRESS=NAME`. `pic config` prints the hosts; `pic check` tests them.

To add hosts to a built-in profile instead, set `PI_EXTRA_TUNNEL=HOST[,HOST...]`
(or `https://HOST`) in the shell or the env file
([extra tunnel hosts](../pi-container/docs/configuration.md#extra-tunnel-hosts)).

## References

- [Network boundary](../README.md#network-boundary): what Pi can reach, and how.
- [Configuration](../pi-container/docs/configuration.md): every file, flag and variable.
- [fleet README](../fleet/README.md): sessions, API, event log.
- [fleet on macOS](../fleet/docs/macos.md): the step-by-step fleet setup and its verification.
