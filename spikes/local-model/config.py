#!/usr/bin/env python3
"""Model configs for the local model server. Stdlib only.

models/<name>.json, "v": 1, every key required but "default", "context",
"requests", "exclude", "model_settings" and "server_args":
  {"v": 1, "backend": "omlx", "default": true, "context": 65536, "requests": 1,
   "weights": {"repo": "ORG/NAME", "revision": "<40-hex commit>", "exclude": ["GLOB", ...]},
   "model_settings": {"temperature": 1.0, ...},
   "server_args": ["--flag", "value", ...]}
context is the most prompt tokens the backend takes, and requests how many it
runs at once; size both for the smallest Mac the file targets.
LOCAL_MODEL_CONTEXT and LOCAL_MODEL_REQUESTS override them on a bigger one.
model_settings is the model's entry in the backend's per-model settings;
server_args go to the backend unchanged, after the flags it owns. Both are
written fresh on every start, so this file is the only place to change them,
but for LOCAL_MODEL_SERVER_ARGS: this Mac's backend flags, split on whitespace
and given after server_args, so a flag in both takes this value (argparse keeps
the last).
LOCAL_MODEL=<name> picks the model; without it, the only model in models/, else
the one with "default": true.

  config.py show       the selected model as one JSON object
  config.py exec PORT  replace this process with the backend on 127.0.0.1:PORT

Paths come from $LOCAL_MODEL_HOME (set by lib.sh)."""
import json
import os
import re
import sys

V = 1
CONTEXT = (32768, 1048576)  # Pi compacts 16384 tokens below its window and keeps 20000
REQUESTS = (1, 64)
NAME = re.compile(r"^[a-z0-9][a-z0-9._-]{0,63}$")
REPO = re.compile(r"^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$")
REVISION = re.compile(r"^[0-9a-f]{40}$")


class ConfigError(ValueError):
    pass


def write_json(path, obj):
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(obj, f, indent=2)
        f.write("\n")
    os.replace(tmp, path)


class Omlx:
    """`omlx serve` from the uv env (pyproject.toml). It discovers every model
    folder under --model-dir and names each by its folder, which is the name
    the gateway asks for. Its state (settings, logs, KV cache) lives under
    --base-path, and so do HOME and TMPDIR: oMLX writes ~/.omlx/bin and reads
    ~/.omlx/cluster whatever --base-path says, and MLX keeps compiled kernels
    in the temp folder, so uninstall finds all of it in one place."""
    platform = "Darwin/arm64"
    owned = ("--model-dir", "--base-path", "--host", "--port", "--api-key",
             "--hf-cache", "--no-hf-cache", "--headless", "--mcp-config",
             "--max-concurrent-requests")
    # The CLI sets is_pinned and is_default: oMLX loads a pinned model at
    # start, and its /health answers 503 until it has. An alias would rename
    # the model the gateway asks for.
    owned_settings = ("is_pinned", "is_default", "model_alias", "max_context_window")

    @staticmethod
    def base(home):
        return os.path.join(home, "omlx")

    @classmethod
    def server_log(cls, home):
        return os.path.join(cls.base(home), "logs", "server.log")

    @staticmethod
    def check_settings(model_settings):
        """oMLX ignores a key it does not know, and drops the model's whole
        entry, pin included, when it refuses a value, saying so only in its
        log; refuse both here instead."""
        try:
            from omlx.model_settings import ModelSettings
        except ImportError:  # not the venv's Python; nothing to check against
            return
        import dataclasses
        unknown = sorted(set(model_settings) - {f.name for f in dataclasses.fields(ModelSettings)})
        if unknown:
            raise ConfigError(f"model_settings: unknown keys {unknown}")
        try:
            ModelSettings(**model_settings)
        except (TypeError, ValueError) as e:
            raise ConfigError(f"model_settings: {e}")

    @classmethod
    def env(cls, home, environ):
        """The backend's environment. None of the user's OMLX_* variables,
        which override its settings (OMLX_SSD_CACHE_DIR would move its cache
        out of reach of uninstall). The API key serve makes for each start,
        which the gateway sends: without one, oMLX lets any local process set
        its key over loopback, locking the gateway out."""
        base = cls.base(home)
        env = {k: v for k, v in environ.items() if not k.startswith("OMLX_") and k != "LOCAL_MODEL_BACKEND_KEY"}
        if environ.get("LOCAL_MODEL_BACKEND_KEY"):
            env["OMLX_API_KEY"] = environ["LOCAL_MODEL_BACKEND_KEY"]
        return {**env, "HOME": os.path.join(base, "home"), "TMPDIR": os.path.join(base, "tmp"), "HF_HUB_OFFLINE": "1"}

    @classmethod
    def prepare(cls, home, name, model_settings, context):
        """Fresh settings files, so nothing from an earlier start carries over
        (oMLX saves its command-line flags into settings.json). A prompt over
        max_context_window gets "Prompt is too long: N tokens > M maximum
        context length", an error Pi compacts on."""
        base = cls.base(home)
        for d in ("home", "tmp"):
            os.makedirs(os.path.join(base, d), exist_ok=True)
        os.chmod(base, 0o700)  # oMLX saves the API key into settings.json
        # server_aliases set: oMLX skips its reverse-DNS lookup of this host.
        write_json(os.path.join(base, "settings.json"), {
            "version": "1.0", "server": {"server_aliases": ["127.0.0.1", "localhost"]}})
        write_json(os.path.join(base, "model_settings.json"), {
            "version": 3,
            "models": {name: {**model_settings, **({"max_context_window": context} if context else {}),
                              "is_pinned": True, "is_default": True}}})

    @classmethod
    def argv(cls, venv, home, port, server_args, requests):
        # Requests past the limit wait in oMLX's queue; they are not refused.
        limit = ["--max-concurrent-requests", str(requests)] if requests else []
        return [os.path.join(venv, "bin", "omlx"), "serve",
                "--model-dir", os.path.join(home, "models"), "--base-path", cls.base(home),
                "--host", "127.0.0.1", "--port", str(port), "--no-hf-cache", "--headless",
                *limit, *server_args]


