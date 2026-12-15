# Upgrade notes

Open work only. History is in git. The container is a dev environment; shipped
binaries run on macOS and do not use its network.

## Security

- The egress lock runs inside the VM and trusts its kernel: a kernel exploit
  in a turn could remove the rules. A host-side `pf` rule that lets the
  `pi-locked` subnets reach only the proxy would add a second layer.
- The proxy does not identify clients. Every Pi instance on a profile's network
  can spend that profile's OpenRouter key. Authenticate proxy clients if
  untrusted containers join the network.
- The proxy still mounts `$cfg/private` read-write. That directory holds the
  OpenRouter key, CA private key, and leaf key. Generate certificates outside
  the long-running proxy, mount only the public certificate into Pi, and mount
  runtime certificates read-only into the proxy.
- `--allow-egress` gives the agent VM the real OpenRouter key and unrestricted
  egress. Prefer a dedicated key with a low credit limit for that mode, or
  replace the env-file injection with a proxy that tunnels any `CONNECT` but
  still rewrites OpenRouter. Scope the key per run if the mode becomes routine.
- The agent image and builder cache are machine-wide, so `nuke all` in one
  profile deletes the active image for every profile.
- The `machine.env` check reads the file's owner and mode only. It does not
  check whether others can write its parent directory, macOS ACLs, or a change
  between the check and the read.

## Model routes

- `model_url` is `openrouter` or an http model server. A second cloud
  provider (e.g. OpenAI) needs: its name in `pi_model_url_split` (`lib/validate.sh`)
  and `pi_model_key_name` (`lib/config.sh`, which then names its key for
  `require_env`, `proxy.env` and `serve.sh`), a `pi-proxy` route that MITMs
  that provider's host and adds its key, a Pi provider in `settings.json`, and
  `check` and E2E lines for it.
- `PI_MODEL_CONTEXT` (65536) and the local model's `context`/`requests` are
  sized from the model's KV layout, not measured. Measure prompt tokens and
  peak memory over a long run (`requests.jsonl`, oMLX `server.log`) on 32GB
  and 128GB Macs and adjust the defaults and README sizes.
- The local model's `serve` does not restart a backend that dies; an
  unattended run then fails every turn until someone restarts it.
- `model install` and `uninstall` find this home's serve through
  `run/serve.pids`; a `model serve` started before that file existed is not
  detected.
- `model status`, `model check` and `eval.sh` cannot tell whether the server
  on the port belongs to this `LOCAL_MODEL_HOME`.
- `refuse_owned` (`spikes/local-model/config.py`) checks `--` flags and their
  prefixes; a single-dash short flag for an owned option passes.
- Each `eval.sh --instance NAME` leaves its own agent volume until
  `clear.sh nuke agent --instance NAME` removes it.
- `model install` re-downloads weights already on disk. An
  `install --from DIR` that checks the files against the pinned revision
  would let a fresh Mac use a copy it already has.
- Nothing drives Pi unattended over many tasks (e.g. a queue of prompts run
  one `pi -p` at a time against a `--clone` volume). Fleet runs one turn per
  request; an overnight loop would sit on top of it or of `pic`.

## Harnesses

- Fleet runs Pi only. A Crush turn needs a fleetd adapter that reads
  `crush run`'s output (plain text, no event stream like Pi's `--mode json`),
  a place for Crush's session (`crush.db`, SQLite) in `$FLEET_STATE` that
  fleetd can checkpoint and fork, and `harness` in the node config and
  `core.TurnConfig`. pi-ctr's clone, commit and push steps are agent-neutral.
- Crush's model picker writes the choice to its data `crush.json` (in the
  agent volume), which wins over the mounted config. With an http model_url,
  a model picked there that is not in the profile's `crush.json` gets the
  catalog's window, not `PI_MODEL_CONTEXT` (the same gap as Pi's `/model`).
- `clear.sh export` backs up Pi's `*.jsonl` sessions only, not Crush's
  `crush.db`; `$cfg/crush-config/` grows like `pi-models/`.
- enforcer is a Pi extension; Crush has no prompt hook from it. Crush has its
  own `hooks` config; a port would be a second adapter in `enforcer/`.
- Crush's update check (`api.github.com/.../releases/latest`) has no switch;
  it is tunnelled under `standard` and refused offline.
