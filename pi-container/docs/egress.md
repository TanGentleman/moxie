# Egress mode

`--allow-egress` runs Pi, or a trailing command, on the container's default
network: no egress lock, no proxy, any host and protocol, including the Mac's
services and Tailscale's resolver
([network boundary](../../README.md#network-boundary)). Use it when the
proxy's allowlist is too narrow, such as for package downloads.

```bash
pic --allow-egress
pic --allow-egress --clone owner/repo
pic --allow-egress sh -c 'curl -fsS https://example.com | head'
```

With no proxy to add it, the provider's real key is in the VM's environment.
Pi, and anything Pi runs, can read it and send it and the agent volume
anywhere. Use only repos you trust and a key whose loss you can accept.

It mounts the same agent volume, settings and project as normal mode, so
sessions carry over. It needs a provider `model_url` and egress `standard`,
and refuses `check`, `proxy`, `proxy-stop` and `--manual`.
