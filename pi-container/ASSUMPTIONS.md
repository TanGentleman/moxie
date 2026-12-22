# Assumptions about external output

`run.sh` and `clear.sh` read Apple's `container` CLI. `lib/inspect.sh` parses
only the paths below, with `jq`, as observed on the version in
`test/fixtures/container/provenance.txt`. Any other shape yields no value or
an `unverified` verdict, and a run refuses it. Refresh the captures on a Mac
with `./test/record-fixtures.sh`.

Before `container` 1.4.1, JSON output escaped `/` as `\/`; `jq` decodes both.

| Assumption | Code | Fixture |
| --- | --- | --- |
| `container inspect <name>` is an array; state is at `[0].status.state`. Values are `running`, `stopped`, `stopping`, `exited`, `created`, `paused`, `unknown`. | `lib/inspect.sh: pi_proxy_state_from_json` | `inspect/proxy-running.json`, `inspect/proxy-stopped.json`, `inspect/proxy-paused.json` |
| A failed `container inspect` is `absent`; an existing container with no recognised state is `unknown` and is recreated. | `run.sh: proxy_state`, `ensure_proxy` | `test/test-integration.sh` |
| `container network inspect <name>` is an array; the only host-only mode is `[0].configuration.mode == "hostOnly"`. Any other mode is `not-host-only`; a missing or non-string mode is `unverified`. | `lib/inspect.sh: pi_network_host_only_verdict` | `network/host-only.json`, `network/nat.json`, `network/no-mode.json` |
| Subnets are `[0].configuration.ipv4Subnet` and `[0].status.ipv4Subnet`. Every subnet present must match `PI_LOCKED_SUBNET`. jq decodes both `/` and older `\/` captures, so no textual unescape pass is needed. | `lib/inspect.sh: pi_network_has_subnet` | `network/host-only.json`, `network/host-only-escaped.json` |
| A network's IPv4 gateway (the Mac's side) is the string at `[0].status.ipv4Gateway`. `run.sh` reads the `default` network's to resolve `gateway` in `model_url`; a missing or non-IPv4 value is refused. | `lib/inspect.sh: pi_network_gateway_from_json` | `network/host-only.json` (observed), `network/nat.json` (hand-built) |
| `container image inspect <name>` is an array. The image config is at `[0].variants[0].config.config`: `Env` and `Labels`. History is at `[0].variants[0].config.history[].created_by`. Precedence is Env, label, history. With no version, the parser returns empty and `ensure_settings` uses the Dockerfile ARG. | `lib/inspect.sh: pi_image_version_from_json` | `image/inspect.json`, `image/env-version.json`, `image/label-version.json`, `image/history-version.json`, `image/no-version.json` |
| The image's source hash is the `pi-container.source-hash` label, which `build.sh` sets. `run.sh` refuses an image without it, or with another checkout's. | `lib/inspect.sh: pi_image_source_hash_from_json`; `run.sh: require_fresh_image` | `test/test-inspect.sh` inline payloads |
| Image capabilities are the `PI_CONTAINER_CAPABILITIES=<comma-list>` entry in the same `Env` array. An absent value is refused: the image predates the egress lock and must be rebuilt. | `lib/inspect.sh: pi_image_capabilities_from_json`; `run.sh: require_image_capability` | `test/test-inspect.sh` inline payloads |
| `container volume inspect <name>` is an array; labels are at `[0].configuration.labels`. Label values are plain on 1.4.1+; older captures may escape slashes as `\/` and jq decodes them. Lookup is by exact key. | `lib/inspect.sh: pi_volume_label_from_json` | `volume/labelled.json`, `volume/escaped-labels.json` |
| `container volume list -q`, `container network list -q` and `container list -a -q` print one name per line. | `run.sh: volume_exists`, `ensure_network`; `clear.sh: all_volumes`; `names.sh: pi_profile_proxies` | `test/fake-container.sh` |
| `container run` exits non-zero when the container fails. | `run.sh` exec; `clear.sh: save_sessions` | `test/fake-container.sh` (`fail/<key>`) |

## VM runtime

The egress lock (`lib/netlock.sh`) depends on these, observed with
`test/vm-net-diag.sh` on `container` 1.6.1 and 1.7.1. `run.sh check` and
`test/fleet-isolation.sh` check the result in a real VM.

| Assumption | Code |
| --- | --- |
| `container run` accepts `--cap-add NET_ADMIN`; the default bounding set (`a80425fb`) has `SETPCAP` but not `NET_ADMIN`. | `run.sh` |
| The VM kernel has `ip_tables` (legacy iptables) and no `nf_conntrack`, so the rules are stateless OUTPUT rules. | `lib/netlock.sh` |
| The container runs as root, so dropping a capability from the bounding set removes it from every program it starts. | `lib/netlock.sh` |
