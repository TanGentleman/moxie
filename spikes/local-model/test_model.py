"""The model CLI and config.py with a fake venv (fake oMLX and gateway), so
no MLX, oMLX or weights are needed."""
import dataclasses
import http.server
import json
import os
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import types
import unittest
import unittest.mock

import config

HERE = os.path.dirname(os.path.abspath(__file__))
MODEL = os.path.join(HERE, "model")
NAME = "inkling-2-mini"

# `omlx serve`: records its argv, environment and the settings files it was
# given; healthy FAKE_LOAD_S seconds after start (oMLX answers 503 while it
# preloads the pinned model); on TERM, waits FAKE_EXIT_S, then writes
# backend.exited, so a test can tell serve waited.
FAKE_BACKEND = '''
import json, os, signal, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
home = os.environ["LOCAL_MODEL_HOME"]
base = sys.argv[sys.argv.index("--base-path") + 1]
files = {}
for n in ("settings.json", "model_settings.json"):
    with open(os.path.join(base, n)) as f:
        files[n] = json.load(f)
with open(os.path.join(home, "backend.argv"), "w") as f:
    json.dump({"argv": sys.argv[1:], "offline": os.environ.get("HF_HUB_OFFLINE"), "pid": os.getpid(),
               "home": os.environ.get("HOME"), "tmp": os.environ.get("TMPDIR"), "files": files,
               "omlx_env": {k: v for k, v in os.environ.items() if k.startswith("OMLX_")},
               "local_key": os.environ.get("LOCAL_MODEL_BACKEND_KEY"),
               "mode": oct(os.stat(base).st_mode & 0o777)}, f)
if os.environ.get("FAKE_FAIL"):
    sys.exit("fake backend: failing on purpose")
port = int(sys.argv[sys.argv.index("--port") + 1])
ready = time.monotonic() + float(os.environ.get("FAKE_LOAD_S", "0.3"))
failed = bool(os.environ.get("FAKE_LOAD_FAIL"))
if failed:  # oMLX logs a failed preload and then answers 200 with nothing loaded
    os.makedirs(os.path.join(base, "logs"), exist_ok=True)
    with open(os.path.join(base, "logs", "server.log"), "w") as f:
        f.write("INFO - Preloading pinned model\\nERROR - Failed to preload pinned model x: out of memory\\n")
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        up = time.monotonic() >= ready
        body = json.dumps({"status": "healthy" if up else "loading",
                           "engine_pool": {"loaded_count": 0 if failed or not up else 1}}).encode()
        self.send_response(200 if up else 503); self.end_headers(); self.wfile.write(body)
def term(*_):
    time.sleep(float(os.environ.get("FAKE_EXIT_S", "0.5")))
    with open(os.path.join(home, "backend.exited"), "w") as f:
        f.write(str(os.getpid()))
    os._exit(0)
signal.signal(signal.SIGTERM, term)
srv = ThreadingHTTPServer(("127.0.0.1", port), H)
threading.Thread(target=srv.serve_forever, daemon=True).start()
while True: time.sleep(1)
'''

# Takes gateway.py's arguments; /health is the real one's.
FAKE_GATEWAY = f'''
import http.client, json, os, signal, sys
sys.path.insert(0, {HERE!r})
from gateway import backend_health
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
a = sys.argv[1:]
if "--check" in a:
    print("fake check", " ".join(a)); sys.exit(0)
with open(os.path.join(os.environ["LOCAL_MODEL_HOME"], "gateway.argv"), "w") as f:
    json.dump({{"argv": a, "key": os.environ.get("LOCAL_MODEL_BACKEND_KEY")}}, f)
host, port = a[a.index("--listen") + 1].rsplit(":", 1)
uh, up = a[a.index("--upstream") + 1].rsplit(":", 1)
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        self.send_response({{"ok": 200, "loading": 503, "failed": 500}}[backend_health((uh, int(up)))])
        self.end_headers()
signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
ThreadingHTTPServer((host, int(port)), H).serve_forever()
'''


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def running(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


def write(path, text, mode=0o644):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)
    os.chmod(path, mode)


