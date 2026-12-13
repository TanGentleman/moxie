# Local model server (spike)

Serves a local model on an Apple silicon Mac as an OpenAI-compatible endpoint,
`http://127.0.0.1:8090/v1` (plus `/health`), for Pi in a container with no
internet. The first model is Inkling 2 Mini (17.3 GB of weights, 32 GB+ Mac).

```sh
spikes/local-model/model install                 # uv sync, then asks before downloading the weights
spikes/local-model/model serve [--containers]    # in its own tab; Ctrl-C or closing the tab unloads the model
spikes/local-model/model status [--json]         # state, model, backend, url, model_url
spikes/local-model/model check                   # one tool call and one stream through the gateway
spikes/local-model/model uninstall [--keep-model]
spikes/local-model/eval.sh [--instance NAME] [TASK.json ...]   # small tasks for Pi, checked on the host
```

`--containers` also listens on the Apple container network's host address,
so Pi can use it: `pi-container/run.sh --model-url http://gateway:8090` (GitHub
and the local model, no OpenRouter key needed), or add `--egress offline` for
the local model alone.
Another model is another `models/<name>.json`; run any command with
`LOCAL_MODEL=<name>` to use it, one model at a time.
Guide: [GUIDE.md](GUIDE.md); to add a model, or to use weights that are
already on the Mac, see [section 5](GUIDE.md#5-add-another-model).

Needs [uv](https://docs.astral.sh/uv/) 0.10.4 or later (`curl -LsSf https://astral.sh/uv/install.sh | sh`;
`model install` refuses an older uv, per `required-version` in `pyproject.toml`);
`jq` ships with macOS 26. uv installs Python 3.12 itself. Everything goes in
`~/.local/share/local-model` (`LOCAL_MODEL_HOME`): Python, uv cache, venv,
Hugging Face cache, weights (`models/<name>/`), logs, evals, `serve`'s pid file
(`run/serve.pids`), and the backend's
state (`omlx/`: settings, logs, KV cache, and its HOME and TMPDIR), so
`uninstall` removes all of it.

## Layout

| File | What |
|---|---|
| `model` | the CLI; `lib.sh` holds paths and ports |
| `models/<name>.json` | what to serve: backend, pinned weights, the model's sampling settings, backend flags; `"default": true` marks the model served without `LOCAL_MODEL` |
| `config.py` | reads and checks those files; one class per backend (`omlx` only, for now) |
| `gateway.py` | OpenAI-compatible front on port 8090; logs one line per request, never prompt or reply text |
| `eval.py`, `eval.sh`, `evals/` | offline evals through `pi-container/run.sh --image min` |

## Choices for Inkling 2 Mini

| | Choice | Why |
|---|---|---|
| Runtime | [oMLX](https://github.com/jundot/omlx) v0.8.6rc1, the cp312 wheel from its GitHub release, pinned by hash in `uv.lock` | Loads Inkling 2 and parses its markup into `tool_calls` and `reasoning_content` itself, streaming or not; continuous batching and a paged KV cache on disk. A pre-release, not on PyPI. The release wheel carries oMLX's precompiled Metal kernels, which a git build lacks without Xcode. Its four git dependencies (`mlx-lm`, `mlx-embeddings`, `mlx-vlm`, `mlx-audio`) are repeated in `pyproject.toml`, since uv takes a git dependency only from the project. |
| Grammar | `omlx[grammar]`: `xgrammar` 0.2.9, `apache-tvm-ffi` 0.1.11 | For structured output and the tokenizers that need it; the wheel pins the pair because later tvm-ffi releases crash xgrammar at import on macOS arm64. Pulls in torch. |
| Weights | [mlx-community/Inkling-2-Mini-4bit](https://huggingface.co/mlx-community/Inkling-2-Mini-4bit), pinned revision | 17.3 GB vs 20.2 GB for the official checkpoint. |
| `model_settings` | temperature 1.0, top-p 0.95, top-k 20, max 32768 tokens | The model's `generation_config`. `serve` also pins the model, so oMLX loads it at start rather than on the first request. |
| `context`, `requests` | 65536 tokens, 1 request at a time | Sized for a 32 GB Mac; see [Sizes](#sizes). |
| `server_args` | KV cache on disk capped at 16 GB; memory guard `aggressive` | oMLX's default cache cap is sized from the free disk. On a 32 GB Mac with a browser open, the default guard (`balanced`) leaves about 16.5 GB, below the 16.9 GB of weights. |

## Sizes

`context` is the most prompt tokens oMLX takes (its `max_context_window`):
past it, oMLX answers "Prompt is too long", which makes Pi compact. `requests`
is how many requests it runs at once (`--max-concurrent-requests`); more wait
in its queue. Each running request holds its own KV cache in memory beside
the weights. Inkling 2 Mini keeps a full KV cache in 8 of the layer visits of
each token: 4 full-attention layers, 2 of them run 3 times by the loop. That
comes to about 32 KB per token, or 2 GB for 65536 tokens.

On a 32 GB Mac, the `aggressive` guard leaves about 4.4 GB beside the weights.
That is enough for one request at 65536 tokens; two would reach the limit, so
the second waits in the queue. A bigger Mac sets its own sizes in
`~/.pic/machine.env` (`$PIC_HOME`), which `pi-container/run.sh` reads too, so
Pi is told the same context. It must be yours and not writable by group or
others (`chmod go-w`)
([machine file](../../pi-container/docs/configuration.md#machine-file)):

```sh
# pic machine v1, 128 GB Mac
LOCAL_MODEL_CONTEXT=262144
LOCAL_MODEL_REQUESTS=2
```

A value in the shell wins over the file's. `model status` shows both values
and the `machine.env` lines for Pi.
`LOCAL_MODEL_SERVER_ARGS` (shell or `machine.env`) adds this Mac's flags for
the backend after the model file's `server_args`; the last value of a flag
wins, so `LOCAL_MODEL_SERVER_ARGS=--memory-guard balanced` replaces
`aggressive` on a Mac with memory to spare. It is split on whitespace and takes
no quotes, and the flags the CLI sets are refused. `model status` shows both.
`pi-container/run.sh check` fails when Pi's context is larger than the
gateway's. These sizes are estimates from the model's config. To see real use,
read the token counts in `logs/requests.jsonl`, and look for "memory guard" in
`server_log`. If the guard still refuses a prompt, the gateway reports it as
too long, so Pi compacts rather than stops.

`serve` keeps the Mac from idle sleep while it runs (`caffeinate -i`); a
closed laptop lid still sleeps. The gateway forwards oMLX's keepalives while
a prompt is read, so a long prefill is not cut by `pi-proxy`'s 10-minute idle
timeout.

oMLX's memory guard can refuse a load or a long prompt. `aggressive` keeps
1.5 GB of RAM free and can compress half of other apps' active memory. If it
still refuses, close apps or lower `LOCAL_MODEL_CONTEXT`. Do not set the guard
to `off` for an unattended run: macOS can then kill the backend. For the load
errors and their fixes, see [GUIDE section 6](GUIDE.md#6-if-the-model-does-not-load).
