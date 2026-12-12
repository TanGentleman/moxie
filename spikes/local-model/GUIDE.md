# Guide: a local model for Pi in a container

```
Pi VM -> pi-proxy (--egress offline) -> gateway:8090 gateway.py -> 127.0.0.1:8091 backend (omlx serve)
```

With `--egress offline`, `pi-proxy` sends model calls only to `--model-url`,
refuses GitHub and openrouter.ai, and Pi gets no GitHub token. `gateway` is
the Mac's address on the container network (e.g. 192.168.64.1); `run.sh`
resolves it. Run everything from the repo root, with `S=spikes/local-model`.

## 0. Once

- [uv](https://docs.astral.sh/uv/) (`curl -LsSf https://astral.sh/uv/install.sh | sh`) and Apple
  `container` (`container system start`); see the [root README's Setup](../../README.md#setup).
- `pi-container/run.sh check` passes. The eval uses the `min` image:
  `pi-container/build.sh min` builds it if missing.

### Migrate weights from the old `inkling-2-mini` spike (no 17 GB download)

```sh
mkdir -p ~/.local/share/local-model/models
mv ~/.local/share/inkling-2-mini/model ~/.local/share/local-model/models/inkling-2-mini
rm -rf ~/.local/share/inkling-2-mini   # the old venv, caches and logs
```

The folder keeps its `.complete` file (the pinned revision), so `install`
sees the weights and skips the download.

## 1. Install

```sh
$S/model install
```

Runs `uv sync` (oMLX and its dependencies, about 1.3 GB; oMLX itself is built
from its git tag, which needs `git` from the Command Line Tools), then shows the
`hf download` command and asks before running it. The weights repo is public;
`HF_TOKEN` or an existing `hf auth login` token only raises rate limits.
Serving never contacts Hugging Face.

An install from an earlier version of this spike upgrades in place: run
`install` again (the weights stay; `uv sync` swaps the venv's packages).

## 2. Serve

Give the model its own terminal tab. That process owns the model: while it
runs, the model is in memory; when it stops, it is not.

```sh
$S/model serve --containers   # prints "ready after Ns ..." once loaded; Ctrl-C unloads
```

`serve` writes oMLX's `settings.json` and `model_settings.json` fresh under
`$LOCAL_MODEL_HOME/omlx` each time, from `models/<name>.json`, and pins the
model, so oMLX loads it at start and its `/health` answers 503 until then.
oMLX also logs to `omlx/logs/server.log`; `logs/backend.log` has its console.
It runs with `--headless` (no web admin UI) and `--no-hf-cache` (it sees only
`$LOCAL_MODEL_HOME/models`), with HOME and TMPDIR inside `omlx/`.

Ctrl-C, closing the tab, or `kill` stops the backend and returns only after it
has exited (KILL after 60 s). Without `--containers` it listens only on
`127.0.0.1:8090`. With it, also on the container network's host address (not
your LAN); macOS adds that address only while a container runs, so the
gateway waits for it. If macOS asks whether Python may accept incoming
connections, allow it. A second `serve` refuses while one answers on 8090.

```sh
$S/model status          # from another tab; model_url line has the run.sh command to use
$S/model status --json   # {"v": 1, "state", "model", "backend", "url", "model_url", ...}
```

`status` asks the gateway's `/health`; it keeps no pid files. `state` is `up`,
`loading`, `failed` (the backend runs but could not load the model; `serve`
then stops and shows its errors) or `down`. `model_url` is `http://gateway:8090` when the gateway also
answers on the container network, else null.

## 3. Check and use Pi

```sh
$S/model check                                                     # host -> gateway -> model
pi-container/run.sh --egress offline --model-url http://gateway:8090 check
pi-container/run.sh --egress offline --model-url http://gateway:8090 pi -p "list the files here"
```

Pi still asks for its configured model name; the gateway answers with the
served model. For a shortcut, use the `opic` alias in
[docs/playbooks.md](../../docs/playbooks.md).

## 4. Evals

```sh
$S/eval.sh                        # every task in $S/evals/, one at a time
$S/eval.sh $S/evals/fix-add.json
```

Needs `model serve --containers` running. Each task runs
`pi-container/run.sh --egress offline --model-url http://gateway:8090 --image min --instance eval pi --mode json -p ...`
in a fresh folder, `~/.local/share/local-model/evals/<time>-<id>/work`, that
holds only the task's files; then `eval.py` checks the files Pi left. It never
runs anything Pi wrote. Each run folder has `pi.jsonl`, `pi.log` and
`result.json`; `requests` there are the gateway log lines with Pi's session id.
Exit status 0 means every task passed.

Task files and `result.json` carry `"v": 1`. `eval.py` refuses unknown keys,
other versions, and paths that are absolute or contain `..`, and reads no file
through a symlink. Checks: `file_equals` (ignores surrounding whitespace),
`file_contains`, `file_matches` (regex, multiline), `file_unchanged`.

## 5. Models

`models/<name>.json` says what to serve; `config.py` refuses anything else:

```json
{"v": 1, "backend": "omlx",
 "weights": {"repo": "ORG/NAME", "revision": "<40-hex commit>", "exclude": ["GLOB"]},
 "model_settings": {"temperature": 1.0, "top_k": 20},
 "server_args": ["--max-concurrent-requests", "2"]}
```

- `backend`: `omlx` (Apple silicon). Another backend (llama.cpp, vLLM) is
  another class in `config.py`'s `BACKENDS`.
- `model_settings`: the model's entry in oMLX's `model_settings.json`
  (sampling: `temperature`, `top_p`, `top_k`, `max_tokens`; also
  `max_context_window`, `chat_template_kwargs`, `mtp_enabled`, ...). `serve`
  refuses a key oMLX does not know or a value it would refuse, and sets
  `is_pinned` and `is_default` itself; `model_alias` is refused (the gateway
  asks for the folder name).
- `server_args` go to `omlx serve` as they are (`omlx serve --help`), after the
  flags the CLI owns (`--model-dir`, `--base-path`, `--host`, `--port`,
  `--api-key`, `--hf-cache`, `--no-hf-cache`, `--headless`, `--mcp-config`).
- Edit either here, then restart `serve`; oMLX keeps nothing from an earlier
  start.
- oMLX parses the model's markup itself (tool calls, reasoning), so the
  gateway passes replies through. It names a model by its folder under
  `models/`, so the gateway asks for `<name>` whatever model Pi asked for.

With more than one model file, pick one with `LOCAL_MODEL=<name>` (the same
for every command). `install` downloads its weights to `models/<name>/`.

Environment: `LOCAL_MODEL` (the model; default the only one in `models/`),
`LOCAL_MODEL_HOME` (default `~/.local/share/local-model`),
`LOCAL_MODEL_PORT` (gateway, 8090), `LOCAL_MODEL_BACKEND_PORT` (loopback, 8091).
Pi's `--model-url` must use the same port as `LOCAL_MODEL_PORT`.

## 6. Uninstall

```sh
$S/model uninstall               # stops the server; --keep-model keeps the weights
```

It deletes only what `install` and `serve` made (venv, Python, caches, logs,
evals, oMLX's state in `omlx/`, models) and refuses a folder without its
`.local-model-spike` marker, or while the gateway or the backend answers.
Nothing is written outside `$LOCAL_MODEL_HOME` except macOS's own Metal
shader cache: oMLX's `~/.omlx` and temp files go to the HOME and TMPDIR that
`serve` gives it inside `omlx/`.

## Security notes

- The gateway listens on loopback and, with `--containers`, the container
  network's host address, not your LAN. It serves only the model.
- oMLX listens on loopback only (`127.0.0.1:8091`), without its web UI. With no
  API key on a loopback bind, its inference API is open to local processes;
  its admin API still needs a login.
- Offline, `pi-proxy` sends a placeholder key; the gateway reads and logs no key.
- Request logs hold timings and token counts, not prompts or replies.
