# Design

## The idea

Earlier versions gave the VM a network and then worked to take it away:
iptables in the guest, a second VM for the proxy, a TLS interceptor with its
own CA, a host-only network, ports hashed from routes, and a lock around it
all. That was 12,000 lines, and the seal still rested on the guest's kernel.

This version starts from a box with no network and adds one door.

```
 box (VM, --network none)                    your Mac
┌───────────────────────────┐              ┌─────────────────────────────────────┐
│ Pi, git, curl, npm …      │              │ pic                                 │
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
   pic can add the key without intercepting TLS, and no CA is needed.
3. Files on the Mac can hold everything that must outlive a box. Nothing has
   to be exported from a volume, and the CLI and GUI meet in the file system.

## Words

| Word | Means |
| --- | --- |
| box | one VM running one command; deleted when it ends |
| profile | a kind of box and what it may reach |
| service | an API pic calls for a box, adding its key |
| image | the base Dockerfile plus your lines |
| session | one Pi conversation, a `.jsonl` file |
| run | the record of one box, kept after it is gone |

## Code

```
cmd/pic            the CLI: flags to calls, nothing else
internal/web       the GUI: HTTP to calls; ui/ is the page, one file per tab, no build step
internal/core      what pic does; run.go's Run is the one way a box starts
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

- **Go.** One static binary with the proxy, HTTP server and page inside it,
  from the standard library alone. That is what a download needs to be.
- **The proxy lives in the `pic run` process**, not in a daemon. If pic dies,
  the box has no way out, and the next run ends it. Boxes cannot affect each
  other's egress.
- **Policy is read on each request.** That makes edits live without any
  channel between the GUI and running boxes. An open tunnel outlives a removal,
  and a config broken by hand refuses everything until it is mended.
- **A refused request fails at once** and shows up in the GUI to be allowed.
  Holding it open would hang tools.
- **Tunnels go only to public addresses, checked after DNS**, so an allowed
  name cannot lead to the Mac or the LAN. Services may be local, because you wrote them.
- **A service needs no per-path rules.** The key's own scope is the limit.
- **Sessions are per project folder**, so one project's Pi cannot read another's.
- **What a box writes is hostile input.** Session files are opened through
  `os.Root`, so a symlink cannot lead out; a session is listed only under the
  folder it was made in, so resuming cannot share more; the page runs under a
  strict content policy.
- **The GUI's API needs a token**, new each time `pic ui` starts. Other
  websites, other accounts on the Mac, and boxes cannot use it.
- **The GUI starts Pi in your terminal** instead of drawing one. Every start
  button shows the command it runs.

## Another backend

Implement the six methods of `backend.Backend` and keep its promise: no
network, one mounted socket. `scripts/fake-container` shows that Docker needs
little: it already takes the same `run` flags. Choose the backend in
`cmd/pic/main.go`. A remote one needs a stream in place of the socket.

## Apple's container, and its next version

pic uses six commands of the `container` CLI, all in `backend/apple.go`, and
reads two of their JSON outputs. It has run end to end on 1.7.1, with real keys
and a push to GitHub. In 1.8.0 the source of all it uses is unchanged.

One thing has no promise from Apple: `--network none` works, and is in neither
their documentation nor their tests. So `boot.sh` looks for itself in every
box, and a version that dropped it would stop pic rather than unseal it. After
an upgrade, run `scripts/e2e.sh`, or just `pic check`. If the socket mount
ever goes, the fallback is a host-only network and the iptables lock from v10
(`pi-container/lib/netlock.sh`), within `backend/apple.go` and `boot.sh`.

By hand on a Mac, once: *Open in Terminal*, *Resume*, and closing the terminal
window (the box should leave `pic ls`).

## Left out, in the order it might come back

1. Notarising `pic`, for people who download it with a browser, and the image
   on a registry, for a faster first run.
2. Keys in the macOS Keychain instead of `secrets.env` (`core/secrets.go`).
3. CPU and memory per box in the GUI (`container stats --format json`).
4. Provider subscriptions (`/login`), which refresh tokens inside the box.
5. Running Pi headless from the GUI (`pi --mode rpc`), which a phone view would need.
6. A second backend.

Left out on purpose: volumes, clone mode (`git clone`, then `pic`), several
config directories (`PIC_HOME` gives you one), and per-binary or per-path rules.
