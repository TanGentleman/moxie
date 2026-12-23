# Working on moxie

Read `README.md` and `docs/GUIDE.md` for what it does, `docs/DESIGN.md` for how and why, `docs/REFERENCES.md` for sources.

```sh
go vet ./... && go test ./...    # fast; no container needed
scripts/build.sh                 # builds ./moxie
scripts/e2e.sh                   # builds ./moxie, then real boxes: on a Mac, or on Linux with Docker
OFFLINE=1 scripts/e2e.sh         # where the internet is not reachable directly
```

To work on the GUI without a Mac or keys, with Docker and jq: link `scripts/fake-container` onto
`PATH` as `container`, run `scripts/fake-model`, copy `scripts/test-config.json`
to `config.json` in a new `MOXIE_HOME`, `moxie secret CANARY`, then `moxie` and `moxie ui`.
The page is embedded, so rebuild after editing it.

To release, push a tag `vN.N.N`, run `scripts/e2e.sh` on a Mac, then publish the
draft that CI made. CI has only Docker.

If you had no Mac, say that Apple's `container` was not exercised.

## Rules

- A box has no network and one socket. Anything it may reach goes through
  `internal/egress` and into its log. Do not add a second way out.
- A secret never enters a box, argv or a log, unless a profile's `env` says so.
- When a check cannot be made, refuse.
- Treat everything a box can write as hostile: its session folder, its
  requests, the hosts it names.
- `core` holds the behaviour. If the CLI and the GUI both need it, it goes there.
- Keep the backend interface to what a run needs, and Apple's flags and JSON
  inside `backend/apple.go`.
- State is files in `~/.moxie`. No daemon, no database.
- Standard library only. Plain JavaScript, no build step.
- Test what would be a security bug or data loss; let `scripts/e2e.sh` cover the rest.
- Each fact has one home in the docs. Update it with the code and delete what
  is stale. Write home-folder paths as `~/...`.

Commits: `scope: lowercase imperative summary`, then why. Commit or push only
when asked.
