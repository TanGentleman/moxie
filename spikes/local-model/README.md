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
spikes/local-model/eval.sh [TASK.json ...]       # small tasks for Pi, checked on the host
```

`--containers` also listens on the Apple container network's host address,
so Pi can use it: `pi-container/run.sh --model-url http://gateway:8090` (GitHub
and the local model, no OpenRouter key needed), or add `--egress offline` for
the local model alone.
Another model is another `models/<name>.json`; run any command with
`LOCAL_MODEL=<name>` to use it, one model at a time.
Guide: [GUIDE.md](GUIDE.md).

Needs [uv](https://docs.astral.sh/uv/) (`curl -LsSf https://astral.sh/uv/install.sh | sh`);
`jq` ships with macOS 26. uv installs Python 3.12 itself. Everything goes in
`~/.local/share/local-model` (`LOCAL_MODEL_HOME`): Python, uv cache, venv,
Hugging Face cache, weights (`models/<name>/`), logs, evals, and the backend's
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
| Runtime | [oMLX](https://github.com/jundot/omlx) v0.8.6rc1, a git dependency pinned to its commit in `uv.lock` | Loads Inkling 2 and parses its markup into `tool_calls` and `reasoning_content` itself, streaming or not; continuous batching and a paged KV cache on disk. A pre-release, not on PyPI; built without its optional custom kernels, so no Xcode is needed. |
| Weights | [mlx-community/Inkling-2-Mini-4bit](https://huggingface.co/mlx-community/Inkling-2-Mini-4bit), pinned revision | 17.3 GB vs 20.2 GB for the official checkpoint. |
| `model_settings` | temperature 1.0, top-p 0.95, top-k 20, max 32768 tokens | The model's `generation_config`. `serve` also pins the model, so oMLX loads it at start rather than on the first request. |
| `server_args` | 2 requests at once; KV cache on disk capped at 16 GB; memory guard `aggressive` | Two Pi VMs at once (oMLX's default is 8). Its default cache cap is sized from the free disk. On a 32 GB Mac with a browser open, the default guard (`balanced`) leaves about 16.5 GB, below the 16.9 GB of weights. |

If the backend fails to load the weights on a 32 GB Mac, macOS's GPU memory
limit is too low: `sudo sysctl iogpu.wired_limit_mb=28672` raises it until reboot.
oMLX's memory guard can also refuse a load or a long prompt. `aggressive`
keeps 1.5 GB of RAM free and can compress half of other apps' active memory.
If it still refuses, close apps, or set the flag to `off` in `models/inkling-2-mini.json`.
`$LOCAL_MODEL_HOME/omlx/logs/server.log` says why.
