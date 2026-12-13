# Guide: a local model for Pi in a container

```
Pi VM -> pi-proxy -> gateway:8090 (gateway.py) -> 127.0.0.1:8091 (omlx serve)
```

Run every command from the repo root:

```sh
S=spikes/local-model
H=${LOCAL_MODEL_HOME:-$HOME/.local/share/local-model}
```

## 1. Set up the Mac once

1. Do the root README's [Setup](../../README.md#setup): Apple `container`
   (`container system start`), `jq`, and [uv](https://docs.astral.sh/uv/).
2. Build the image that Pi runs in. `min` has no `gh`, so Pi gets no GitHub
   token, even if the env file has one:

   ```sh
   pi-container/build.sh min
   ```

## 2. Install

```sh
$S/model install
```

`install` makes the Python env from `uv.lock` (oMLX's release wheel, pinned by
hash). Then it shows the `hf download` command for the weights and asks before
it runs it. The weights repo is public; a Hugging Face token only raises rate
limits. Run `install` again to upgrade. It keeps the weights.

If `pyproject.toml` no longer matches `uv.lock`, `install` runs `uv lock` once
first. Commit the new `uv.lock`. If `uv lock --check` fails for another
reason, such as no network, `install` stops and shows uv's output.

`install` first compares `uv --version` with `required-version` in
`pyproject.toml`. If uv is older, it stops. Update uv with `uv self update`
if uv came from its installer, else with the tool that installed it.

## 3. Serve

Give the model its own terminal tab:

```sh
$S/model serve --containers    # "ready after Ns"; Ctrl-C unloads the model
```

`--containers` also listens on the container network. macOS adds that address
only when a container starts, so the gateway waits for it. While `serve` runs,
the Mac does not go to idle sleep. `serve` records its processes in
`$H/run/serve.pids`. `install`, `uninstall` and a second `serve` refuse while
they run. A server on port 8090 from another `LOCAL_MODEL_HOME`, or another
program, stops only `serve`, which needs the port; its error says which.

From another tab:

```sh
$S/model status    # state, model, context, and the run.sh command for Pi
$S/model check     # one tool call and one stream through the gateway
```

## 4. Use Pi

```sh
pi-container/run.sh --image min --egress offline --model-url http://gateway:8090 check
pi-container/run.sh --image min --egress offline --model-url http://gateway:8090 pi -p "list the files here"
```

Choose the egress profile:

| Egress | Pi reaches | GitHub token |
|---|---|---|
| `offline` | the local model only | never |
| `standard` (no `--egress`) | the local model, and GitHub through `pi-proxy` (public repos, or a [local mirror](../../docs/playbooks.md)) | none on `min`; nothing is pushed |

No OpenRouter key is necessary with an http `--model-url`. Pi asks for its
usual model name. The gateway always answers with the model it serves.

`check` must pass. It compares Pi's context with the context of the model
server. Pi's context is `PI_MODEL_CONTEXT`, else `LOCAL_MODEL_CONTEXT`, else
65536. If the server takes fewer tokens, `check` fails and gives the value to
set.

To skip the flags, put the route in `~/.pic/machine.env`; every `run.sh`
command on this Mac, and `pic serve` when it starts, then uses it, and a flag
still wins. The file must be yours and not writable by group or others
(`chmod go-w`)
([machine file](../../pi-container/docs/configuration.md#machine-file)):

```sh
printf '# pic machine v1\nPI_IMAGE=min\nPI_EGRESS=offline\nPI_MODEL_URL=http://gateway:8090\n' > ~/.pic/machine.env
pi-container/run.sh check
```

After a Pi upgrade in the image, `check` gives this warning:
`settings lastChangelogVersion=<old> but pi is <new>`. Set
`lastChangelogVersion` in `~/.pic/config/settings.json` to the new version.

## 5. Add another model

Each model is one file, `$S/models/<name>.json`. One model runs at a time.
Choose it with `LOCAL_MODEL=<name>` on every `model` command. Without
`LOCAL_MODEL`, the CLI uses the file with `"default": true`.

1. Make the file from the Inkling file. Set `default` to `false`, the repo and
   its commit, the model's sampling settings, and its context:

   ```sh
   NAME=qwen3-0.6b
   REPO=mlx-community/Qwen3-0.6B-4bit
   REV=$(curl -s https://huggingface.co/api/models/$REPO | jq -r .sha)
   jq --arg repo "$REPO" --arg rev "$REV" '.default = false | .context = 32768
     | .weights = {repo: $repo, revision: $rev}
     | .model_settings = {temperature: 0.6, top_p: 0.95, top_k: 20, max_tokens: 8192}
     | .server_args = []' $S/models/inkling-2-mini.json > $S/models/$NAME.json
   ```

   - The repo must hold MLX weights. oMLX does not load GGUF.
   - Take the sampling settings from the repo's `generation_config.json`, or
     from its model card.
   - `context` must not be more than the model's `max_position_embeddings`
     (`config.json`). The range is 32768 to 1048576.
   - Keep `"--memory-guard", "aggressive"` in `server_args` for a model that
     uses most of the Mac's memory ([README: Sizes](README.md#sizes)).

2. Install and serve it. Stop the server that runs now (Ctrl-C) first:

   ```sh
   LOCAL_MODEL=$NAME $S/model install
   LOCAL_MODEL=$NAME $S/model serve --containers
   ```

3. Tell Pi the same context, then check:

   ```sh
   PI_MODEL_CONTEXT=32768 pi-container/run.sh --image min --model-url http://gateway:8090 check
   ```

To make the new model the default on this Mac, put `LOCAL_MODEL=$NAME` and
its `LOCAL_MODEL_CONTEXT` in `~/.pic/machine.env`; `run.sh` then tells Pi that
context with no `PI_MODEL_CONTEXT`. Or move `"default": true` to its file. Exactly one file
can have `"default": true`; if two files have it, the error names them.

### Weights that are already on the Mac

Do this if the weights are already on disk, for example in `~/.omlx/models/`.
Make the model file (step 1), then put the weights in place before `install`.
`install` then makes only the Python env:

```sh
SRC=~/.omlx/models/<folder>          # config.json, *.safetensors, tokenizer files
mkdir -p "$H/models/$NAME"
cp -R "$SRC/." "$H/models/$NAME/"
jq -r .weights.revision "$S/models/$NAME.json" > "$H/models/$NAME/.complete"
LOCAL_MODEL=$NAME $S/model install   # says "already at <commit>"
```

`weights.revision` must be the commit that the weights came from. A Hugging
Face cache keeps it as the `snapshots/<commit>` folder name. `serve` reads only
`$H/models/`.

Some models run their own code from the repo (`tokenization_*.py`,
`modeling_*.py`). For these models, add `"trust_remote_code": true` to
`model_settings`. Add it only for a repo you trust.

## 6. If the model does not load

`serve` shows oMLX's warnings. `$H/omlx/logs/server.log` has the full log.

- **"does not fit under the dynamic memory ceiling"**: other apps use the
  memory. Close apps, or use `"--memory-guard", "aggressive"` in
  `server_args`.
- **"Metal cap ... is below the oMLX static ceiling"**: this is only a
  warning. To give the GPU more memory until the next restart:
  `sudo sysctl iogpu.wired_limit_mb=28672` (32 GB Mac).
- **An unknown architecture**: the model needs a newer oMLX. In
  `pyproject.toml`, change the version, the wheel URL, and the four git
  dependencies together. Take the dependencies from the new wheel's
  `Requires-Dist`. Then run `install`.

The Metal kernels come with the release wheel. To make sure, run this command.
Each line must show `True`:

```sh
"$H/venv/bin/python" -I -c 'from omlx.custom_kernels import native_kernel_status as s; [print(k, v["available"]) for k, v in s().items()]'
```

## 7. Evals

```sh
$S/eval.sh                        # every task in $S/evals/, one at a time
$S/eval.sh $S/evals/fix-add.json
```

`eval.sh` needs `model serve --containers`. It runs each task with
`run.sh --egress offline --image min` in a new folder,
`$H/evals/<time>-<id>/work`, that holds only the task's files. Then `eval.py`
checks the files that Pi left; it never runs them. Each run folder has
`pi.jsonl`, `pi.log` and `result.json`. Exit status 0 means that every task
passed.

To run evals at the same time, give each its own `--instance` (`run.sh`'s
agent volume; the default is `eval`):

```sh
$S/eval.sh --instance eval-a $S/evals/fix-add.json
$S/eval.sh --instance eval-b $S/evals/sort-names.json   # in another tab
```

Each run has its own folder, and `result.json` counts the requests that carry
its Pi's session id. If Pi exits before it prints a session, the run counts
the requests in its time window that carry no session id. Both evals use the
one server: with `requests` 1, the other eval's request waits in oMLX's queue,
so `seconds` includes that wait and `timeout_s` can run out sooner. Each
instance keeps its own agent volume until
`pi-container/clear.sh nuke agent --instance NAME` removes it.

Task files carry `"v": 1`. Checks: `file_equals` (ignores surrounding
whitespace), `file_contains`, `file_matches` (regex, multiline),
`file_unchanged`. `eval.py` refuses unknown keys, absolute paths, `..`, and
symlinks.

## 8. Model file reference

```json
{"v": 1, "backend": "omlx", "default": true, "context": 65536, "requests": 1,
 "weights": {"repo": "ORG/NAME", "revision": "<40-hex commit>", "exclude": ["GLOB"]},
 "model_settings": {"temperature": 1.0, "top_k": 20},
 "server_args": ["--paged-ssd-cache-max-size", "16GB"]}
```

| Key | Meaning |
|---|---|
| `default` | The model to use without `LOCAL_MODEL`, when `models/` has more than one file. |
| `context` | The most prompt tokens oMLX takes (32768 to 1048576). The gateway shows it as `context_length` in `/v1/models`. |
| `requests` | How many requests run at the same time (1 to 64). Other requests wait in a queue. |
| `weights` | The Hugging Face repo, its commit, and files to skip. |
| `model_settings` | The model's entry in oMLX's `model_settings.json`. `serve` refuses a key that oMLX does not know. |
| `server_args` | Flags for `omlx serve` (`omlx serve --help`). |

The CLI sets these, and refuses them in the file: `--model-dir`,
`--base-path`, `--host`, `--port`, `--api-key`, `--hf-cache`, `--no-hf-cache`,
`--headless`, `--mcp-config`, `--max-concurrent-requests`, `is_pinned`,
`is_default`, `model_alias`, `max_context_window`. `serve` writes oMLX's
settings again at each start, so edit the model file (or
`LOCAL_MODEL_SERVER_ARGS`) and restart `serve`.

Environment variables (`LOCAL_MODEL`, `LOCAL_MODEL_CONTEXT`,
`LOCAL_MODEL_REQUESTS` and `LOCAL_MODEL_SERVER_ARGS` can also go in
`$PIC_HOME/machine.env`, default `~/.pic/machine.env`; the shell wins; the
file must be yours and not writable by group or others, `chmod go-w`):

| Variable | Default | Meaning |
|---|---|---|
| `LOCAL_MODEL` | the `"default": true` file | The model file to use. |
| `LOCAL_MODEL_HOME` | `~/.local/share/local-model` | Everything that `install` and `serve` make. |
| `LOCAL_MODEL_CONTEXT`, `LOCAL_MODEL_REQUESTS` | the model file | This Mac's sizes. |
| `LOCAL_MODEL_SERVER_ARGS` | none | This Mac's flags for `omlx serve`, after the file's `server_args`, so the last value of a flag wins (`--memory-guard balanced`). Split on whitespace; no quotes. The CLI's own flags are refused here too. |
| `LOCAL_MODEL_PORT` | 8090 | The gateway. Pi's `--model-url` must use the same port. |
| `LOCAL_MODEL_BACKEND_PORT` | 8091 | oMLX, on loopback only. |

## 9. Uninstall

```sh
$S/model uninstall               # --keep-model keeps the weights
```

`uninstall` deletes only what `install` and `serve` made. It refuses a folder
without the `.local-model-spike` marker, and it refuses while this folder's
`serve` runs.
Only macOS's own Metal shader cache stays outside `$H`.

## Security notes

- The gateway listens on loopback and, with `--containers`, on the container
  network's host address. It does not listen on your LAN.
- oMLX listens on loopback only, without its web UI. `serve` makes a new API key
  for each start and gives it to oMLX and the gateway in their environment,
  never in argv.
- With an http `--model-url`, `pi-proxy` sends a placeholder key. The gateway
  does not read or log a key.
- The request log (`$H/logs/requests.jsonl`) holds timings and token counts.
  It does not hold prompts or replies.