# A new backend (llama.cpp, vLLM) is another class with the same attributes.
BACKENDS = {"omlx": Omlx}


def read_json(path):
    try:
        with open(path) as f:
            return json.load(f)
    except json.JSONDecodeError as e:
        raise ConfigError(f"{path}: {e}")
    except OSError as e:
        raise ConfigError(f"{path}: {e.strerror}")


def exact_keys(obj, required, optional, where):
    if not isinstance(obj, dict):
        raise ConfigError(f"{where}: not an object")
    extra, missing = set(obj) - required - optional, required - set(obj)
    if extra or missing:
        raise ConfigError(f"{where}: unknown keys {sorted(extra)}, missing {sorted(missing)}")


def count(value, bounds, where):
    """value as an int within bounds; bool is not a count."""
    lo, hi = bounds
    if isinstance(value, str) and value.isdigit():
        value = int(value)
    if isinstance(value, bool) or not isinstance(value, int) or not lo <= value <= hi:
        raise ConfigError(f"{where} must be a whole number from {lo} to {hi}, got {value!r}")
    return value


def refuse_owned(args, owned, where):
    for a in args:
        flag = a.split("=", 1)[0]
        # argparse also takes an unambiguous prefix (--base for --base-path).
        if flag.startswith("--") and len(flag) > 2 and any(o.startswith(flag) for o in owned):
            raise ConfigError(f"{where} must not set {flag}; the CLI sets {', '.join(owned)}")


def extra_args(value, owned):
    """LOCAL_MODEL_SERVER_ARGS as a list. machine.env has no quoting, so
    neither does this: a quote would reach the backend as part of a flag."""
    if any(q in value for q in "\"'"):
        raise ConfigError("LOCAL_MODEL_SERVER_ARGS is split on whitespace and takes no quotes")
    args = value.split()
    refuse_owned(args, owned, "LOCAL_MODEL_SERVER_ARGS")
    return args


def load_model(path):
    m = read_json(path)
    exact_keys(m, {"v", "backend", "weights"}, {"default", "context", "requests", "model_settings", "server_args"}, path)
    if m["v"] != V:
        raise ConfigError(f"{path}: v must be {V}, got {m['v']!r}")
    if not isinstance(m.setdefault("default", False), bool):
        raise ConfigError(f"{path}: default must be true or false")
    if m["backend"] not in BACKENDS:
        raise ConfigError(f"{path}: backend must be one of {sorted(BACKENDS)}")
    for key, bounds in (("context", CONTEXT), ("requests", REQUESTS)):
        if m.setdefault(key, None) is not None:
            if isinstance(m[key], str):  # only the environment gives a string
                raise ConfigError(f"{path}: {key} must be a number")
            m[key] = count(m[key], bounds, f"{path}: {key}")
    b = BACKENDS[m["backend"]]
    w = m["weights"]
    exact_keys(w, {"repo", "revision"}, {"exclude"}, f"{path}: weights")
    if not isinstance(w["repo"], str) or not REPO.match(w["repo"]):
        raise ConfigError(f"{path}: weights.repo must be ORG/NAME")
    if not isinstance(w["revision"], str) or not REVISION.match(w["revision"]):
        raise ConfigError(f"{path}: weights.revision must be a 40-hex commit")
    w.setdefault("exclude", [])
    args = m.setdefault("server_args", [])
    for key, val in (("weights.exclude", w["exclude"]), ("server_args", args)):
        if not isinstance(val, list) or not all(isinstance(x, str) and x for x in val):
            raise ConfigError(f"{path}: {key} must be a list of non-empty strings")
    refuse_owned(args, b.owned, f"{path}: server_args")
    ms = m.setdefault("model_settings", {})
    if not isinstance(ms, dict):
        raise ConfigError(f"{path}: model_settings must be an object")
    for k in ms:
        if k in b.owned_settings:
            raise ConfigError(f"{path}: model_settings must not set {k}; the CLI sets {', '.join(b.owned_settings)}")
    return m


