# Testing

From `pi-container/`; needs `jq` and Python 3.9, no container or network:

```bash
./test/run-tests.sh
```

| Test | Covers |
| --- | --- |
| `test-integration.sh`, `test-serve.sh` | `run.sh`, `clear.sh`, `pic serve` against `test/fake-container.sh`, which serves inspect payloads and records the exact argv |
| `test-proxy.sh` | `proxy.py`'s routes |
| the other `test-*.sh` | one `lib/` file each |
| `fleet/e2e/pi-ctr.sh` | real `fleetd`, `run.sh` and `pi-ctr` against the fake container |

CI also runs enforcer against the pinned Pi, and fleet's Go tests with real Pi
behind `proxy.py`. It builds no image.

On a Mac:

| Command | Covers |
| --- | --- |
| `./test/mac-e2e.sh` | everything scriptable in [E2E.md](../E2E.md) |
| `./test/fleet-e2e.sh REPO` | real turns through the tailnet URL ([fleet step 8](../../fleet/docs/macos.md#8-verify-before-relying-on-it)) |
| `./test/fleet-isolation.sh SID` | what a turn's VM can reach |
| `./test/record-fixtures.sh` | re-records the CLI's JSON; reports `SHAPE CHANGED` when a path the parsers use moved. Review `git diff test/fixtures/container`. |
