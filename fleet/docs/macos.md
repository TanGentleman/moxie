# fleet on macOS

From a clean Mac to spawning Pi sessions from your phone. What a session and
a turn are, and the security model: [the fleet README](../README.md).

Run each block in Terminal (zsh), in order, and don't go on until its check
passes. First run `setopt interactivecomments` (add it to `~/.zshrc`):
without it, zsh passes a trailing `# comment` to the command.

## Before you start

- The Mac and model key of the [root README's Setup](../../README.md#setup),
  and an admin login.
- A GitHub repo for the agents, and a token for it if turns should push.
- A [Tailscale](https://tailscale.com) account (free is enough) and the
  Tailscale app on your phone.

| What | Where |
|---|---|
| Repo | `$T`, your checkout; set `T` in each new terminal |
| `fleetd` | `$T/fleet/bin/fleetd`, built by `build.sh fleet` |
| Agent image | `pi-full:local`, built by `build.sh full`; `PI_IMAGE=min` or `zig` picks another |
| Node config | `~/.pic/machine.env`, or the shell that runs `pic serve`; read once at start |
| Provider key, GitHub token | `~/.pic/config/env`, mode 600; only the proxy and the VM read them |
| Sessions | `~/.pic/fleet` (fixed); each turn's errors in `~/.pic/fleet/sessions/<sid>/stderr-N.log` |
| Code | branch `fleet/<sid>` in the repo you picked; without a GitHub token, or on `min`, `~/.pic/fleet/sessions/<sid>/state/repo.bundle` |

## 1. Command Line Tools and container

Do the [root README's Setup](../../README.md#setup).

Check: `container system status` succeeds.

## 2. Repo and keys

Do the playbooks' [Set up once](../../docs/playbooks.md#set-up-once), with
`GITHUB_TOKEN` in the env file for the repos agents may push to. Without a
token, turns push nothing
([playbook 5](../../docs/playbooks.md#5-no-github-token)), and the checks below
that read `fleet/<sid>` on GitHub don't apply.

Don't `export` a provider's key in your shell: `pic serve` refuses to start.
Every later step runs from `$T/pi-container`.

## 3. Test and build

```sh
./test/run-tests.sh       # ends: run-tests.sh: all tests passed
./build.sh full           # pi-full:local; the first build takes a while
./build.sh fleet          # fleet's tests (ok per package), then fleet/bin/fleetd
file ../fleet/bin/fleetd  # Mach-O 64-bit executable arm64
../fleet/bin/fleetd -version  # the commit it was built from; -dirty if the tree was not clean
```

A failing test builds nothing.

## 4. Check the VM

```sh
pic check you/your-repo         # no FAIL lines
```

## 5. Tailscale

1. Install the app from https://tailscale.com/download/macos and open it.
   Allow the VPN configuration and turn on its network extension (System
   Settings → General → Login Items & Extensions → Network Extensions).
   Log in **as yourself**, not with a tagged auth key.
2. Menu bar icon → Settings → CLI integration → install. Check:
   `tailscale version`.
3. In the admin console's DNS page (https://login.tailscale.com/admin/dns),
   enable **MagicDNS** and **HTTPS Certificates**.

## 6. Serve

```sh
pic serve --check       # one ok/FAIL line per check, then: pic serve: ready
caffeinate -i $T/pi-container/run.sh serve
```

That runs `pic serve` and keeps the Mac from idle-sleeping (`caffeinate`
needs the full path; it can't run the `pic` alias). It runs `fleetd` and
`tailscale serve` in the foreground; Ctrl-C stops both. A closed laptop lid
still sleeps the Mac.

In a **second terminal**, paste these helpers. Later steps use them; paste
them again in any new terminal.

```sh
cd $T/pi-container
URL=https://$(tailscale status --json | jq -r '.Self.DNSName | rtrimstr(".")')
sessions() { curl -sS --fail-with-body "$URL/v1/sessions" | jq -r '.[] | .sid + "  " + (.title // "")'; }
st() { curl -sS --fail-with-body "$URL/v1/sessions/${1:?usage: st SID}" | jq '{repo, branch, base, commit, running}'; }
# GitHub API with the token from the env file (passed on stdin, not in ps):
ghapi() { sed -n 's/^GITHUB_TOKEN=/Authorization: Bearer /p' ~/.pic/config/env |
  curl -sS --fail-with-body -H @- -H 'Accept: application/vnd.github+json' "https://api.github.com/repos/$1"; }
tip() { ghapi "$1/git/ref/heads/$2" | jq -r .object.sha; }                                  # tip REPO BRANCH
ghcat() { ghapi "$1/contents/$3?ref=$2" | jq -r '.content | gsub("\n"; "") | @base64d'; }   # ghcat REPO BRANCH PATH
```

Check:

```sh
curl -sS --fail-with-body "$URL/v1/node" | jq .harnesses   # ["pi-ctr"]
curl -sS --fail-with-body "$URL/v1/node" | jq .config      # {"image":"full","egress":"standard","model_url":"openrouter"}
```

The first request to a new Tailscale name can fail TLS for a few seconds
while the certificate is issued; repeat it.

## 7. Spawn from the phone

Open `$URL` on the phone, with Tailscale on, and fill in:

- **repo**: `you/your-repo`, one the token can push to (without a token,
  one with a mirror, or a public one). Empty makes a scratch session:
  nothing Pi writes survives the turn.
- **branch**: where the first turn starts; empty means the default branch.
- **model**: empty uses `settings.json`'s default.
- **prompt**

A session's id (`sid`) is the part of the page's URL after `#`; `sessions`
lists them. Check, after the first turn ends:

```sh
sid=s0123456789abcdef            # yours
st $sid                          # running false, commit set
tip you/your-repo fleet/$sid     # the same commit
```

Without a token nothing is pushed; instead:

```sh
git bundle list-heads ~/.pic/fleet/sessions/$sid/state/repo.bundle   # the same commit, as fleet/$sid
```

## 8. Verify before relying on it

Once per new Mac, and before calling a branch stable. Use a private
throwaway repo with a README, added to the token's repos. Every check is a
blocker if it fails.

```sh
REPO=you/fleet-e2e
```

**Scripted.** With `pic serve` up:

```sh
./test/fleet-e2e.sh $REPO
```

Set `PI_CONFIG_DIR` (or `PI_ENV_FILE`) as for `pic serve`: the token comes
from that profile's env file.

It runs real turns through `$URL` and checks the results on GitHub with the
env file's token. Each line is a blocker:

- isolation: `fleet-isolation.sh` blocks every Mac, tailnet, DNS and internet
  probe from a turn's VM;
- turn: `base` is main's tip, `commit` is `fleet/$sid`'s tip with `hello.txt`;
- follow-up: Pi remembers the first turn; the new commit's parent is the first;
- fork: the fork's `base` is the parent's `commit`;
- abort: `aborted`, branch unchanged, no `fleet-$sid` container, the next
  prompt runs;
- refusals: a workflow change and a token-shaped string in a file are `push refused`, branch
  unchanged. If Pi declined to run the command, rerun.

Then check that fleetd listens on loopback only (`lsof -nP -iTCP -sTCP:LISTEN
| grep fleetd` shows `127.0.0.1`), and that `pic proxy` showed no `deny`.

**By hand.**

- [ ] Scratch: spawn with repo empty and `Create note.txt containing hi`, then
      send `Run ls.`: Pi remembers the first turn, and `note.txt` is gone.
- [ ] Send `Run sleep 120 in bash`, then `kill -9 "$(pgrep -f 'fleetd -listen')"`.
      `pic serve` exits; within a few seconds `container ls` has no
      `fleet-$sid` and `pgrep -f pi-ctr` prints nothing.
- [ ] Start `pic serve` again (step 6). The session's last event says
      `node restarted`, and the next prompt continues the conversation and
      `fleet/$sid`.
- [ ] Ctrl-C `pic serve`: `tailscale serve status` shows nothing and
      `container ls` has no `fleet-` container.

**Another node config.** Set the variables in the shell that runs
`pic serve`; `curl -sS "$URL/v1/node" | jq .config` must show them.

- [ ] `PI_MODEL_URL=anthropic`, with its key in the env file: a scratch
      session answers. `ANTHROPIC_API_KEY=x pic serve --check` fails.
- [ ] `PI_IMAGE=min PI_EGRESS=offline PI_MODEL_URL=http://gateway:8090`, with
      a [local model](../../spikes/local-model/README.md) up: a scratch
      session answers. A repo session with no mirror fails, and
      `stderr-1.log` names the `git clone --mirror` command; after running
      it, a new one commits to `state/repo.bundle`.

**Optional.** With a second tailnet login, `$URL` answers 403. Each of these
makes `pic serve --check` print a `FAIL` line (restore each after): Tailscale
logged out, HTTPS certificates off, `container system stop`, `chmod 644` on
the env file, the provider's key removed from it.

## 9. Upgrade or remove

```sh
cd $T && git pull && cd pi-container && ./build.sh stale && ./build.sh fleet
```

Then restart `pic serve`. To upgrade `container`, stop `pic serve` and follow
the [root README](../../README.md#setup). When `pic check` warns about
`lastChangelogVersion`, update it in `~/.pic/config/settings.json`.

To remove: stop `pic serve`, then delete `~/.pic/fleet` (every session) and
`~/.pic/config/env`.

## Troubleshooting

Rerun a failing `curl` with `-sS -i` and without `jq`: the status line and
body say what's wrong.

| Symptom | Cause |
|---|---|
| `caffeinate: pic: No such file or directory` | `caffeinate` can't run an alias; use the full path (step 6). |
| `pic serve` prints `FAIL` lines | Each says what to fix. |
| `404 page not found` | The path is wrong; usually `$sid` is empty or starts with `#`. |
| `no such session` | `$sid` isn't in `sessions`. |
| `jq: parse error` | The reply is an error, not JSON (see above). |
| `401` / `no tailnet identity` | The request skipped `tailscale serve`; use `$URL`, not `127.0.0.1:7433`. |
| `403` | Your login isn't an `-owner`. |
| `421 unexpected Host` | A `-url` you passed doesn't match the name you used. Drop it. |
| `409` on input | A turn is running; wait for it, or Abort. |
| `push refused: ...` | The session's last event says why. |
| `cannot check out fleet/<sid>` or `cannot fetch base` | The token can't read the repo, or the base commit was force-pushed away. Without a token, the mirror is older than the session: `git -C MIRROR fetch --prune` (`pic config` names it). |
| `the clone lacks this session's commit` or `cannot read repo.bundle` | Without a token, the mirror is older than the session's last push: refresh it as above. With a token, a commit the bundle builds on was force-pushed away on GitHub. |
| An edit to `~/.pic/machine.env` has no effect | `fleetd` reads the node config once at start; restart `pic serve`. |
| Every turn fails after a `machine.env` edit | Each turn's `run.sh` still checks the file; `stderr-N.log` names the problem (often `chmod go-w`). |
| Turn fails before Pi starts | `~/.pic/fleet/sessions/<sid>/stderr-N.log` has `run.sh`'s message. |
| Turn exits 3 | Pi's saved session is gone or changed; fork from an earlier turn. |
| A session shows `Unreadable` | Another `fleetd` version wrote its log. It's skipped and left as is; move `~/.pic/fleet/sessions/<sid>` out to clear it. |
| `fleet-<sid>` in `container ls` after a crash | Start `pic serve` again; it stops the leftover first. |
| `ghapi` says `Bad credentials` or `Not Found` | The token is wrong, or the repo isn't in its list. |
| Unreachable from the phone | The Mac is asleep or `pic serve` isn't running. |
