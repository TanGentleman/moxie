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
- `pi-container/run.sh --model-url http://gateway:8090 check` passes once
  the model serves (section 3); no OpenRouter key is needed. The eval uses the `min` image:
  `pi-container/build.sh min` builds it if missing.

## 1. Install

```sh
$S/model install
```

Runs `uv sync --locked`: oMLX comes from the wheel attached to its GitHub
release, which carries its precompiled Metal kernels (a build from git source
has none without Xcode's Metal toolchain). When `pyproject.toml` changed a pin
since `uv.lock` was written, `install` first runs `uv lock` once; commit the
new `uv.lock`. Then it shows the `hf download` command and asks before running it. The weights repo is public;
`HF_TOKEN` or an existing `hf auth login` token only raises rate limits.
Serving never contacts Hugging Face.

An earlier install of this spike upgrades in place: stop its `serve`, then
run `install` again. The weights stay; `uv sync` replaces the venv's packages.

## 1b. A new Mac with an oMLX model already downloaded

For a Mac that already holds an MLX model's weights, e.g. a Qwen 4 model
downloaded with oMLX (its own default folder is `~/.omlx/models/<name>/`), and
that should serve it instead of Inkling 2 Mini. Run from the repo root:

```sh
S=spikes/local-model
H=${LOCAL_MODEL_HOME:-$HOME/.local/share/local-model}
NAME=qwen4                        # lowercase letters, digits, . _ -; the file and folder name
SRC=~/.omlx/models/<folder>       # where the weights are now: config.json, *.safetensors, tokenizer files
```

1. **Setup.** The root README's [Setup](../../README.md#setup): Apple
   `container` (`container system start`) and uv. Then `pi-container/build.sh min`
   for the eval image.

2. **Model file** `$S/models/$NAME.json`. `weights` names the Hugging Face repo
   and commit the folder came from; `install` and `status` compare the commit
   with the folder's `.complete` (step 4), and nothing downloads while they match.
   `trust_remote_code: true` lets oMLX run the model's own `tokenization_*.py`
   or `modeling_*.py`; only set it for a repo you trust.

   ```json
   {"v": 1, "backend": "omlx", "default": true, "context": 65536, "requests": 1,
    "weights": {"repo": "ORG/NAME", "revision": "<40-hex commit>"},
    "model_settings": {"trust_remote_code": true,
                       "temperature": 0.7, "top_p": 0.8, "top_k": 20, "max_tokens": 32768},
    "server_args": ["--paged-ssd-cache-max-size", "16GB", "--memory-guard", "aggressive"]}
   ```

   Take the sampling values from the model's `generation_config.json` (in
   `$SRC`), and size `context` and `requests` for this Mac
   ([README: Sizes](README.md#sizes)). The commit: the `snapshots/<commit>`
   folder name if the weights came through the Hugging Face cache, else the
   repo's current one, if you downloaded it recently:

   ```sh
   curl -s https://huggingface.co/api/models/ORG/NAME | jq -r .sha
   ```

3. **Make it the default.** Exactly one model file may say `"default": true`.
   On this Mac, set `"default": false` in `$S/models/inkling-2-mini.json` (a
   local edit; don't commit it). Or leave both files alone and
   `export LOCAL_MODEL=$NAME` in the shell profile, so every command uses it.
   `$S/model status` names the model it picked.

4. **Install, then put the weights in place.** `install` makes the venv. The
   first run on a new `pyproject.toml` pin resolves `uv.lock` (network).
   When it asks to download the weights, answer `n`:

   ```sh
   $S/model install                 # answer n to the download
   mkdir -p "$H/models/$NAME"
   cp -R "$SRC/." "$H/models/$NAME/"     # or mv, to keep one copy
   jq -r .weights.revision "$S/models/$NAME.json" > "$H/models/$NAME/.complete"
   $S/model install                 # says "already at <commit>"
   ```

   `serve` reads only `$H/models/`; oMLX never sees `~/.omlx`.

5. **Check the Metal kernels** came with the wheel (every line `True`):

   ```sh
   "$H/venv/bin/python" -c 'from omlx.custom_kernels import native_kernel_status as s; [print(k, v["available"]) for k, v in s().items()]'
   ```

6. **Serve, check, use** (sections 2 and 3). `serve` refuses a `model_settings`
   key oMLX does not know, so a typo in `trust_remote_code` stops it at start.
   On a Mac bigger than the file's sizes, set them in the shell that runs
   `serve` and tell Pi the same context:

   ```sh
   $S/model serve --containers      # own tab; "ready after Ns"
   $S/model check
   PI_MODEL_CONTEXT=65536 pi-container/run.sh --egress offline --model-url http://gateway:8090 check
   ```

If `serve` says the backend could not load the model, it prints oMLX's
warnings; `$H/omlx/logs/server.log` has the rest. A model architecture newer
than the pinned oMLX release needs a newer release. In `pyproject.toml`,
change the version, the wheel URL, and the four git dependencies (from the
new wheel's `Requires-Dist`) together, then run `install` again.

## 2. Serve

Give the model its own terminal tab. That process owns the model: while it
runs, the model is in memory; when it stops, it is not.

```sh
$S/model serve --containers   # prints "ready after Ns ..." once loaded; Ctrl-C unloads
```

Each start writes oMLX's `settings.json` and `model_settings.json` fresh in
`$LOCAL_MODEL_HOME/omlx`, from `models/<name>.json`, and pins the model, so
oMLX loads it before `serve` prints "ready". oMLX runs with `--headless` (no
web UI) and `--no-hf-cache` (it sees only `$LOCAL_MODEL_HOME/models`), with
HOME and TMPDIR inside `omlx/`. It logs to `omlx/logs/server.log` (`status`
shows it as `server_log`); `logs/backend.log` has its console output.
While it serves, `caffeinate -i` keeps the Mac from idle sleep (the display
may still sleep); a closed lid on battery still sleeps.

Ctrl-C, closing the tab, or `kill` stops the backend and returns only after it
has exited (KILL after 60 s). Without `--containers` it listens only on
`127.0.0.1:8090`. With it, also on the container network's host address (not
your LAN); macOS adds that address only while a container runs, so the
gateway waits for it. If macOS asks whether Python may accept incoming
connections, allow it. A second `serve` refuses while anything answers on
8090 or 8091.

```sh
$S/model status          # from another tab; model_url line has the run.sh command to use
$S/model status --json   # {"v": 1, "state", "model", "backend", "url", "model_url", ...}
```

`status` asks the gateway's `/health`; it keeps no pid files. `state` is `up`,
`loading`, `failed` (oMLX could not load the model; `serve` then stops and
shows oMLX's errors) or `down`. `model_url` is `http://gateway:8090` when the
gateway also answers on the container network, else null.

## 3. Check and use Pi

```sh
$S/model check                                                     # host -> gateway -> model
pi-container/run.sh --egress offline --model-url http://gateway:8090 check
pi-container/run.sh --egress offline --model-url http://gateway:8090 pi -p "list the files here"
```

Pi still asks for its configured model name; the gateway answers with the
served model. With a `--model-url`, run.sh tells Pi the model's context is
`PI_MODEL_CONTEXT` (65536 unless set), so Pi compacts before the backend
refuses; `check` fails when the gateway takes fewer tokens than that. For a shortcut, use the `opic` alias in
[docs/playbooks.md](../../docs/playbooks.md). Without `--egress offline`, Pi
also reaches GitHub, and the env file still needs no OpenRouter key
([playbook 4](../../docs/playbooks.md#4-github-with-a-local-model-no-cloud-key)).

## 4. Evals

```sh
$S/eval.sh                        # every task in $S/evals/, one at a time
$S/eval.sh $S/evals/fix-add.json
```

Needs `model serve --containers` running. Each task runs
`pi-container/run.sh --egress offline --model-url http://gateway:8090 --image min --instance eval pi --mode json -p ...`
in a fresh folder, `$LOCAL_MODEL_HOME/evals/<time>-<id>/work`, that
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
{"v": 1, "backend": "omlx", "default": true, "context": 65536, "requests": 1,
 "weights": {"repo": "ORG/NAME", "revision": "<40-hex commit>", "exclude": ["GLOB"]},
 "model_settings": {"temperature": 1.0, "top_k": 20},
 "server_args": ["--paged-ssd-cache-max-size", "16GB"]}
```

- `default`: with more than one model file, the model to serve when
  `LOCAL_MODEL` is unset. Exactly one file sets it to `true`.
- `context` (32768–1048576) and `requests` (1–64): the most prompt tokens the
  backend takes, and how many requests it runs at once. Size both for the
  smallest Mac the file targets, since each running request holds a KV cache
  that grows with its tokens ([README: Sizes](README.md#sizes)). A bigger Mac
  sets `LOCAL_MODEL_CONTEXT` and `LOCAL_MODEL_REQUESTS`. Leaving either out
  uses oMLX's default: no limit below the model's own, and 8 at once. The
  gateway reports `context` as `context_length` in `/v1/models`. Pi's
  `PI_MODEL_CONTEXT` must not exceed it.
- `backend`: `omlx` (Apple silicon). Another backend (llama.cpp, vLLM) is
  another class in `config.py`'s `BACKENDS`.
- `model_settings`: the model's entry in oMLX's `model_settings.json`
  (`temperature`, `top_p`, `top_k`, `max_tokens`, `chat_template_kwargs`,
  `mtp_enabled`, ...). `serve` refuses a key oMLX does not know or a value it
  would refuse. The CLI sets `is_pinned`, `is_default` and, from `context`,
  `max_context_window`; `model_alias` is refused, since oMLX names the model by its
  folder, `models/<name>/`, and the gateway asks for `<name>` whatever model
  Pi asked for.
- `server_args` go to `omlx serve` as they are (`omlx serve --help`), after the
  flags the CLI owns (`--model-dir`, `--base-path`, `--host`, `--port`,
  `--api-key`, `--hf-cache`, `--no-hf-cache`, `--headless`, `--mcp-config`,
  and, from `requests`, `--max-concurrent-requests`).
- Edit either here, then restart `serve`; oMLX keeps no settings from an
  earlier start.
- oMLX parses the model's markup itself (tool calls, reasoning), so the
  gateway passes replies through.

To add a model, copy a model file to `models/<name>.json`. Set `weights.repo`
to an MLX repo on Hugging Face and `weights.revision` to its commit. Set the
model's own sampling settings from its `generation_config.json`. The model
needs no edits outside `models/`:

```sh
LOCAL_MODEL=<name> model install
LOCAL_MODEL=<name> model serve --containers
```

Use the same `LOCAL_MODEL` for every command, or none for the default model.
One model runs at a time on port 8090. Pi's `--model-url` does not change,
since the gateway asks the backend for `<name>` whatever model Pi names.
`install` downloads its weights to `models/<name>/`.

Environment: `LOCAL_MODEL` (the model; default the only one in `models/`, else
the one with `"default": true`),
`LOCAL_MODEL_HOME` (default `~/.local/share/local-model`),
`LOCAL_MODEL_CONTEXT` and `LOCAL_MODEL_REQUESTS` (this Mac's sizes, over the
model file's), `LOCAL_MODEL_PORT` (gateway, 8090), `LOCAL_MODEL_BACKEND_PORT` (loopback, 8091).
Pi's `--model-url` must use the same port as `LOCAL_MODEL_PORT`.

## 6. Uninstall

```sh
$S/model uninstall               # --keep-model keeps the weights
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
- oMLX listens on loopback only (`127.0.0.1:8091`), without its web UI, and
  requires an API key that `serve` makes for each start and hands to oMLX and
  the gateway in their environment, never argv. (Without a key, any local
  process could set one and lock the gateway out.) oMLX saves the key in
  `omlx/settings.json`; `omlx/` is mode 700.
- Offline, `pi-proxy` sends a placeholder key; the gateway reads and logs no key.
- Request logs hold timings and token counts, not prompts or replies.
