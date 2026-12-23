# References

Checked 2026-12-22 against Apple container 1.7.1 and
1.8.0, and Pi 1.11.0.

## Apple container

- [Command reference](https://github.com/apple/container/blob/main/docs/command-reference.md).
- What changed below moxie between versions: [container](https://github.com/apple/container/compare/1.7.1...1.8.0), and [containerization](https://github.com/apple/containerization/compare/0.54.0...0.60.1), which holds the socket relay (`UnixSocketRelay.swift`, `VsockProxy.swift`).
- [`Utility.swift`](https://github.com/apple/container/blob/1.7.1/Sources/Services/ContainerAPIService/Client/Utility.swift): `noNetworkName` gives a container no network attachments.
- [`RuntimeService.swift`](https://github.com/apple/container/blob/1.7.1/Sources/Services/RuntimeLinux/Server/RuntimeService.swift): a `-v` source that is a socket is relayed into the VM, as `--ssh` is.
- [`Vminitd.swift`](https://github.com/apple/containerization/blob/0.60.1/Sources/Containerization/Vminitd.swift): `standardSetup` brings `lo` up whatever the network.
- [`Parser.swift`](https://github.com/apple/container/blob/1.7.1/Sources/Services/ContainerAPIService/Client/Parser.swift): `-v` splits on `:`; `--env-file` takes values literally, quotes included.
- [Container](https://github.com/apple/container/tree/1.7.1/Sources/ContainerResource/Container) and [output](https://github.com/apple/container/tree/1.7.1/Sources/ContainerResource/Output) structs: the source of the JSON in `backend/apple.go`.
- `container machine` is not a sandbox: it mounts your home folder.

## Pi

- [Documentation](https://pi.dev/docs/latest), [source](https://github.com/earendil-works/pi) and [changelog](https://github.com/earendil-works/pi/blob/main/packages/coding-agent/CHANGELOG.md).
- [models.json](https://pi.dev/docs/latest/models-configuration.md): `baseUrl` alone reroutes a built-in provider. Anthropic's must not end in `/v1`, whatever the example shows.
- [Session format](https://pi.dev/docs/latest/session-format.md): a tree by `parentId`; the last entry is the current branch.
- [Environment variables](https://pi.dev/docs/latest/environment-variables.md): `PI_OFFLINE` stops update checks and downloads.
- [Containerization](https://pi.dev/docs/latest/containerization.md) and [RPC mode](https://pi.dev/docs/latest/rpc.md), for driving Pi from another program.

To upgrade Pi: change the version and day in `internal/core/files/Dockerfile`, run
`scripts/e2e.sh`, then `moxie check` with real keys.

## Providers

What makes a provider a way out:

- OpenRouter: [web fetch](https://openrouter.ai/docs/guides/features/server-tools/web-fetch.md) of any URL.
- OpenAI: [remote MCP servers](https://developers.openai.com/api/docs/guides/tools-connectors-mcp), at any address.

## git and gh

- [`url.BASE.insteadOf`](https://git-scm.com/docs/git-config#Documentation/git-config.txt-urlltbasegtinsteadOf); `git remote -v` shows the rewritten URL, and gh reads the host from it.
- [`http_unix_socket`](https://cli.github.com/manual/gh_config): gh then sends plain http down the socket, for every host.

## Projects studied

| Project | Taken | Avoided |
| --- | --- | --- |
| [OpenShell](https://github.com/NVIDIA/OpenShell) | keys as placeholders swapped on the way out; refuse, record, approve, retry | gateway, supervisor and driver services; per-binary rules |
| [Docker Sandboxes](https://docs.docker.com/ai/sandboxes/) | boxes beside a per-host network log with an inline rule button | kits and templates |
| [Harbor](https://github.com/harbor-framework/harbor) | a small backend interface; session files as the truth; its [Apple backend](https://github.com/harbor-framework/harbor/blob/main/src/harbor/environments/apple_container.py) | secrets in argv; a second transcript format |
| [OpenEnv](https://github.com/meta-pytorch/OpenEnv) | say what this machine cannot run, and why | environments as servers |
| [agentcage](https://github.com/agentcage/agentcage) | the closest relative: Pi, Apple container, key injection; a 403 the agent can act on | a second VM for egress |
| [Gondolin](https://github.com/earendil-works/gondolin) | from Pi's makers; the opposite split: Pi on the host, tools in a VM | keys that do not limit where a box can go |

## The page

[Preact](https://preactjs.com) and [htm](https://github.com/developit/htm),
vendored in `internal/web/ui/preact.js`. In this version an `<option>` needs an
explicit `value`.