class CLI(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.dir, True)
        home = self.home = os.path.join(self.dir, "data")
        self.user = os.path.join(self.dir, "user")
        os.makedirs(self.user)
        fakes = os.path.join(self.dir, "fakes")
        write(os.path.join(fakes, "gateway.py"), FAKE_GATEWAY)
        # The venv's python: the fake gateway for gateway.py, the real python otherwise.
        write(os.path.join(home, "venv", "bin", "python"),
              f'#!/bin/sh\ncase $1 in */gateway.py) shift; exec "{sys.executable}" "{fakes}/gateway.py" "$@" ;;\n'
              f'  */eval.py) shift; printf "%s\\n" "$@" > "$LOCAL_MODEL_HOME/eval.argv"; exit 0 ;; esac\n'
              f'exec "{sys.executable}" "$@"\n', 0o755)
        write(os.path.join(home, "venv", "bin", "omlx"), f"#!{sys.executable}\n{FAKE_BACKEND}", 0o755)
        # --containers reads the container network's host address; use loopback.
        self.fake_container = os.path.join(self.dir, "container-bin")
        write(os.path.join(self.fake_container, "container"),
              "#!/bin/sh\n[ \"$*\" = 'network inspect default' ] || exit 1\n"
              "echo '[{\"status\":{\"ipv4Gateway\":\"127.0.0.1\"}}]'\n", 0o755)
        rev = config.load_model(os.path.join(HERE, "models", NAME + ".json"))["weights"]["revision"]
        write(os.path.join(home, "models", NAME, ".complete"), rev + "\n")
        write(os.path.join(home, ".local-model-spike"), "")
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(("LOCAL_MODEL", "PI_", "PIC_", "FAKE_"))}
        self.port = free_port()
        self.env.update(HOME=self.user, LOCAL_MODEL_HOME=home, PATH=f"{fakes}:{os.environ['PATH']}",
                        LOCAL_MODEL_PORT=str(self.port), LOCAL_MODEL_BACKEND_PORT=str(free_port()))

    def model(self, *args, **env):
        return subprocess.run([MODEL, *args], env={**self.env, **env}, stdin=subprocess.DEVNULL,
                              capture_output=True, text=True, timeout=90)

    def ok(self, *args, **env):
        r = self.model(*args, **env)
        self.assertEqual(r.returncode, 0, f"model {' '.join(args)}: {r.stdout}{r.stderr}")
        return r

    def fails(self, *args, **env):
        r = self.model(*args, **env)
        self.assertNotEqual(r.returncode, 0, f"model {' '.join(args)}: {r.stdout}")
        return r.stderr

    def status(self):
        s = json.loads(self.ok("status", "--json").stdout)
        self.assertEqual(s["v"], 1)
        return s

    def argv(self, name):
        with open(os.path.join(self.home, name + ".argv")) as f:
            return json.load(f)

    def serve(self, *args, **env):
        """model serve in its own session, like a terminal tab; returns once it answers."""
        p = subprocess.Popen([MODEL, "serve", *args], env={**self.env, **env}, stdin=subprocess.DEVNULL,
                             stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, start_new_session=True)
        self.addCleanup(p.stdout.close)
        self.addCleanup(lambda: p.poll() is None and (os.killpg(p.pid, signal.SIGKILL), p.wait()))
        for _ in range(200):
            if p.poll() is not None or self.status()["state"] != "down":
                break
            time.sleep(0.05)
        return p

    def wait_up(self, p):
        """Reads serve's output until it says it is ready; that output is kept for communicate."""
        seen = ""
        for line in p.stdout:
            seen += line
            if line.startswith("ready after"):
                self.assertEqual(self.status()["state"], "up")
                p.seen = seen
                return
        self.fail(seen)

    def backend_pid(self):
        return self.argv("backend")["pid"]

    def test_serve_owns_the_model(self):
        down = self.status()
        self.assertEqual((down["state"], down["model"], down["backend"], down["model_url"]),
                         ("down", NAME, "omlx", None))
        # The fake load starts with the backend, before the gateway answers;
        # 5 s keeps it loading past a slow gateway start.
        p = self.serve(FAKE_LOAD_S="5")
        self.assertEqual(self.status()["state"], "loading")
        self.wait_up(p)
        s = self.status()
        self.assertEqual((s["url"], s["model_url"]), (f"http://127.0.0.1:{self.port}/v1", None))
        running_here = f"model serve for {self.home} is running (pid {p.pid}); stop it with Ctrl-C"
        self.assertIn(running_here, self.fails("serve"))
        self.assertIn(running_here, self.fails("uninstall"))
        pids = os.path.join(self.home, "run", "serve.pids")
        self.assertTrue(os.path.isfile(pids))
        backend = self.backend_pid()
        p.send_signal(signal.SIGINT)
        out, _ = p.communicate(timeout=30)
        self.assertEqual(p.returncode, 130, out)
        self.assertIn("ready after", p.seen)
        self.assertIn("the model is unloaded", out)
        with open(os.path.join(self.home, "backend.exited")) as f:
            self.assertEqual(int(f.read()), backend)  # exited before serve did
        self.assertFalse(running(backend))
        self.assertFalse(os.path.exists(pids))
        self.assertEqual(self.status(), down)

    def test_closing_the_terminal_unloads(self):
        for sig, group in ((signal.SIGHUP, True), (signal.SIGHUP, False), (signal.SIGTERM, False)):
            with self.subTest(sig=sig, group=group):
                p = self.serve()
                self.wait_up(p)
                backend = self.backend_pid()
                (os.killpg if group else os.kill)(p.pid, sig)
                p.communicate(timeout=30)
                self.assertFalse(running(backend))
                self.assertEqual(self.status()["state"], "down")

    def test_config_drives_the_backend_and_gateway(self):
        self.wait_up(self.serve())
        m = config.load_model(os.path.join(HERE, "models", NAME + ".json"))
        b = self.argv("backend")
        base = os.path.join(self.home, "omlx")
        self.assertEqual((b["offline"], b["home"], b["tmp"]),
                         ("1", os.path.join(base, "home"), os.path.join(base, "tmp")))
        self.assertTrue(os.path.isdir(b["tmp"]) and os.path.isdir(b["home"]))
        self.assertEqual(b["argv"], ["serve", "--model-dir", os.path.join(self.home, "models"), "--base-path", base,
                                     "--host", "127.0.0.1", "--port", self.env["LOCAL_MODEL_BACKEND_PORT"],
                                     "--no-hf-cache", "--headless",
                                     "--max-concurrent-requests", str(m["requests"]), *m["server_args"]])
        self.assertEqual(b["files"]["model_settings.json"], {"version": 3, "models": {
            NAME: {**m["model_settings"], "max_context_window": m["context"], "is_pinned": True, "is_default": True}}})
        self.assertEqual(b["files"]["settings.json"], {
            "version": "1.0", "server": {"server_aliases": ["127.0.0.1", "localhost"]}})
        self.assertEqual(b["mode"], "0o700")  # oMLX saves the API key in it
        g = self.argv("gateway")["argv"]
        for flag, val in (("--model-name", NAME), ("--context", str(m["context"])),
                          ("--listen", f"127.0.0.1:{self.port}")):
            self.assertEqual(g[g.index(flag) + 1], val)

    def test_this_macs_sizes(self):
        """A bigger Mac sets its own context and request count."""
        env = dict(LOCAL_MODEL_CONTEXT="262144", LOCAL_MODEL_REQUESTS="4")
        s = json.loads(self.ok("status", "--json", **env).stdout)
        self.assertEqual((s["context"], s["requests"]), (262144, 4))
        self.assertIn("context    262144 tokens, 4 request(s) at a time", self.ok("status", **env).stdout)
        self.wait_up(self.serve(**env))
        b, g = self.argv("backend"), self.argv("gateway")["argv"]
        self.assertEqual(b["argv"][b["argv"].index("--max-concurrent-requests") + 1], "4")
        self.assertEqual(b["files"]["model_settings.json"]["models"][NAME]["max_context_window"], 262144)
        self.assertEqual(g[g.index("--context") + 1], "262144")
        for var, bad in (("LOCAL_MODEL_CONTEXT", "1000"), ("LOCAL_MODEL_CONTEXT", "64k"), ("LOCAL_MODEL_REQUESTS", "0")):
            with self.subTest(var=var, bad=bad):
                self.assertIn(f"{var} must be a whole number", self.fails("serve", **{var: bad}))

    def test_machine_env(self):
        """$PIC_HOME/machine.env sizes this Mac; the shell wins; it holds no secrets."""
        pic = os.path.join(self.user, ".pic")
        write(os.path.join(pic, "machine.env"),
              "# pic machine v1\nPI_IMAGE=min\nLOCAL_MODEL_CONTEXT=131072\nLOCAL_MODEL_REQUESTS=2\n")
        s = json.loads(self.ok("status", "--json").stdout)
        self.assertEqual((s["context"], s["requests"]), (131072, 2))
        s = json.loads(self.ok("status", "--json", LOCAL_MODEL_REQUESTS="3").stdout)
        self.assertEqual((s["context"], s["requests"]), (131072, 3))
        other = os.path.join(self.dir, "pic2")
        write(os.path.join(other, "machine.env"), "# pic machine v1\nLOCAL_MODEL_CONTEXT=98304\n")
        self.assertEqual(json.loads(self.ok("status", "--json", PIC_HOME=other).stdout)["context"], 98304)
        write(os.path.join(pic, "machine.env"), "# pic machine v1\nHF_TOKEN=x\n")
        self.assertIn("HF_TOKEN looks like a secret; secrets go in the env file", self.fails("status"))
        write(os.path.join(pic, "machine.env"), "# pic machine v1\nLOCAL_MODEL_CONTEXT=64k\n")
        self.assertIn("LOCAL_MODEL_CONTEXT must be a whole number", self.fails("serve"))
        # Whoever can write it decides where Pi sends prompts: others must not.
        write(os.path.join(pic, "machine.env"), "# pic machine v1\nLOCAL_MODEL_CONTEXT=131072\n", 0o664)
        self.assertIn("is mode 664, so group or others can change where Pi sends prompts; run: chmod go-w",
                      self.fails("status"))

    def test_extra_server_args(self):
        """LOCAL_MODEL_SERVER_ARGS goes after the file's server_args, so its value
        of a flag wins (argparse keeps the last); the shell beats machine.env."""
        m = config.load_model(os.path.join(HERE, "models", NAME + ".json"))
        s = self.status()
        self.assertEqual((s["server_args"], s["extra_server_args"]), (m["server_args"], []))
        self.assertNotIn("LOCAL_MODEL_SERVER_ARGS", self.ok("status").stdout)
        write(os.path.join(self.user, ".pic", "machine.env"),
              "# pic machine v1\nLOCAL_MODEL_SERVER_ARGS=--memory-guard  balanced\t--max-num-seqs=4\n")
        extra = ["--memory-guard", "balanced", "--max-num-seqs=4"]
        self.assertEqual(self.status()["extra_server_args"], extra)
        self.assertIn(f"args       {' '.join(m['server_args'])} (models/{NAME}.json), then {' '.join(extra)} "
                      "(LOCAL_MODEL_SERVER_ARGS); the last value of a flag wins", self.ok("status").stdout)
        p = self.serve()
        self.wait_up(p)
        self.assertEqual(self.argv("backend")["argv"][-len(m["server_args"]) - 3:], m["server_args"] + extra)
        p.send_signal(signal.SIGINT)
        p.communicate(timeout=30)
        shell = json.loads(self.ok("status", "--json", LOCAL_MODEL_SERVER_ARGS="--memory-guard off").stdout)
        self.assertEqual(shell["extra_server_args"], ["--memory-guard", "off"])
        for bad, why in (("--port 1", "must not set --port"), ("--base=/x", "must not set --base"),
                         ("--memory-guard balanced --api k", "must not set --api"),
                         ('"--memory-guard balanced"', "is split on whitespace and takes no quotes")):
            with self.subTest(bad=bad):
                self.assertIn(f"LOCAL_MODEL_SERVER_ARGS {why}", self.fails("serve", LOCAL_MODEL_SERVER_ARGS=bad))
        write(os.path.join(self.user, ".pic", "machine.env"), "# pic machine v1\nLOCAL_MODEL_SERVER_ARGS=--host 0.0.0.0\n")
        self.assertIn("LOCAL_MODEL_SERVER_ARGS must not set --host; the CLI sets --model-dir", self.fails("serve"))

    def test_eval_instance(self):
        """eval.sh hands run.sh --instance eval, or its own --instance, so two
        evals can run at once; a bad name is refused before anything runs."""
        evalsh = os.path.join(HERE, "eval.sh")
        def run(*args):
            return subprocess.run([evalsh, *args], env=self.env, stdin=subprocess.DEVNULL,
                                  capture_output=True, text=True, timeout=90)
        argv = os.path.join(self.home, "eval.argv")
        usage, invalid = "eval.sh [--instance NAME] [TASK.json ...]", "eval.sh: invalid instance"
        for args, why in ((("--instance",), usage), (("--jobs", "2"), usage), (("--instance", "Bad"), invalid),
                          (("--instance=home",), invalid), (("--instance", "x" * 25), invalid)):
            with self.subTest(args=args):
                r = run(*args)
                self.assertEqual(r.returncode, 2, r.stderr)
                self.assertIn(why, r.stderr)
                self.assertFalse(os.path.exists(argv))
        self.env["PATH"] = f"{self.fake_container}:{self.env['PATH']}"
        self.wait_up(self.serve("--containers"))
        def pi_args(*args):
            r = run(*args)
            self.assertEqual(r.returncode, 0, r.stderr)
            with open(argv) as f:
                a = f.read().splitlines()
            os.remove(argv)
            return a[:a.index("--out")], a[a.index("--") + 1:]
        tasks, pi = pi_args()
        self.assertEqual((tasks, pi[pi.index("--instance") + 1]), ([], "eval"))
        self.assertEqual(pi[pi.index("--instance") + 2:], ["pi", "--mode", "json", "-p", "--no-approve", "--no-skills"])
        tasks, pi = pi_args("a.json", "--instance", "e2", "b.json")
        self.assertEqual((tasks, pi[pi.index("--instance") + 1]), (["a.json", "b.json"], "e2"))
        tasks, pi = pi_args("--instance=e3", "--", "-odd.json")
        self.assertEqual((tasks, pi[pi.index("--instance") + 1]), (["-odd.json"], "e3"))

    def test_serve_keeps_the_mac_awake(self):
        fakes = os.path.join(self.dir, "caffeinate-bin")
        write(os.path.join(fakes, "caffeinate"),
              f'#!/bin/sh\necho "$@" > "{self.home}/caffeinate.args"\n'
              'while kill -0 "$3" 2>/dev/null; do sleep 0.1; done\n', 0o755)
        p = self.serve(PATH=f"{fakes}:{self.env['PATH']}")
        self.wait_up(p)
        self.assertIn("keeping the Mac awake", p.seen)
        with open(os.path.join(self.home, "caffeinate.args")) as f:
            self.assertEqual(f.read().split(), ["-i", "-w", str(p.pid)])
        p.send_signal(signal.SIGINT)
        p.communicate(timeout=30)
        out = subprocess.run(["pgrep", "-f", "caffeinate -i -w"], capture_output=True, text=True).stdout
        self.assertNotIn(str(p.pid), out)

    def test_settings_are_fresh_each_start(self):
        base = os.path.join(self.home, "omlx")
        write(os.path.join(base, "settings.json"), '{"version": "1.0", "server": {"port": 1}, "auth": {"api_key": "x"}}')
        write(os.path.join(base, "model_settings.json"), '{"version": 3, "models": {"other": {"is_pinned": true}}}')
        self.wait_up(self.serve())
        files = self.argv("backend")["files"]
        self.assertNotIn("auth", files["settings.json"])
        self.assertEqual(list(files["model_settings.json"]["models"]), [NAME])

    def test_containers(self):
        self.env["PATH"] = f"{self.fake_container}:{self.env['PATH']}"
        self.wait_up(self.serve("--containers"))
        self.assertEqual(self.status()["model_url"], f"http://gateway:{self.port}")
        g = self.argv("gateway")["argv"]
        self.assertEqual([g[i + 1] for i, x in enumerate(g) if x == "--listen"], [f"127.0.0.1:{self.port}"] * 2)
        out = self.ok("status").stdout
        self.assertIn(f"PI_MODEL_CONTEXT=65536 pi-container/run.sh --egress offline --model-url http://gateway:{self.port}", out)
        self.assertIn(f"put in $HOME/.pic/machine.env: PI_MODEL_URL=http://gateway:{self.port} LOCAL_MODEL_CONTEXT=65536", out)

    def test_no_container_network(self):
        self.wait_up(self.serve())
        # Also what a --containers gateway shows before the first container
        # brings up the bridge address: it is not told to restart.
        self.assertIn("model_url  none yet: a serve --containers gateway joins the container network when a container starts",
                      self.ok("status").stdout)

    def test_serve_reports_a_failed_start(self):
        p = self.serve(FAKE_FAIL="1")
        out, _ = p.communicate(timeout=30)
        self.assertEqual(p.returncode, 1)
        self.assertIn("the backend or the gateway exited", out)
        self.assertIn("failing on purpose", out)
        self.assertEqual(self.status()["state"], "down")

    def test_serve_reports_a_failed_load(self):
        p = self.serve(FAKE_LOAD_FAIL="1")
        out, _ = p.communicate(timeout=30)
        self.assertEqual(p.returncode, 1, out)
        self.assertNotIn("ready after", out)
        self.assertIn(f"the backend could not load {NAME}", out)
        self.assertIn("Failed to preload pinned model x: out of memory", out)
        self.assertFalse(running(self.backend_pid()))
        self.assertEqual(self.status()["state"], "down")

    def test_failed_load_shows_only_this_starts_lines(self):
        slog = os.path.join(self.home, "omlx", "logs", "server.log")
        write(slog, "ERROR - stale error from an earlier start\n")
        self.assertEqual(self.status()["server_log"], slog)
        p = self.serve(FAKE_LOAD_FAIL="1")
        out, _ = p.communicate(timeout=30)
        self.assertIn("Failed to preload pinned model x", out)
        self.assertNotIn("stale error", out)

    def test_backend_key_and_the_users_omlx_variables(self):
        keys = []
        for _ in range(2):
            p = self.serve(OMLX_API_KEY="k", OMLX_SSD_CACHE_DIR="/elsewhere")
            self.wait_up(p)
            b, g = self.argv("backend"), self.argv("gateway")
            # A fresh key each start, the same one to both, never in argv.
            self.assertEqual(list(b["omlx_env"]), ["OMLX_API_KEY"])
            key = b["omlx_env"]["OMLX_API_KEY"]
            self.assertRegex(key, r"^[0-9a-f]{32}$")
            self.assertEqual((g["key"], b["local_key"]), (key, None))
            self.assertNotIn(key, " ".join(b["argv"] + g["argv"]))
            keys.append(key)
            p.send_signal(signal.SIGINT)
            p.communicate(timeout=30)
        self.assertNotEqual(*keys)

    def test_missing_weights(self):
        os.remove(os.path.join(self.home, "models", NAME, ".complete"))
        self.assertIn("weights for inkling-2-mini missing", self.fails("serve"))

    def test_check_and_usage(self):
        self.assertIn("nothing serves on", self.fails("check"))
        self.wait_up(self.serve())
        out = self.ok("check").stdout
        self.assertIn(f"--check http://127.0.0.1:{self.port} --model-name {NAME}", out)
        for args in ((), ("bogus",), ("up",), ("down",), ("status", "--yaml"), ("serve", "x"),
                     ("install", "x"), ("uninstall", "--all")):
            r = self.model(*args)
            self.assertEqual(r.returncode, 2, args)
            self.assertIn("model serve [--containers]", r.stderr)

    def test_selected_model(self):
        self.assertEqual(self.status()["model"], NAME)
        self.assertEqual(json.loads(self.ok("status", "--json", LOCAL_MODEL=NAME).stdout)["model"], NAME)
        self.assertIn("no model 'nope'", self.fails("check", LOCAL_MODEL="nope"))
        self.assertIn("LOCAL_MODEL must match", self.fails("serve", LOCAL_MODEL="../x"))

    @unittest.skipIf(sys.platform == "darwin", "the platform check passes on a Mac")
    def test_install_refuses_other_platforms(self):
        self.assertIn("needs Darwin/arm64", self.fails("install"))

    def fake_install_tools(self, hf_fails=False, lock="ok", version="uv 0.11.32 (aarch64-apple-darwin)"):
        """uname says Darwin/arm64; uv and the venv's hf record their arguments.
        lock: "stale" makes `uv lock --check` fail as after a pin changes,
        "offline" as without a network; version is what `uv --version` prints."""
        bin_dir = os.path.join(self.dir, "install-bin")
        write(os.path.join(bin_dir, "uname"),
              '#!/bin/sh\ncase $1 in -s) echo Darwin ;; -m) echo arm64 ;; *) exit 1 ;; esac\n', 0o755)
        check = {"ok": "", "stale": "echo 'error: The lockfile at `uv.lock` needs to be updated, but `--check` "
                                     "was provided.' >&2; exit 1",
                 "offline": "echo 'error: Failed to fetch: `https://pypi.org/simple/omlx/`' >&2; exit 2"}[lock]
        write(os.path.join(bin_dir, "uv"),
              f'#!/bin/sh\necho "$PWD $*" >> "$LOCAL_MODEL_HOME/uv.calls"\n'
              f'case $* in --version) echo "{version}" ;; "lock --check") {check or ":"} ;; esac\n', 0o755)
        write(os.path.join(self.home, "venv", "bin", "hf"), f"""#!{sys.executable}
import json, os, sys
a = sys.argv[1:]
with open(os.path.join(os.environ["LOCAL_MODEL_HOME"], "hf.argv"), "w") as f:
    json.dump(a, f)
d = a[a.index("--local-dir") + 1]
with open(os.path.join(d, "model.safetensors"), "w") as f:
    f.write("w")
sys.exit({1 if hf_fails else 0})
""", 0o755)
        self.env["PATH"] = f"{bin_dir}:{self.env['PATH']}"

    def test_install_downloads_the_pinned_weights(self):
        self.fake_install_tools()
        d = os.path.join(self.home, "models", NAME)
        shutil.rmtree(d)
        write(os.path.join(d, "stale.bin"), "from an older revision")
        m = config.load_model(os.path.join(HERE, "models", NAME + ".json"))
        code, out = self.answered("n", "install")
        self.assertEqual(code, 0, out)
        self.assertIn("Skipped", out)
        self.assertFalse(os.path.exists(os.path.join(d, ".complete")))
        code, out = self.answered("y", "install")
        self.assertEqual(code, 0, out)
        with open(os.path.join(self.home, "hf.argv")) as f:
            argv = json.load(f)
        w = m["weights"]
        self.assertEqual(argv[:6], ["download", w["repo"], "--revision", w["revision"], "--local-dir", d])
        self.assertEqual(argv[6:], [x for p in w["exclude"] for x in ("--exclude", p)])
        self.assertEqual(sorted(os.listdir(d)), [".complete", "model.safetensors"])
        with open(os.path.join(d, ".complete")) as f:
            self.assertEqual(f.read().strip(), w["revision"])
        with open(os.path.join(self.home, "uv.calls")) as f:
            self.assertEqual(f.read().splitlines()[1:3], [f"{HERE} lock --check", f"{HERE} sync --locked"])
        os.remove(os.path.join(self.home, "hf.argv"))
        code, out = self.answered("y", "install")
        self.assertEqual(code, 0, out)
        self.assertIn(f"already at {w['revision']}", out)
        self.assertFalse(os.path.exists(os.path.join(self.home, "hf.argv")))

    def test_install_resolves_a_stale_lock_once(self):
        self.fake_install_tools(lock="stale")
        code, out = self.answered("y", "install")
        self.assertEqual(code, 0, out)
        self.assertIn("uv.lock does not match pyproject.toml", out)
        with open(os.path.join(self.home, "uv.calls")) as f:
            self.assertEqual(f.read().splitlines()[1:], [f"{HERE} lock --check", f"{HERE} lock", f"{HERE} sync --locked"])

    def test_install_says_why_uv_lock_check_failed(self):
        self.fake_install_tools(lock="offline")
        err = self.fails("install")
        self.assertIn("Failed to fetch", err)
        self.assertIn("uv lock --check failed (exit 2), and not for a stale uv.lock", err)
        self.assertNotIn("does not match", err)
        with open(os.path.join(self.home, "uv.calls")) as f:
            self.assertEqual(f.read().splitlines(), [f"{os.getcwd()} --version", f"{HERE} lock --check"])

    def test_install_needs_uv_from_pyproject(self):
        """The minimum is pyproject.toml's required-version, checked before uv
        refuses it in a way that reads like a stale uv.lock."""
        with open(os.path.join(HERE, "pyproject.toml")) as f:
            want = next(l.split('">=')[1].rstrip('"\n') for l in f if l.startswith("required-version"))
        major, minor, patch = (int(x) for x in want.split("."))
        older = f"{major}.{minor}.{patch - 1}" if patch else f"{major}.{minor - 1}.99"
        for version, ok in ((f"uv {older} (61ed2a236 2025-11-04)", False), (f"uv {major}.{minor - 1}.99", False),
                            (f"uv {want}", True),
                            (f"uv {major}.{minor + 1}.0", True), (f"uv {major}.{minor}.{patch + 10}", True),
                            (f"uv {major + 1}.0.0 (x)", True), ("uv-wrapper", None), ("", None)):
            with self.subTest(version=version):
                self.fake_install_tools(version=version)
                code, out = self.answered("n", "install")
                if ok:
                    self.assertEqual(code, 0, out)
                elif ok is False:
                    self.assertNotEqual(code, 0, out)
                    self.assertIn(f"uv {version.split()[1]} is older than {want} (required-version in pyproject.toml). "
                                  "Update it: uv self update, for a uv from its installer", out)
                else:
                    self.assertNotEqual(code, 0, out)
                    self.assertIn("cannot read the version of", out)
                if not ok:
                    with open(os.path.join(self.home, "uv.calls")) as f:
                        self.assertEqual([l.split()[-1] for l in f], ["--version"])  # no lock or sync
                os.remove(os.path.join(self.home, "uv.calls"))

    def test_install_failed_download_is_not_complete(self):
        self.fake_install_tools(hf_fails=True)
        os.remove(os.path.join(self.home, "models", NAME, ".complete"))
        code, out = self.answered("y", "install")
        self.assertNotEqual(code, 0, out)
        self.assertFalse(os.path.exists(os.path.join(self.home, "models", NAME, ".complete")))
        self.assertIn("weights for inkling-2-mini missing", self.fails("serve"))

    def test_install_refusals(self):
        self.fake_install_tools()
        os.remove(os.path.join(self.home, ".local-model-spike"))
        self.assertIn("was not made by model install", self.fails("install"))
        write(os.path.join(self.home, ".local-model-spike"), "")
        self.wait_up(self.serve())
        self.assertIn(f"model serve for {self.home} is running", self.fails("install"))
        with open(os.path.join(self.home, "uv.calls")) as f:
            self.assertEqual({l.split()[-1] for l in f}, {"--version"})  # no lock or sync

    def test_uninstall_refuses_foreign_homes(self):
        os.remove(os.path.join(self.home, ".local-model-spike"))
        self.assertIn("not deleting anything", self.fails("uninstall"))
        self.assertTrue(os.path.isdir(os.path.join(self.home, "models")))
        self.assertIn("nothing at", self.ok("uninstall", LOCAL_MODEL_HOME=os.path.join(self.dir, "none")).stdout)
        write(os.path.join(self.home, ".local-model-spike"), "")
        self.assertIn("needs a terminal to confirm", self.fails("uninstall", "--keep-model"))
        self.assertTrue(os.path.isdir(os.path.join(self.home, "venv")))

    def answered(self, answer, *args):
        """model ARGS with a terminal on stdin that answers the confirm prompt."""
        master, slave = os.openpty()
        try:
            p = subprocess.Popen([MODEL, *args], env=self.env, stdin=slave, stdout=subprocess.PIPE,
                                 stderr=subprocess.STDOUT, text=True)
            os.write(master, answer.encode() + b"\n")
            out, _ = p.communicate(timeout=90)
        finally:
            os.close(slave)
            os.close(master)
        return p.returncode, out

    def everything_install_and_serve_make(self):
        """What a real install and a serve leave in the home, besides the fakes."""
        for d in ("python", "uv-cache", "hf/hub", "evals/1-x/work"):
            os.makedirs(os.path.join(self.home, d), exist_ok=True)
        # uv leaves read-only files in its cache.
        write(os.path.join(self.home, "uv-cache", "ro"), "x", 0o444)
        os.chmod(os.path.join(self.home, "uv-cache"), 0o555)
        p = self.serve()
        self.wait_up(p)
        # oMLX's own state: logs, KV cache, and ~/.omlx under the backend's HOME.
        base = os.path.join(self.home, "omlx")
        for f in ("logs/server.log", "cache/0/block", "usage.sqlite3", "home/.omlx/bin/omlx-cluster-python"):
            write(os.path.join(base, f), "x")
        p.send_signal(signal.SIGINT)
        p.communicate(timeout=30)
        self.assertTrue(os.path.isfile(os.path.join(base, "model_settings.json")))
        for f in ("backend.argv", "backend.exited", "gateway.argv"):  # the fakes' records
            os.remove(os.path.join(self.home, f))

    def test_uninstall_removes_everything(self):
        self.everything_install_and_serve_make()
        code, out = self.answered("n", "uninstall")
        self.assertEqual(code, 1, out)
        self.assertTrue(os.path.isdir(os.path.join(self.home, "omlx")))
        code, out = self.answered("y", "uninstall")
        self.assertEqual(code, 0, out)
        self.assertIn("removed", out)
        self.assertFalse(os.path.lexists(self.home), out)
        self.assertEqual(os.listdir(self.user), [])  # nothing written to the user's real home

    def test_uninstall_keep_model(self):
        self.everything_install_and_serve_make()
        code, out = self.answered("y", "uninstall", "--keep-model")
        self.assertEqual(code, 0, out)
        self.assertEqual(sorted(os.listdir(self.home)), [".local-model-spike", "models"])
        self.assertTrue(os.path.isfile(os.path.join(self.home, "models", NAME, ".complete")))
        code, out = self.answered("y", "uninstall")
        self.assertEqual(code, 0, out)
        self.assertFalse(os.path.lexists(self.home), out)

    def test_uninstall_keeps_foreign_files(self):
        write(os.path.join(self.home, "notes.txt"), "mine")
        code, out = self.answered("y", "uninstall")
        self.assertEqual(code, 0, out)
        self.assertIn("holds files install did not make", out)
        self.assertEqual(os.listdir(self.home), ["notes.txt"])

    def test_other_servers_on_the_ports(self):
        """Another home's serve, or any program, on the ports stops only serve,
        which needs them; install and uninstall are about this home."""
        class H(http.server.BaseHTTPRequestHandler):
            def log_message(self, *a): pass
            def do_GET(self):
                self.send_response(200); self.end_headers()
        bport = int(self.env["LOCAL_MODEL_BACKEND_PORT"])
        servers = [http.server.ThreadingHTTPServer(("127.0.0.1", p), H) for p in (self.port, bport)]
        for srv in servers:
            threading.Thread(target=srv.serve_forever, daemon=True).start()
            self.addCleanup(srv.server_close)
            self.addCleanup(srv.shutdown)
        self.assertIn(f"something else answers on 127.0.0.1:{self.port} (another LOCAL_MODEL_HOME's serve, "
                      "or another program); stop it or set LOCAL_MODEL_PORT", self.fails("serve"))
        servers[0].shutdown()
        self.assertIn(f"something answers on 127.0.0.1:{bport} (LOCAL_MODEL_BACKEND_PORT)", self.fails("serve"))
        self.fake_install_tools()
        code, out = self.answered("y", "install")
        self.assertEqual(code, 0, out)
        code, out = self.answered("y", "uninstall")
        self.assertEqual(code, 0, out)
        self.assertFalse(os.path.lexists(os.path.join(self.home, "venv")), out)

    def test_stale_serve_pids(self):
        """A pid file left by a serve that is gone, or whose pid the OS gave to
        another process, stops nothing; a live recorded process does."""
        self.fake_install_tools()
        dead = subprocess.Popen(["true"])
        dead.wait()
        def lstart(pid):
            return " ".join(subprocess.run(["ps", "-p", str(pid), "-o", "lstart="], capture_output=True,
                                           text=True, check=True, env={**os.environ, "LC_ALL": "C"}).stdout.split())
        pids = os.path.join(self.home, "run", "serve.pids")
        write(pids, f"{dead.pid} {lstart(os.getpid())}\n{os.getpid()} Mon Jan  1 00:00:00 2001\nx y\n\n")
        code, out = self.answered("y", "install")
        self.assertEqual(code, 0, out)
        write(pids, f"{dead.pid} {lstart(os.getpid())}\n{os.getpid()} {lstart(os.getpid())}\n")
        for cmd in ("install", "uninstall", "serve"):
            with self.subTest(cmd=cmd):
                self.assertIn(f"model serve for {self.home} is running (pid {os.getpid()})", self.fails(cmd))
        self.assertTrue(os.path.isdir(os.path.join(self.home, "venv")))

    def test_a_killed_serves_backend_still_counts(self):
        p = self.serve()
        self.wait_up(p)
        backend = self.backend_pid()
        os.kill(p.pid, signal.SIGKILL)  # not its group: the backend and gateway are left running
        p.wait()
        self.addCleanup(lambda: running(backend) and os.killpg(p.pid, signal.SIGKILL))
        self.fake_install_tools()
        self.assertIn(f"model serve for {self.home} is running (pid {backend}); stop it with Ctrl-C in its terminal, "
                      f"or kill {backend} if its serve is gone", self.fails("install"))
        os.killpg(p.pid, signal.SIGKILL)
        for _ in range(100):
            if self.status()["state"] == "down" and not running(backend):
                break
            time.sleep(0.05)
        code, out = self.answered("y", "install")
        self.assertEqual(code, 0, out)


