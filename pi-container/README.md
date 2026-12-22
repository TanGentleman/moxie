# Pi in an Apple container

Run [Pi](https://pi.dev) in an Apple
[`container`](https://github.com/apple/container) VM whose only way out is
`pi-proxy`: GitHub, and one model provider or a model server on the Mac. What
is allowed, blocked and trusted: [network boundary](../README.md#network-boundary).

## Setup

Follow the [playbooks](../docs/playbooks.md): set up once, then
`./build.sh full` and `./run.sh check you/your-repo`. `check` spends no model
credits. Images are aarch64-only.

`run.sh` builds the profile's proxy image itself, but never an agent image. It
refuses one built from other sources than the checkout; `./build.sh stale`
rebuilds those.

## Use

```bash
T=~/path/to/tan-toolchains     # your checkout
alias pic=$T/pi-container/run.sh
cd ~/code/your-repo

pic                         # Pi on this folder; edits land on your Mac
pic --instance work         # separate sessions and agent state
pic pi --continue           # Pi with arguments
pic bash                    # any command in the locked VM
pic --clone you/your-repo   # a clone kept in a volume
pic --scratch               # no agent volume; sessions end with the run
pic --image zig             # Zig, zigpeek, Neovim and ZLS too
pic --model-url anthropic   # another provider, for this run
pic config                  # what a run would use, and why
pic images                  # packs, and which are built

pic --manual nvim .         # editor or shell, no Pi, no lock
pic --allow-egress          # Pi with full network and the real key; trusted repos only
pic serve                   # a fleet node: spawn Pi from your phone
```

- Mount a folder only if you trust the repo; use `--clone` otherwise.
- `/quit` exits and deletes the VM. Don't run `/login`: it saves a real key
  into the agent volume.
- `pic proxy` follows the log of this route's proxy. `pic proxy-stop` deletes
  the profile's proxies; the next run starts its own.
- The [enforcer](../enforcer/README.md) prompt hook ships off.
- `run.sh --help` lists the flags.

## Limits

- One model provider per run.
- `--manual` and `--allow-egress` are not sandboxed by the network:
  [manual mode](docs/manual.md), [egress mode](docs/egress.md).
- `run.sh` refuses to mount `~`, `/`, ancestors of `~`, secrets directories,
  or anything overlapping its config, env or settings files.
- A clone stays in its volume until you `git push` or take it out
  ([playbook 5](../docs/playbooks.md#5-no-github-token)).
- Zig 0.17's `std.http.Client` mishandles HTTPS through a CONNECT proxy, so
  `zig fetch` in the VM can fail.

## Docs

- [Configuration](docs/configuration.md): every setting, file, flag and variable.
- [Operations](docs/operations.md): profiles, instances, cleanup.
- [Manual mode](docs/manual.md) and [egress mode](docs/egress.md).
- [Testing](docs/testing.md) and the macOS checklist, [E2E.md](E2E.md).
- [ASSUMPTIONS.md](ASSUMPTIONS.md): the `container` CLI contract.
- [UPGRADES.md](UPGRADES.md): open work.
