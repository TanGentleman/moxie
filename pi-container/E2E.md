# macOS end-to-end checklist

Apple `container` doesn't run in CI, so run this on a Mac before calling a
branch stable, and before a merge to `main` or a tag. Any failure blocks.

## Setup

Quit every Pi first. On GitHub, make a private repo `tan-toolchains-e2e` with
a README, and a fine-grained token for only that repo
([scope](docs/configuration.md#host-env-file)). From `pi-container/`:

```sh
R=your-github-login/tan-toolchains-e2e
export PI_CONFIG_DIR=~/.pic/profiles/e2e-test PI_INSTANCE=e2e
unset PI_IMAGE PI_EGRESS PI_MODEL_URL PI_ENV_FILE PI_CLONE
mkdir -p $PI_CONFIG_DIR && (umask 077; cp ~/.pic/config/env $PI_CONFIG_DIR/env)
open -e $PI_CONFIG_DIR/env      # set GITHUB_TOKEN to the test token
```

## Scripted

```sh
./test/mac-e2e.sh --repo $R ci build auto     # no FAIL lines
```

It covers keys, the lock, packs, manual and egress mode, instances, routes,
clones, the mount guard and the Zig tools. Do the checks below, then:

```sh
./test/mac-e2e.sh --repo $R cleanup --destroy
```

`cleanup` deletes the e2e profile's volumes, proxies and network, the builder
cache and `pi-full:local`, which it rebuilds.

## By hand

### In Pi's TUI
- [ ] `/model` works, and `/quit` exits.
- [ ] After changing `/settings`, and `Ctrl+S` in `/model`, `/thinking` and
      `/scoped-models`, the host `settings.json` is unchanged. An edit to the
      host file applies on the next launch.
- [ ] `./run.sh bash -c 'enforcer on'`, then in Pi a prompt containing `ghp_`
      is refused with a warning, and a clean one is sent.
- [ ] A session made with `--allow-egress` continues in a normal run.
- [ ] `./run.sh proxy` follows the log while Pi works, and never shows a key.
- [ ] `./run.sh --scratch pi -p 'Say hi'` answers and adds no agent volume.

### Settings and images
- [ ] Add a comment to `Dockerfile`: `./run.sh check` exits 2 naming
      `build.sh stale`, and `PI_ALLOW_STALE_IMAGE=1 ./run.sh check` runs.
      Revert it: `./run.sh check` runs again.
- [ ] `chmod g+w ~/.pic/machine.env` (make one if you have none): `./run.sh
      config` exits 2 naming `chmod go-w`, which fixes it.

### No token
With no `GITHUB_TOKEN` in the env file, and `--instance e2emirror`:
- [ ] `--clone $R` fails and names the `git clone --mirror` command. After
      running that on the Mac, it works, and `git push` in the VM fails.
- [ ] A commit made there comes out as a bundle
      ([playbook 5](../docs/playbooks.md#5-no-github-token)).

### Offline
With `./test/mac-e2e.sh`'s `min` image and a model server on port 8090
([local model](../spikes/local-model/README.md)):
- [ ] `./run.sh --image min --egress offline --model-url http://gateway:8090
      check` has no FAIL lines, and the same with `pi -p 'say hi'` answers.
- [ ] Without `--egress offline` and without a provider key in the env file,
      `check $R` has no FAIL lines.
- [ ] A session of more than `PI_MODEL_CONTEXT` tokens compacts and goes on.

### Another provider
With `ANTHROPIC_API_KEY` in the env file:
- [ ] `./run.sh --model-url anthropic check $R` has no FAIL lines.
- [ ] `./run.sh --model-url anthropic pi -p 'say hi'` answers.
- [ ] With a wrong key, `check` fails naming HTTP 401.

### Fleet
- [ ] [fleet/docs/macos.md step 8](../fleet/docs/macos.md#8-verify-before-relying-on-it).

## Release

A release is an annotated tag on a commit that passed everything above, and
`mac-e2e.sh` in a new standard account. Every step tests one SHA; a fix
starts over.

1. Push the commit, wait for CI, and do the checklist from a clean checkout.
2. Make the test account. Only one account can run `container` at a time:

   ```sh
   container system stop
   U=pitest
   sudo sysadminctl -addUser $U -fullName "pi-container release tester" -password -
   sudo createhomedir -c -u $U
   sudo install -o $U -g staff -m 600 $PI_CONFIG_DIR/env /Users/$U/release.env
   ```
3. Switch to it (Fast User Switching). Follow the
   [playbooks](../docs/playbooks.md)' setup literally, with
   `cp ~/release.env ~/.pic/config/env` as the env file. Then, on the SHA:

   ```sh
   cd $T/pi-container
   ./test/run-tests.sh
   ./test/mac-e2e.sh --repo OWNER/tan-toolchains-e2e build auto
   container system stop
   ```

   Log out, not just switch away: a logged-in account cannot be deleted.
4. Back in the main account:

   ```sh
   sudo sysadminctl -deleteUser pitest         # with its home and release.env
   container system start
   git tag -a vX.Y.Z -m "vX.Y.Z" && git push origin vX.Y.Z
   ```

   The tag message notes anything skipped, and why.
