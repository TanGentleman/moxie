# Operations

Run commands from `pi-container/`; `pic` is an alias for `run.sh`.

## Profiles and instances

An **instance** (`--instance NAME`) has its own agent volume: sessions,
`auth.json` and installed extensions. Use one per terminal. Names are
lowercase letters, digits and hyphens, up to 24 characters.

A **profile** (`PI_CONFIG_DIR`) has its own env file, settings, network,
proxies and volumes. Agent images and the builder cache are machine-wide.

Instances that mount the same folder share its files; use `--clone` to give
each its own checkout.

## Manage

```bash
./clear.sh list                                   # profiles, instances, sessions, clones
./clear.sh save --instance work                   # copy sessions to ~/.pic/backups
./clear.sh nuke agent --instance work             # save, then delete its agent volume
./clear.sh nuke clones --instance work            # delete its clone volumes
./clear.sh nuke profile                           # delete everything but config files and the shared images
./clear.sh nuke all                               # and the active agent image and builder cache
./clear.sh export                                 # back up every pi volume, without auth.json
./clear.sh import ~/.pic/backups/export-<time>    # recreate them
```

- Every `nuke` that deletes an agent volume saves its sessions first, except
  when the agent image is gone: then it says so and deletes without a backup.
- **Unpushed work in a clone volume is lost.** Look first:
  `pic --manual --clone you/your-repo git log --branches --not --remotes --oneline`.
- `nuke all` deletes one agent image, which other profiles may use, and keeps
  the other packs.
- Config, project files, backups and `~/.pic/fleet` are never touched.

## Start from scratch

With every `pic` and `pic serve` stopped, and unpushed work taken out:

```bash
./clear.sh nuke all
./build.sh full                                   # or the pack you use
./build.sh fleet                                  # if you run pic serve
./run.sh check you/your-repo
```

## Retire a profile

```bash
PI_CONFIG_DIR=~/.pic/profiles/work ./clear.sh nuke profile
rm -rf ~/.pic/profiles/work
```

Names derive from the path, so this also works after the directory is gone;
`list` marks such a profile `(missing)`. Do it: its proxies may still run, each
holding a real provider key.