class Config(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.dir, True)
        with open(os.path.join(HERE, "models", NAME + ".json")) as f:
            self.good = json.load(f)

    def load(self, m):
        p = os.path.join(self.dir, "m.json")
        write(p, json.dumps(m))
        return config.load_model(p)

    def test_shipped_models_load(self):
        for f in os.listdir(os.path.join(HERE, "models")):
            m = config.load_model(os.path.join(HERE, "models", f))
            self.assertIn(m["backend"], config.BACKENDS)

    def test_defaults(self):
        m = self.load({"v": 1, "backend": "omlx", "weights": {"repo": "a/b", "revision": "0" * 40}})
        self.assertEqual((m["server_args"], m["weights"]["exclude"], m["model_settings"], m["default"],
                          m["context"], m["requests"]), ([], [], {}, False, None, None))

    def test_refused(self):
        w = self.good["weights"]
        for bad, why in (({"v": 2}, "v must be 1"), ({"backend": "vllm"}, r"backend must be one of \['omlx'\]"),
                         ({"extra": 1}, "unknown keys"),
                         ({"weights": {**w, "revision": "main"}}, "40-hex"),
                         ({"weights": {**w, "repo": "x"}}, "ORG/NAME"),
                         ({"server_args": "--temp 1"}, "list of non-empty strings"),
                         ({"server_args": ["--port", "1"]}, "must not set --port"),
                         ({"server_args": ["--model-dir=x"]}, "must not set --model-dir"),
                         ({"server_args": ["--base-path", "/x"]}, "must not set --base-path"),
                         ({"server_args": ["--api-key", "k"]}, "must not set --api-key"),
                         ({"server_args": ["--hf-cache"]}, "must not set --hf-cache"),
                         ({"server_args": ["--base", "/x"]}, "must not set --base"),  # argparse prefixes
                         ({"server_args": ["--api=k"]}, "must not set --api"),
                         ({"model_settings": []}, "model_settings must be an object"),
                         ({"model_settings": {"is_pinned": False}}, "must not set is_pinned"),
                         ({"model_settings": {"max_context_window": 1}}, "must not set max_context_window"),
                         ({"server_args": ["--max-concurrent-requests", "2"]}, "must not set --max-concurrent-requests"),
                         ({"context": 1000}, "context must be a whole number from 32768"),
                         ({"context": True}, "context must be a whole number"),
                         ({"context": "65536"}, "context must be a number"),
                         ({"requests": 0}, "requests must be a whole number from 1 to 64")):
            with self.subTest(why), self.assertRaisesRegex(config.ConfigError, why):
                self.load({**self.good, **bad})

    def test_model_settings_checked_against_omlx(self):
        config.Omlx.check_settings({"bogus": 1})  # no oMLX here: nothing to check against
        ms = types.ModuleType("omlx.model_settings")

        @dataclasses.dataclass
        class ModelSettings:
            temperature: float = None
            mtp_enabled: bool = False
            dflash_enabled: bool = False

            def __post_init__(self):
                if self.mtp_enabled and self.dflash_enabled:
                    raise ValueError("mtp_enabled and dflash_enabled cannot both be True")
        ms.ModelSettings = ModelSettings
        with unittest.mock.patch.dict(sys.modules, {"omlx": types.ModuleType("omlx"), "omlx.model_settings": ms}):
            config.Omlx.check_settings({"temperature": 0.5})
            with self.assertRaisesRegex(config.ConfigError, r"unknown keys \['top-p'\]"):
                config.Omlx.check_settings({"top-p": 0.9})
            with self.assertRaisesRegex(config.ConfigError, "cannot both be True"):
                config.Omlx.check_settings({"mtp_enabled": True, "dflash_enabled": True})

    def test_selection(self):
        models = os.path.join(self.dir, "models")
        os.makedirs(models)
        with self.assertRaisesRegex(config.ConfigError, "no models"):
            config.selected(models, "")
        write(os.path.join(models, "a.json"), "{}")
        self.assertEqual(config.selected(models, ""), "a")
        write(os.path.join(models, "b.json"), "{}")
        with self.assertRaisesRegex(config.ConfigError, '2 models.*none says "default": true.*LOCAL_MODEL=<name>'):
            config.selected(models, "")
        write(os.path.join(models, "b.json"), '{"default": true}')
        self.assertEqual(config.selected(models, ""), "b")
        write(os.path.join(models, "a.json"), '{"default": true}')
        with self.assertRaisesRegex(config.ConfigError, r'a\.json, b\.json all say "default": true'):
            config.selected(models, "")
        write(os.path.join(models, "a.json"), '{"default": "yes"}')  # only true counts
        self.assertEqual(config.selected(models, ""), "b")
        write(os.path.join(models, "a.json"), "{")
        with self.assertRaisesRegex(config.ConfigError, "a.json"):
            config.selected(models, "")
        self.assertEqual(config.selected(models, "b"), "b")
        with self.assertRaisesRegex(config.ConfigError, "no model 'c'"):
            config.selected(models, "c")
        with self.assertRaisesRegex(config.ConfigError, "must match"):
            config.selected(models, "B/../a")

    def test_extra_args(self):
        owned = config.Omlx.owned
        self.assertEqual(config.extra_args("", owned), [])
        self.assertEqual(config.extra_args(" --x 1\t--y=2 ", owned), ["--x", "1", "--y=2"])
        for bad, why in (("--headless", "must not set --headless"), ("--mcp=x", "must not set --mcp"),
                         ("--x 'a b'", "is split on whitespace and takes no quotes")):
            with self.subTest(bad=bad), self.assertRaisesRegex(config.ConfigError, "LOCAL_MODEL_SERVER_ARGS " + why):
                config.extra_args(bad, owned)
        i = config.info(HERE, self.dir, NAME, {"LOCAL_MODEL_SERVER_ARGS": "--memory-guard balanced"})
        self.assertEqual(i["extra_server_args"], ["--memory-guard", "balanced"])

    def test_default_is_a_bool(self):
        self.assertTrue(self.load({**self.good, "default": True})["default"])
        with self.assertRaisesRegex(config.ConfigError, "default must be true or false"):
            self.load({**self.good, "default": 1})

if __name__ == "__main__":
    unittest.main()