- The Crush pin is checked by sha256 from `checksums.txt`; the release also
  signs that file with Sigstore (`checksums.txt.sigstore.json`), which the
  build does not verify.

## Enforcer

- The image ships `enforcer` disabled. Run `enforcer on` in a normal container
  to write the Pi extension into that instance's agent volume. Decide whether
  new instances should auto-enable it or expose a `run.sh` flag.
- Claude is detection-only. An `enforcer on` with only Claude configured exits
  1 and points at `TanGentleman/enforcer`; add a settings mutator before
  claiming Claude support.
- The policy is one case-sensitive `ghp_` substring. More patterns or a rules
  file are deliberate additions, not missing wiring.

## Local development

- Normal `pic` mode does not mount the Neovim paths. Decide whether to promote
  them or keep the editor manual-only.
- Plugin policy is unresolved. Manual mode has unrestricted egress; normal Pi
  mode allows only GitHub and OpenRouter, so Mason and GitHub release-asset
  downloads fail. Bake tools or widen the allowlist deliberately.
- Treesitter is not included. Enabling it needs `gcc`/`make` at runtime or
  prebuilt parsers.
- Neovim config/state is shared by all instances in a profile. Make it
  per-instance if parallel editors contend.
- Zig's local cache is container-local and disappears with the container. Add a
  persistent cache volume if rebuilds matter. Both normal and manual modes
  redirect it out of the project mount.
- inotify does not reliably cross the macOS bind mount; ZLS may miss saves made
  on the host. Edit inside the container.
- The first `build.zig`-aware ZLS request may fetch project dependencies. The
  image cache only covers compiler_rt.
- Clipboard has no X11/Wayland. Use OSC52 from the host terminal; forward
  `COLORTERM` if truecolor is missing.
- `zig env` emits ZON in 0.17. Vim's builtin Zig ftplugin parses it as JSON;
  Neovim is unaffected. Plain Vim users must set `g:zig_std_dir`.

## Quality

- Image packs are built manually with `./build.sh PACK`; CI does not build
  Dockerfile targets.
- Add a shellcheck step once the existing warnings are triaged; it is not
  wired up yet.
- Add CI checks for the Neovim/ZLS pins and for `ZLS_VERSION == ZIG_VERSION`
  after the local-development flow settles.

## Fleet

- Collect transcripts of interactive `pic` sessions into a node (`pic sync`
  posting Pi's session files, deduplicated by entry id). Check on a real
  session first that compaction and `/tree` only append entries.
- The E2E network check (a turn's VM cannot reach `fleetd`, the Mac's
  tailnet name or a peer) has not been run on a Mac yet.

## Review follow-ups

Known, non-blocking gaps from the parser/test change. Fix one only when the
behavior or test value justifies the churn.

- `lib/paths.sh: pi_physical_path` can return the input path unresolved when the
  leaf is missing under a symlinked parent or the symlink depth cap is hit. The
  mount guard must fail closed; add tests and make unresolved paths a refusal.
  This is security-sensitive path algebra; change it with focused tests rather
  than as part of a parser cleanup.
- `run.sh` and `clear.sh` still duplicate the small `require_cli`/`require_jq`
  and volume/image existence helpers. Lock acquisition is now shared in
  `lib/lock.sh`; the remaining helpers are cheap enough to leave until they
  change.
- The image version `Env` source is unit-tested, but the image captured for
  this change had no `PI_CONTAINER_PI_VERSION` in `Env`, so the live path used
  the label/history/Dockerfile version instead. Rebuild the image, re-run
  `test/record-fixtures.sh`, and check that `run.sh check` seeds the expected
  `lastChangelogVersion`.
- `test/record-fixtures.sh` is syntax-checked but not behavior-tested. It is a
  local Mac tool; add tests only if it starts changing often or grows more
  logic.
- Instances are not bound to images. The image is a per-run choice (`--image` or
  `PI_IMAGE`), and `run.sh announce_run` prints the pair but nothing records it, so `clear.sh list`
  cannot show which image last wrote a volume. If that provenance matters, add a
  marker file per agent volume rather than a `pi.image` label: labels are fixed
  at `volume create` and would go stale on the first image switch.