def selected(models_dir, name):
    """Name of the model to serve: name (LOCAL_MODEL), else the only one, else
    the one marked "default": true. Only the default key of the others is read."""
    if name:
        if not NAME.match(name):
            raise ConfigError(f"LOCAL_MODEL must match {NAME.pattern}")
        if not os.path.isfile(os.path.join(models_dir, name + ".json")):
            raise ConfigError(f"LOCAL_MODEL: no model {name!r} in {models_dir}")
        return name
    names = sorted(f[:-5] for f in os.listdir(models_dir) if f.endswith(".json"))
    if len(names) == 1:
        return names[0]
    if not names:
        raise ConfigError(f"no models in {models_dir}")
    defaults = []
    for n in names:
        m = read_json(os.path.join(models_dir, n + ".json"))
        if isinstance(m, dict) and m.get("default") is True:
            defaults.append(n)
    if len(defaults) > 1:
        raise ConfigError(f'{", ".join(n + ".json" for n in defaults)} all say "default": true; '
                          f'set it in one model file, or pick one with LOCAL_MODEL=<name>')
    if not defaults:
        raise ConfigError(f"{len(names)} models in {models_dir} and none says "
                          f'"default": true; set it in one, or pick one with LOCAL_MODEL=<name>')
    return defaults[0]


def info(here, home, name="", environ=None):
    models = os.path.join(here, "models")
    name = selected(models, name)
    m = load_model(os.path.join(models, name + ".json"))
    b = BACKENDS[m["backend"]]
    d = os.path.join(home, "models", name)
    try:
        with open(os.path.join(d, ".complete")) as f:
            installed = f.read().strip() == m["weights"]["revision"]
    except OSError:
        installed = False
    # This Mac's own sizes, e.g. a bigger context on 128 GB than the file's.
    environ = os.environ if environ is None else environ
    for key, bounds in (("context", CONTEXT), ("requests", REQUESTS)):
        var = "LOCAL_MODEL_" + key.upper()
        if environ.get(var):
            m[key] = count(environ[var], bounds, var)
    return {"name": name, "default": m["default"], "context": m["context"], "requests": m["requests"],
            "backend": m["backend"], "weights": m["weights"],
            "model_settings": m["model_settings"], "server_args": m["server_args"],
            "extra_server_args": extra_args(environ.get("LOCAL_MODEL_SERVER_ARGS", ""), b.owned),
            "dir": d, "installed": installed, "platform": b.platform, "server_log": b.server_log(home)}


def main():
    here = os.path.dirname(os.path.abspath(__file__))
    home = os.environ.get("LOCAL_MODEL_HOME")
    usage = "usage: config.py show | config.py exec PORT"
    if not home or len(sys.argv) < 2:
        sys.exit(usage)
    try:
        i = info(here, home, os.environ.get("LOCAL_MODEL", ""))
    except ConfigError as e:
        sys.exit(f"model: {e}")
    if sys.argv[1:] == ["show"]:
        print(json.dumps(i))
    elif len(sys.argv) == 3 and sys.argv[1] == "exec" and sys.argv[2].isdigit():
        if not i["installed"]:
            sys.exit(f"model: weights for {i['name']} missing; run: model install")
        b = BACKENDS[i["backend"]]
        try:
            b.check_settings(i["model_settings"])
        except ConfigError as e:
            sys.exit(f"model: models/{i['name']}.json: {e}")
        b.prepare(home, i["name"], i["model_settings"], i["context"])
        argv = b.argv(os.path.join(home, "venv"), home, int(sys.argv[2]),
                      i["server_args"] + i["extra_server_args"], i["requests"])
        os.execve(argv[0], argv, b.env(home, os.environ))
    else:
        sys.exit(usage)


if __name__ == "__main__":
    main()
