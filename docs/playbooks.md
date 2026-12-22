# Playbooks

Each recipe is the whole path for one use.

## Set up once

Do the root README's [Setup](../README.md#setup), then:

```sh
container system start
T=~/src/tan-toolchains     # your checkout; later blocks use $T
git clone https://github.com/TanGentleman/tan-toolchains $T
echo "alias pic=$T/pi-container/run.sh" >> ~/.zshrc && source ~/.zshrc
mkdir -p ~/.pic/config
printf 'OPENROUTER_API_KEY=\n# GITHUB_TOKEN=\n# GIT_AUTHOR_NAME=\n# GIT_AUTHOR_EMAIL=\n' > ~/.pic/config/env
chmod 600 ~/.pic/config/env && open -e ~/.pic/config/env
```

Fill in the key of your model provider ([another provider](#6-another-model-provider)).
`GITHUB_TOKEN` is optional ([scope](../pi-container/docs/configuration.md#host-env-file);
[without one](#5-no-github-token)). With a model on this Mac and no token,
skip the file.

Three settings decide a run. Set them with a flag, in the shell or an alias,
or for this Mac in `~/.pic/machine.env`
([run settings](../pi-container/docs/configuration.md#run-settings));
`pic config` prints what is in effect and why.

| Env var | Values |
| --- | --- |
| `PI_IMAGE` | `full` (Pi, `gh`, enforcer; default), `min` (no `gh` or enforcer), `zig` (full + Zig tools) |
| `PI_EGRESS` | `standard` (GitHub + the model; default), `offline` (local model only), or your own |
| `PI_MODEL_URL` | `openrouter` (default), `anthropic`, `openai`, `google`, your own, or `http://gateway:8090` (a model server on this Mac) |

```sh
alias mpic='PI_IMAGE=min pic --instance min'
alias opic='PI_IMAGE=min PI_EGRESS=offline PI_MODEL_URL=http://gateway:8090 pic --instance offline'
```

## 1. Pi on a repo on this Mac

```sh
cd $T/pi-container && ./build.sh full
pic check you/your-repo         # no FAIL lines
cd ~/code/your-repo && pic      # or: pic --clone you/your-repo
```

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
repo empty, and spawn. Each session is one chat; a node runs 2 turns at once
and answers `node busy` to a third.

With a repo, turns on `full` with a token push to `fleet/<sid>`; on `min`, or
without a token, they keep their commits in the session's `repo.bundle`
([5](#5-no-github-token)). Full checklist:
[fleet/docs/macos.md](../fleet/docs/macos.md).

## 3. Offline with a local model

Pi reaches only a model server on this Mac.

```sh
S=$T/spikes/local-model
$S/model install                  # once
$S/model serve --containers       # tab 1: owns the model; Ctrl-C unloads it
$S/model check && opic check && opic pi -p "say hi"    # tab 2
```

For a repo, make a [local mirror](#5-no-github-token) first. For fleet, set
the three variables in the shell that runs `pic serve`, or in `machine.env`.

## 4. GitHub with a local model, no cloud key

Pi reaches GitHub, and every model call goes to the model on this Mac, so
`pi-proxy` holds no key.

```sh
printf '# pic machine v1\nPI_MODEL_URL=http://gateway:8090\n' > ~/.pic/machine.env
S=$T/spikes/local-model
$S/model install                  # once
$S/model serve --containers       # tab 1: owns the model; Ctrl-C unloads it
pic check you/your-repo           # tab 2: no FAIL lines; the provider line is the local model
cd ~/code/your-repo && pic
```

`serve` keeps the Mac awake while it runs. On a Mac with more memory, size
the server in the same file, and Pi follows; e.g. on 128 GB:

```sh
printf 'LOCAL_MODEL_CONTEXT=262144\nLOCAL_MODEL_REQUESTS=2\n' >> ~/.pic/machine.env   # then restart model serve and pic serve
```

## 5. No GitHub token

Nothing in the VM can push, so you push from the Mac. The same holds on
`min`, which gets no token. Either mount your checkout (`cd ~/code/your-repo
&& pic`), where edits land on the Mac, or clone. `--clone` and fleet repo
sessions use a mirror made with the Mac's git credentials, else a public repo
from GitHub:

```sh
M=~/.pic/config/mirrors/you/your-repo.git
git clone --mirror https://github.com/you/your-repo.git $M    # once; needed for a private repo
git -C $M fetch --prune                       # refresh before new work
pic check you/your-repo                       # names the mirror, or says there is none
pic --clone you/your-repo
```

Take the commits out of the clone volume, or out of a fleet session:

```sh
cd ~/code/your-repo
pic --clone you/your-repo git bundle create - --branches --not --remotes=origin > /tmp/pi-work.bundle
git fetch /tmp/pi-work.bundle 'refs/heads/*:refs/remotes/pi/*'
git fetch ~/.pic/fleet/sessions/<sid>/state/repo.bundle 'refs/heads/*:refs/remotes/pi/*'
```

Adding a token later (on `full` or `zig`) makes a session's next turn push.
Before removing it again, refresh the mirror, or the next turn refuses
because the mirror lacks the pushed commits.

## 6. Another model provider

```sh
printf 'ANTHROPIC_API_KEY=\n' >> ~/.pic/config/env && open -e ~/.pic/config/env
printf '# pic machine v1\nPI_MODEL_URL=anthropic\n' > ~/.pic/machine.env
pic check you/your-repo     # "pi-proxy routes anthropic"; the provider answers
pic --model-url openai      # one run on another provider
```

`check` warns when the settings file's `defaultProvider` is another provider.
Key names, and how to add an API that is not built in:
[model providers](../pi-container/docs/configuration.md#model-providers).

## Your own egress profile

Copy a built-in from `pi-container/egress/` to `~/.pic/config/egress/NAME.json`,
edit it, and use `PI_EGRESS=NAME`
([egress profiles](../pi-container/docs/configuration.md#egress-profiles)). To
only add hosts, set
[`PI_EXTRA_TUNNEL`](../pi-container/docs/configuration.md#extra-tunnel-hosts).
