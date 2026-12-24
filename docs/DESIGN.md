# Design

## The idea

A box is one VM running one command, deleted when it ends. It starts with no
network and gets one door. Giving it a network and then blocking it (iptables in
the guest, a proxy VM, a TLS interceptor) takes far more code, and the seal then
rests on the guest's kernel.

```
 box (VM, --network none)                    your Mac
┌───────────────────────────┐              ┌─────────────────────────────────────┐
│ Pi, git, curl, npm …      │              │ moxie                               │
│   │ http://127.0.0.1:3128 │  unix socket │  egress.Proxy                       │
│   └─ socat ───────────────┼──────────────┼─▶ plain http    + key ─▶ service    │
│                           │              │   CONNECT host  allowed? ─▶ site    │
│ /your/project  (shared)   │              │   anything else          ─▶ refused │
└───────────────────────────┘              └─────────────────────────────────────┘
```

Three facts make it this small:

1. `container run --network none` leaves only loopback, and a mounted Unix
   socket is relayed into the VM without any network.
2. Each tool that needs a key can be told to speak plain http inside the box:
   Pi with `models.json`, git with `insteadOf`, gh with `http_unix_socket`. So
   moxie adds the key without intercepting TLS.
3. Everything that must outlive a box is a file on the Mac, so the CLI and GUI
   need no daemon between them.

## Code

```
cmd/moxie          the CLI: flags to calls, nothing else
internal/web       the GUI: HTTP to calls; ui/ is the page, one file per tab
internal/core      what moxie does; run.go's Run is the one way a box starts
internal/egress    the proxy: what gets out, and the log of it
internal/backend   the interface that runs boxes, and Apple's implementation
scripts            build, end-to-end test, and stand-ins for a Mac and a model
```

Imports go one way: `cmd → web → core → egress, backend`. `egress` and
`backend` know nothing of Pi or of each other.

A run, in order: read the profile, refuse an unsafe folder, build the image if
its Dockerfile changed, write `runs/BOX/`, listen on its socket, start the
box, and on exit close the socket and record the result. In the box,
`boot.sh` refuses to go on if there is a network card, connects
`127.0.0.1:3128` to the socket, copies Pi's settings in and runs the command.

## Decisions

- **Go.** One static binary holds the proxy, HTTP server and page, from the
  standard library alone.
- **The proxy lives in the `moxie run` process**, not in a daemon. If moxie dies,
  the box has no way out, and the next `moxie` run stops it. Boxes cannot affect each
  other's egress.
- **Policy is read on each request**, so edits are live with no channel between
  the GUI and running boxes. If `config.json` is invalid, every
  request is refused until it is fixed.
- **A refused request fails at once.** Holding it open would hang tools.
- **Tunnels go only to public addresses, checked after DNS**, so an allowed
  name cannot lead to the Mac or the LAN. Services may be local: only you can
  edit `config.json`.
- **GitHub is a service, not a site.** In a tunnel moxie cannot see whose token
  is used, so a box could push to an account of its own. A service drops the
  box's credentials, and a refusal never suggests allowing a service's host.
- **Any one provider's key is enough.** If the profile's model has no key and
  another of its providers does, moxie says so and lets Pi pick a model.
- **Changed git settings are named, not undone or mounted read-only**: a plain
  `git push -u` writes them too. What everyday git writes is not named
  (`core/git.go`).
- **The folder that holds the running moxie is not shared**: a box could replace it.
- **`offline` is a rule, not a label.** A config that breaks it is invalid, so a
  later edit cannot open the box by mistake. A service is on this Mac if its
  address is a loopback one.
- **A `-p` in the wrong place is an error.** Overlooked, it would send the prompt
  to another profile's model.
- **A service needs no per-path rules.** The key's own scope is the limit.
- **Sessions are per project folder**, so one project's Pi cannot read another's.
  Offline boxes have a second folder, so `--continue` in a cloud profile cannot
  send an offline conversation out.
- **What a box writes is hostile input.** Session files are opened through
  `os.Root`, so a symlink cannot lead out; a session is listed only under the
  folder it was made in, so resuming cannot share more; the page runs under a
  strict content policy.
- **A damaged session is marked, not hidden.** Pi leaves a line cut short if its
  box is killed as it writes, and goes on below it. An import is refused instead:
  its original is still there.
- **The GUI's API needs a token**, new each time `moxie ui` starts. Other
  websites, other accounts on the Mac, and boxes cannot use it.
- **The GUI starts Pi in your terminal** instead of drawing one.

## Another backend

Implement `backend.Backend`, keep the promise in its package comment, and choose
it in `cmd/moxie/main.go`. `scripts/fake-container` shows how little Docker needs.
A remote one needs a stream in place of the socket.

## Apple's container

Run end to end on 1.7.1, with real keys and a push to GitHub. 1.8.0 keeps the
flags and JSON moxie uses, but has not been run.

Apple neither documents nor tests `--network none`; that is why `boot.sh` checks
for a network card. After upgrading `container`, run `scripts/e2e.sh` or `moxie check`.

Test by hand on a Mac: *Open in Terminal*, *Resume*, and closing the terminal
window (the box should leave `moxie ls`).

## Not done yet, likeliest first

1. A notarised release, and the image on a registry for a faster first run.
2. Keys in the macOS Keychain instead of `secrets.env` (`core/secrets.go`).
3. CPU and memory per box in the GUI (`container stats --format json`).
4. Provider subscriptions (`/login`), which refresh tokens inside the box.
5. Running Pi headless from the GUI (`pi --mode rpc`), for a phone view.

Left out on purpose: volumes, cloning a repo for you, several config directories
(`MOXIE_HOME` gives you one), and per-binary rules.
