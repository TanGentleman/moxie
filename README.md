# tan-toolchains

Run Pi agents in Apple `container` VMs on your Mac, each locked to a proxy that
allows only GitHub and the model (a cloud provider such as OpenRouter or
Anthropic, or a model server on the Mac), and start them from your phone.

## Setup

You need an Apple silicon Mac on macOS 26 and a key for one model provider,
or [a model on the Mac and no key](docs/playbooks.md#4-github-with-a-local-model-no-cloud-key).
A GitHub token is optional: without one Pi pushes nothing
([no GitHub token](docs/playbooks.md#5-no-github-token)). This table is
everything the Mac needs; the images build every other tool.

| What | Needed for | Install |
|---|---|---|
| Command Line Tools (`git`, `python3`) | cloning, `run-tests.sh` | `xcode-select --install` |
| Apple [`container`](https://github.com/apple/container/releases) | every VM | the signed `.pkg` below, once per Mac (admin); `container system start` in each account |
| `jq` | `run.sh`, `clear.sh`, tests | nothing: macOS 26 has `/usr/bin/jq` |
| [Tailscale](https://tailscale.com/download/macos) | fleet only | the app ([fleet step 5](fleet/docs/macos.md#5-tailscale)) |
| [uv](https://docs.astral.sh/uv/) 0.10.4 or later | `spikes/local-model` only | `curl -LsSf https://astral.sh/uv/install.sh \| sh` (per account, no admin); `uv self update` for an older one |
| Zig at the `ZIG_VERSION` pin (0.17.0); Go optional | `mac-e2e.sh ci` only, when changing the repo | [ziglang.org/download](https://ziglang.org/download/), [go.dev/dl](https://go.dev/dl/) |

```sh
xcode-select --install                      # skip if `git --version` works
V=1.7.1                                     # or the newest at github.com/apple/container/releases
curl -fLo /tmp/container.pkg "https://github.com/apple/container/releases/download/$V/container-$V-installer-signed.pkg"
sudo installer -pkg /tmp/container.pkg -target /   # puts container in /usr/local/bin for every account
container system start
```

Use the `.pkg`, not Homebrew's formula: it is on every account's `PATH`.

Upgrade in place, with Pi and `pic serve` stopped (volumes and images stay):

```sh
pi-container/clear.sh export                  # backup of every pi volume, without auth.json
pi-container/run.sh proxy-stop
container system stop && /usr/local/bin/update-container.sh && container system start
container system kernel set --recommended     # otherwise VMs keep booting the old kernel
container builder delete --force
pi-container/run.sh check                     # no FAIL lines
```

Start with the [playbooks](docs/playbooks.md).

## Docs

- [pi-container/README.md](pi-container/README.md): setup, use, limits, and its own docs index.
- [fleet/docs/macos.md](fleet/docs/macos.md): fleet setup on a Mac, with a check per step.
- [fleet/README.md](fleet/README.md): model, API, tests, and what is left out.

Layout: `pi-container/` and `fleet/` are the above. `enforcer/` (a Pi prompt
hook) is built into every image; `zigpeek/` (Zig docs for Pi) into the
opt-in `zig` image.
Working on the repo: [AGENTS.md](AGENTS.md).

## Network boundary

Pi's VM runs behind the egress lock in pi-container's normal mode, `run.sh
check`, and fleet turns.

- **Allowed:** `pi-proxy` only. It tunnels the
  [egress profile](pi-container/docs/configuration.md#egress-profiles)'s hosts
  and sends model calls to one place, and refuses everything else:
  - `standard` (default) tunnels GitHub; model calls go to the
    [provider](pi-container/docs/configuration.md#model-providers), with its
    real key added while Pi holds a placeholder, or to an http `model_url`,
    with no key.
  - `offline` tunnels nothing; model calls go to a `model_url` on this Mac or
    a private address, and Pi gets no GitHub token.
  - Your own profile, or `PI_EXTRA_TUNNEL`, tunnels the hosts you name.

  Each combination of these is a route with its own proxy, port and CA. A
  run's VM can reach only its own route's proxy, so starting one run never
  changes what another can reach.
- **Blocked:** the Mac and its services (for example Continuity's
  `rapportd`), Tailscale's DNS resolver at `100.100.100.100` and with it your
  tailnet names, the tailnet, and the internet, over IPv4 and IPv6.
- **How:** the VM is on the host-only `pi-locked` network, which alone still
  reaches the Mac and Tailscale's resolver. Before anything else runs,
  iptables inside the VM (`pi-container/lib/netlock.sh`) allows only loopback
  and the proxy's port; then `NET_ADMIN` and `NET_RAW` are dropped, so nothing
  Pi starts can change the rules. An image without the `netlock` capability is
  refused.
- **Limit:** the lock trusts the VM's kernel. A kernel exploit could remove
  the rules.
- **Unlocked modes:** `--manual` (a shell without Pi) and `--allow-egress` (Pi
  with the provider's real key) use the container's default network with no lock and no
  proxy. They reach any host and protocol, including the Mac's services and
  Tailscale's resolver.
- **Checks:** `run.sh check` and `pi-container/test/fleet-isolation.sh`
  confirm the lock from inside a VM.

Shipped tools run on macOS and make no network requests. A separate process
owns any network layer; `fleetd` is that process for fleet, loopback-only
behind `tailscale serve`.
