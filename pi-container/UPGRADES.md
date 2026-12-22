# Upgrade notes

Open work only. History is in git. The container is a dev environment; shipped
binaries run on macOS and do not use its network.

## Security

- The egress lock runs inside the VM and trusts its kernel: a kernel exploit
  in a turn could remove the rules. A host-side `pf` rule that lets the
  `pi-locked` subnets reach only the proxy would add a second layer.
- The proxy does not identify clients. Anything on a profile's network can
  spend that profile's provider key. Authenticate clients if untrusted
  containers join the network.
- The proxy mounts its key file and CA private key read-write. Generate
  certificates outside the long-running proxy, and mount them read-only.
- Pi's VM holds the GitHub token, so `pi-ctr`'s scan before a push catches
  mistakes, not intent: a turn can push by itself.
- `--allow-egress` gives the agent VM the provider's real key and unrestricted
  egress. Prefer a dedicated key with a low credit limit for that mode, or
  replace the env-file injection with a proxy that tunnels any `CONNECT` but
  still rewrites the provider's hosts. Scope the key per run if the mode becomes routine.
- The agent image and builder cache are machine-wide, so `nuke all` in one
  profile deletes the active image for every profile.
- The `machine.env` check reads the file's owner and mode only. It does not
  check whether others can write its parent directory, macOS ACLs, or a change
  between the check and the read.

## Model routes

- One provider per run, with one key in one header. A session cannot switch
  provider with `/model`; signed requests (Bedrock, Vertex), keys in the URL
  and `/login` subscriptions are not supported. `serve.sh` and `pi-ctr` drop
  a user provider's key only when it is the node's provider.
- A route's proxy stays up until `proxy-stop`. Stop idle ones if they add up.
- `PI_MODEL_CONTEXT` (65536) and the local model's sizes are computed, not
  measured. Measure prompt tokens and peak memory over a long run
  (`requests.jsonl`, `server.log`) on 32 GB and 128 GB Macs.
- A model that only pi.dev's newer catalog knows keeps its cloud window with
  an http `model_url`. `run.sh check` fails then and names it.
- `$PI_CONFIG_DIR/pi-models/` grows by a file per context and model id mix.
- The local model's `serve` does not restart a backend that dies, so an
  unattended run then fails every turn.
- `gateway.py` sends no keepalives for non-streaming replies. Pi streams.
- `model status`, `model check` and `eval.sh` cannot tell whether the server
  on the port belongs to this `LOCAL_MODEL_HOME`.
- `refuse_owned` (`spikes/local-model/config.py`) checks `--` flags and their
  prefixes; a single-dash short flag for an owned option passes.
- Each `eval.sh --instance NAME` leaves its own agent volume until
  `clear.sh nuke agent --instance NAME` removes it.
- oMLX is pinned to a release candidate; move to a stable release.
- `model install` re-downloads weights already on disk. An
  `install --from DIR` that checks the files against the pinned revision
  would let a fresh Mac use a copy it already has.
- Nothing drives Pi unattended over many tasks (e.g. a queue of prompts run
  one `pi -p` at a time against a `--clone` volume). Fleet runs one turn per
  request; an overnight loop would sit on top of it or of `pic`.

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
- Normal mode tunnels only the egress profile's hosts, so Mason and GitHub
  release-asset downloads fail. Bake tools or add hosts deliberately.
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

## Cleanup

- `clear.sh prune`: delete stopped labelled containers and volumes whose
  profile directory is gone, unused pack tags, the builder cache and old
  `pi-models/` files. Never unlabelled volumes, or an image a running
  container uses.

## Pins

- Zig 0.17.1 waits for ZLS 0.17.1. Neovim 0.13.0 needs an editor check.
- Go 1.27.5 in `fleet/go.mod` and `fleet_go_image`; Neovim 0.12.7.

## Fleet

- Collect transcripts of interactive `pic` sessions into a node (`pic sync`
  posting Pi's session files, deduplicated by entry id). Check on a real
  session first that compaction and `/tree` only append entries.

## Review follow-ups

- `lib/paths.sh: pi_physical_path` can return the input path unresolved when the
  leaf is missing under a symlinked parent or the symlink depth cap is hit. The
  mount guard must fail closed; add tests and make unresolved paths a refusal.
  This is security-sensitive path algebra; change it with focused tests rather
  than as part of a parser cleanup.
- `clear.sh list` cannot show which image last wrote an agent volume. If that
  matters, write a marker file in the volume; labels are fixed at creation.
