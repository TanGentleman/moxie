#!/usr/bin/env python3
"""Model configs for the local model server. Stdlib only.

models/<name>.json, "v": 1, every key required but "default", "exclude",
"model_settings" and "server_args":
  {"v": 1, "backend": "omlx", "default": true,
   "weights": {"repo": "ORG/NAME", "revision": "<40-hex commit>", "exclude": ["GLOB", ...]},
   "model_settings": {"temperature": 1.0, ...},
   "server_args": ["--flag", "value", ...]}
model_settings is the model's entry in the backend's per-model settings;
server_args go to the backend unchanged, after the flags it owns. Both are
written fresh on every start, so this file is the only place to change them.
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
             "--hf-cache", "--no-hf-cache", "--headless", "--mcp-config")
    # The CLI sets is_pinned and is_default: oMLX loads a pinned model at
    # start, and its /health answers 503 until it has. An alias would rename
    # the model the gateway asks for.
    owned_settings = ("is_pinned", "is_default", "model_alias")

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
    def prepare(cls, home, name, model_settings):
        """Fresh settings files, so nothing from an earlier start carries over
        (oMLX saves its command-line flags into settings.json)."""
        base = cls.base(home)
        for d in ("home", "tmp"):
            os.makedirs(os.path.join(base, d), exist_ok=True)
        os.chmod(base, 0o700)  # oMLX saves the API key into settings.json
        # server_aliases set: oMLX skips its reverse-DNS lookup of this host.
        write_json(os.path.join(base, "settings.json"), {
            "version": "1.0", "server": {"server_aliases": ["127.0.0.1", "localhost"]}})
        write_json(os.path.join(base, "model_settings.json"), {
            "version": 3,
            "models": {name: {**model_settings, "is_pinned": True, "is_default": True}}})

    @classmethod
    def argv(cls, venv, home, port, server_args):
        return [os.path.join(venv, "bin", "omlx"), "serve",
                "--model-dir", os.path.join(home, "models"), "--base-path", cls.base(home),
                "--host", "127.0.0.1", "--port", str(port), "--no-hf-cache", "--headless",
                *server_args]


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


def load_model(path):
    m = read_json(path)
    exact_keys(m, {"v", "backend", "weights"}, {"default", "model_settings", "server_args"}, path)
    if m["v"] != V:
        raise ConfigError(f"{path}: v must be {V}, got {m['v']!r}")
    if not isinstance(m.setdefault("default", False), bool):
        raise ConfigError(f"{path}: default must be true or false")
    if m["backend"] not in BACKENDS:
        raise ConfigError(f"{path}: backend must be one of {sorted(BACKENDS)}")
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
    for a in args:
        flag = a.split("=", 1)[0]
        # argparse also takes an unambiguous prefix (--base for --base-path).
        if flag.startswith("--") and len(flag) > 2 and any(o.startswith(flag) for o in b.owned):
            raise ConfigError(f"{path}: server_args must not set {flag}; the CLI sets {', '.join(b.owned)}")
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
    if len(defaults) != 1:
        raise ConfigError(f"{len(names)} models in {models_dir} and {len(defaults)} marked "
                          f'"default": true; mark one, or pick one with LOCAL_MODEL=<name>')
    return defaults[0]


def info(here, home, name=""):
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
    return {"name": name, "default": m["default"], "backend": m["backend"], "weights": m["weights"],
            "model_settings": m["model_settings"], "server_args": m["server_args"],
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
        b.prepare(home, i["name"], i["model_settings"])
        argv = b.argv(os.path.join(home, "venv"), home, int(sys.argv[2]), i["server_args"])
        os.execve(argv[0], argv, b.env(home, os.environ))
    else:
        sys.exit(usage)


if __name__ == "__main__":
    main()
