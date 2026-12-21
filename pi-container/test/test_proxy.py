"""Unit tests for proxy.py's route policy. No network, no container runtime."""
from __future__ import annotations

import asyncio
import importlib.util
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
PROXY = os.path.join(HERE, "..", "proxy.py")
REAL_KEY = "sk-or-v1-" + "a" * 64


def load(**env: str):
    clean = {k: v for k, v in os.environ.items() if not k.startswith("PI_")}
    with mock.patch.dict(os.environ, {**clean, **env}, clear=True):
        spec = importlib.util.spec_from_file_location("proxy_under_test", PROXY)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
    mod.log = lambda msg: None
    return mod


GITHUB = "github.com,api.github.com,codeload.github.com,objects.githubusercontent.com,raw.githubusercontent.com,uploads.github.com"
STANDARD = {"PI_PROXY_EGRESS": "standard", "PI_PROXY_TUNNEL": GITHUB, "PI_PROXY_MODEL_RULE": "any"}
OFFLINE = {"PI_PROXY_EGRESS": "offline", "PI_PROXY_TUNNEL": "", "PI_PROXY_MODEL_RULE": "private",
           "PI_PROXY_MODEL_HOST": "192.168.64.1", "PI_PROXY_MODEL_PORT": "8090"}


class Writer:
    def __init__(self) -> None:
        self.data = b""

    def write(self, b: bytes) -> None:
        self.data += b

    async def drain(self) -> None:
        pass

    def close(self) -> None:
        pass


def request(mod, raw: bytes) -> tuple[bytes, list[str]]:
    """Run handle() on raw and return (response, routes taken)."""
    routes: list[str] = []

    async def tunnel(r, w, host):
        routes.append("tunnel " + host)

    async def mitm(r, w, host):
        routes.append("mitm " + host)

    async def run() -> bytes:
        reader = asyncio.StreamReader()
        reader.feed_data(raw)
        reader.feed_eof()
        writer = Writer()
        with mock.patch.object(mod, "tunnel", tunnel), mock.patch.object(mod, "mitm", mitm):
            await mod.handle(reader, writer)
        return writer.data

    return asyncio.run(run()), routes


def connect(host: str) -> bytes:
    return f"CONNECT {host}:443 HTTP/1.1\r\nHost: {host}:443\r\n\r\n".encode()


GITHUB_HOSTS = ["github.com", "api.github.com", "codeload.github.com", "objects.githubusercontent.com",
                "raw.githubusercontent.com", "uploads.github.com", "GitHub.com."]


class Normal(unittest.TestCase):
    def setUp(self) -> None:
        self.mod = load(**STANDARD)

    def test_github_tunnels(self) -> None:
        for host in GITHUB_HOSTS:
            _, routes = request(self.mod, connect(host))
            self.assertEqual(routes, ["tunnel " + host], host)

    def test_openrouter_mitm(self) -> None:
        _, routes = request(self.mod, connect("openrouter.ai"))
        self.assertEqual(routes, ["mitm openrouter.ai"])

    def test_other_hosts_refused(self) -> None:
        for host in ["example.com", "gist.github.com", "1.1.1.1", "192.168.64.1"]:
            resp, routes = request(self.mod, connect(host))
            self.assertTrue(resp.startswith(b"HTTP/1.1 403"), host)
            self.assertEqual(routes, [], host)

    def test_egress_reports_standard(self) -> None:
        resp, _ = request(self.mod, b"GET /egress HTTP/1.1\r\n\r\n")
        self.assertTrue(resp.endswith(b"\r\n\r\nstandard\n"))

    def test_check_egress_accepts_standard(self) -> None:
        self.mod.check_egress()

    def test_model_host_is_plain_http(self) -> None:
        mod = load(**STANDARD, PI_PROXY_MODEL_HOST="192.168.64.1", PI_PROXY_MODEL_PORT="8090")
        self.assertEqual((mod.UPSTREAM_HOST, mod.UPSTREAM_PORT, mod.UPSTREAM_TLS), ("192.168.64.1", 8090, False))
        self.assertIsNone(mod.upstream_context())
        self.assertEqual((self.mod.UPSTREAM_PORT, self.mod.UPSTREAM_TLS), (443, True))

    def test_model_host_never_gets_the_key(self) -> None:
        mod = load(**STANDARD, PI_PROXY_MODEL_HOST="192.168.64.1", PI_PROXY_MODEL_PORT="8090")
        mod.route_key = lambda: REAL_KEY
        sent = Writer()

        async def open_connection(host, port, ssl=None):
            reader = asyncio.StreamReader()
            reader.feed_data(b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
            reader.feed_eof()
            return reader, sent

        async def run() -> None:
            with mock.patch.object(asyncio, "open_connection", open_connection):
                await mod.forward_model("openrouter.ai", "GET", "/api/v1/key", [], b"", Writer())

        asyncio.run(run())
        self.assertIn(b"Host: 192.168.64.1:8090\r\n", sent.data)
        self.assertIn(b"Bearer sk-or-v1-placeholder", sent.data)
        self.assertNotIn(REAL_KEY.encode(), sent.data)


class Keyless(unittest.TestCase):
    """With a model server pi-proxy never reads the OpenRouter key; without one it must."""

    def forward(self, mod) -> bytes:
        sent = Writer()

        async def open_connection(host, port, ssl=None):
            reader = asyncio.StreamReader()
            reader.feed_data(b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
            reader.feed_eof()
            return reader, sent

        async def run() -> None:
            with mock.patch.object(asyncio, "open_connection", open_connection):
                await mod.forward_model("openrouter.ai", "GET", "/api/v1/key", [], b"", Writer())

        asyncio.run(run())
        return sent.data

    def test_model_host_needs_no_key(self) -> None:
        for env in (STANDARD, OFFLINE):
            mod = load(**{**env, "PI_PROXY_MODEL_HOST": "192.168.64.1", "PI_PROXY_MODEL_PORT": "8090"})
            mod.route_key = mock.Mock(side_effect=AssertionError("key read for a model server"))
            self.assertIn(b"Bearer sk-or-v1-placeholder", self.forward(mod))

    def test_openrouter_needs_the_key(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            empty = os.path.join(d, "proxy.env")
            open(empty, "w").close()
            os.chmod(empty, 0o600)
            mod = load(**STANDARD, PI_ENV_FILE=empty)
            with self.assertRaisesRegex(RuntimeError, "OPENROUTER_API_KEY is missing"):
                mod.route_key()
            with self.assertRaises(RuntimeError):
                self.forward(mod)

    @unittest.skipIf(sys.version_info < (3, 11), "proxy.py main() needs Python 3.11")
    def test_main_reads_the_key_only_without_a_model_host(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            addr = os.path.join(d, "proxy.addr")
            stop = SystemExit("stopped after the key step")
            mod = load(**STANDARD, PI_PROXY_ADDR_FILE=addr)
            mod.route_key = mock.Mock(side_effect=RuntimeError("OPENROUTER_API_KEY is missing or not a single token"))
            with self.assertRaises(SystemExit) as cm:
                mod.main()
            self.assertIn("OPENROUTER_API_KEY is missing", str(cm.exception))
            mod = load(**STANDARD, PI_PROXY_ADDR_FILE=addr, PI_PROXY_MODEL_HOST="192.168.64.1", PI_PROXY_MODEL_PORT="8090")
            mod.route_key = mock.Mock(side_effect=AssertionError("key read for a model server"))
            mod.ensure_certs = mock.Mock(side_effect=stop)
            with self.assertRaises(SystemExit) as cm:
                mod.main()
            self.assertIs(cm.exception, stop)
            mod.route_key.assert_not_called()


class Offline(unittest.TestCase):
    def setUp(self) -> None:
        self.mod = load(**OFFLINE)
        self.mod.route_key = lambda: REAL_KEY

    def test_github_refused(self) -> None:
        for host in GITHUB_HOSTS:
            resp, routes = request(self.mod, connect(host))
            self.assertTrue(resp.startswith(b"HTTP/1.1 403"), host)
            self.assertEqual(routes, [], host)

    def test_other_hosts_refused(self) -> None:
        for host in ["example.com", "1.1.1.1", "192.168.64.1"]:
            resp, routes = request(self.mod, connect(host))
            self.assertTrue(resp.startswith(b"HTTP/1.1 403"), host)
            self.assertEqual(routes, [], host)

    def test_plain_http_refused(self) -> None:
        resp, _ = request(self.mod, b"GET http://192.168.64.1:8090/v1/models HTTP/1.1\r\n\r\n")
        self.assertTrue(resp.startswith(b"HTTP/1.1 403"))

    def test_egress_reports_offline(self) -> None:
        resp, _ = request(self.mod, b"GET /egress HTTP/1.1\r\n\r\n")
        self.assertTrue(resp.endswith(b"\r\n\r\noffline\n"))

    def forward(self) -> tuple[list, bytes]:
        calls: list = []
        sent = Writer()

        async def open_connection(host, port, ssl=None):
            calls.append((host, port, ssl))
            reader = asyncio.StreamReader()
            reader.feed_data(b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
            reader.feed_eof()
            return reader, sent

        async def run() -> None:
            with mock.patch.object(asyncio, "open_connection", open_connection):
                await self.mod.forward_model(
                    "openrouter.ai", "GET", "/api/v1/key",
                    [b"Authorization: Bearer sk-or-v1-placeholder"], b"", Writer())

        asyncio.run(run())
        return calls, sent.data

    def test_model_calls_go_to_local_upstream_only(self) -> None:
        calls, sent = self.forward()
        self.assertEqual(calls, [("192.168.64.1", 8090, None)])
        self.assertIn(b"Host: 192.168.64.1:8090\r\n", sent)
        self.assertNotIn(REAL_KEY.encode(), sent)

    def test_no_fallback_to_openrouter(self) -> None:
        for host in ["", "openrouter.ai", "1.1.1.1", "127.0.0.1"]:
            self.mod.UPSTREAM_HOST = host
            with self.assertRaises(PermissionError, msg=host):
                self.forward()

    def test_check_egress_needs_local_upstream(self) -> None:
        self.mod.check_egress()
        for host in ["", "openrouter.ai", "api.openrouter.ai", "localhost", "127.0.0.1", "1.1.1.1",
                     "100.100.100.100", "fd00::1", "192.168.64.1 "]:
            mod = load(**{**OFFLINE, "PI_PROXY_MODEL_HOST": host})
            with self.assertRaises(RuntimeError, msg=host):
                mod.check_egress()

    def test_check_egress_rejects_unknown_rule(self) -> None:
        for rule in ["", "local", "Private", "none"]:
            with self.assertRaises(RuntimeError, msg=rule):
                load(**{**STANDARD, "PI_PROXY_MODEL_RULE": rule}).check_egress()
        for name in ["", "Offline", "a b", "x" * 33]:
            with self.assertRaises(RuntimeError, msg=name):
                load(**{**STANDARD, "PI_PROXY_EGRESS": name}).check_egress()

    @unittest.skipIf(sys.version_info < (3, 11), "proxy.py main() needs Python 3.11")
    def test_main_refuses_to_start_without_upstream(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            mod = load(PI_PROXY_EGRESS="offline", PI_PROXY_MODEL_RULE="private", PI_PROXY_ADDR_FILE=os.path.join(d, "proxy.addr"))
            mod.route_key = mock.Mock(side_effect=AssertionError("key read before the egress check"))
            with self.assertRaises(SystemExit) as cm:
                mod.main()
            self.assertIn("egress offline needs PI_PROXY_MODEL_HOST", str(cm.exception))


class Profiles(unittest.TestCase):
    def test_unset_profile_tunnels_nothing_and_is_private(self) -> None:
        mod = load(PI_PROXY_EGRESS="x")
        self.assertEqual((mod.TUNNEL, mod.MODEL_RULE), (frozenset(), "private"))
        for host in GITHUB.split(","):
            resp, routes = request(mod, connect(host))
            self.assertTrue(resp.startswith(b"HTTP/1.1 403"), host)
            self.assertEqual(routes, [], host)

    def test_custom_tunnel(self) -> None:
        mod = load(PI_PROXY_EGRESS="pypi", PI_PROXY_TUNNEL="pypi.org,files.pythonhosted.org", PI_PROXY_MODEL_RULE="any")
        mod.check_egress()
        for host in ["pypi.org", "files.pythonhosted.org"]:
            _, routes = request(mod, connect(host))
            self.assertEqual(routes, ["tunnel " + host], host)
        for host in ["github.com", "evil.pypi.org"]:
            resp, routes = request(mod, connect(host))
            self.assertTrue(resp.startswith(b"HTTP/1.1 403"), host)
        _, routes = request(mod, connect("openrouter.ai"))
        self.assertEqual(routes, ["mitm openrouter.ai"])

    def test_bad_tunnel_refused(self) -> None:
        for tunnel in ["openrouter.ai", "api.openrouter.ai", "GitHub.com", "localhost", "a b.com", "x/y.com"]:
            with self.assertRaises(RuntimeError, msg=tunnel):
                load(**{**STANDARD, "PI_PROXY_TUNNEL": tunnel}).check_egress()


ANTHROPIC = {**STANDARD, "PI_PROXY_ROUTE": "anthropic", "PI_PROXY_ROUTE_HOSTS": "api.anthropic.com",
             "PI_PROXY_KEY_NAME": "ANTHROPIC_API_KEY", "PI_PROXY_AUTH_HEADER": "x-api-key",
             "PI_PROXY_AUTH_PREFIX": "", "PI_PROXY_PLACEHOLDER": "pi-proxy-placeholder"}
ANTHROPIC_KEY = "sk-ant-api03-" + "b" * 64


class Providers(unittest.TestCase):
    """A provider's hosts are intercepted and get its key in its header; nothing else is."""

    def setUp(self) -> None:
        self.mod = load(**ANTHROPIC)

    def forward(self, mod, headers: list[bytes]) -> tuple[list, bytes]:
        calls: list = []
        sent = Writer()

        async def open_connection(host, port, ssl=None):
            calls.append((host, port, ssl is not None))
            reader = asyncio.StreamReader()
            reader.feed_data(b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
            reader.feed_eof()
            return reader, sent

        async def run() -> None:
            with mock.patch.object(asyncio, "open_connection", open_connection):
                await mod.forward_model("api.anthropic.com", "POST", "/v1/messages", headers, b"{}", Writer())

        asyncio.run(run())
        return calls, sent.data

    def test_provider_hosts_are_intercepted(self) -> None:
        self.mod.check_egress()
        _, routes = request(self.mod, connect("api.anthropic.com"))
        self.assertEqual(routes, ["mitm api.anthropic.com"])
        for host in ["openrouter.ai", "anthropic.com", "x.api.anthropic.com", "api.openai.com"]:
            resp, routes = request(self.mod, connect(host))
            self.assertTrue(resp.startswith(b"HTTP/1.1 403"), host)
            self.assertEqual(routes, [], host)

    def test_key_goes_in_the_provider_header(self) -> None:
        self.mod.route_key = lambda: ANTHROPIC_KEY
        calls, sent = self.forward(self.mod, [
            b"x-api-key: pi-proxy-placeholder", b"Authorization: Bearer pi-proxy-placeholder",
            b"X-Goog-Api-Key: x", b"anthropic-version: 2023-06-01"])
        self.assertEqual(calls, [("api.anthropic.com", 443, True)])
        self.assertIn(b"x-api-key: " + ANTHROPIC_KEY.encode() + b"\r\n", sent)
        self.assertIn(b"anthropic-version: 2023-06-01\r\n", sent)
        self.assertNotIn(b"placeholder", sent)
        self.assertNotIn(b"Authorization", sent)
        self.assertNotIn(b"X-Goog-Api-Key", sent)
        self.assertEqual(sent.count(ANTHROPIC_KEY.encode()), 1)

    def test_route_key_reads_the_provider_key(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            env = os.path.join(d, "proxy.env")
            for body, want in [(f"ANTHROPIC_API_KEY={ANTHROPIC_KEY}\n", ANTHROPIC_KEY),
                               (f"OPENROUTER_API_KEY={REAL_KEY}\n", None),
                               ("ANTHROPIC_API_KEY=pi-proxy-placeholder\n", None)]:
                with open(env, "w") as fh:
                    fh.write(body)
                os.chmod(env, 0o600)
                mod = load(**ANTHROPIC, PI_ENV_FILE=env)
                if want:
                    self.assertEqual(mod.route_key(), want)
                else:
                    with self.assertRaisesRegex(RuntimeError, "ANTHROPIC_API_KEY is missing"):
                        mod.route_key()

    def test_route_reports_the_provider(self) -> None:
        resp, _ = request(self.mod, b"GET /route HTTP/1.1\r\n\r\n")
        self.assertTrue(resp.endswith(b"\r\n\r\nanthropic\n"))
        resp, _ = request(load(**STANDARD), b"GET /route HTTP/1.1\r\n\r\n")
        self.assertTrue(resp.endswith(b"\r\n\r\nopenrouter\n"), "unset route is openrouter")

    def test_wildcard_matches_one_label(self) -> None:
        mod = load(**STANDARD)
        for host in ["openrouter.ai", "api.openrouter.ai", "API.OpenRouter.ai."]:
            self.assertTrue(mod.route_host(host), host)
        for host in ["a.b.openrouter.ai", "xopenrouter.ai", ".openrouter.ai", "openrouter.ai.evil.com"]:
            self.assertFalse(mod.route_host(host), host)

    def test_tunnel_cannot_list_a_provider_host(self) -> None:
        load(**{**ANTHROPIC, "PI_PROXY_TUNNEL": "openrouter.ai"}).check_egress()
        with self.assertRaisesRegex(RuntimeError, "route anthropic intercepts it"):
            load(**{**ANTHROPIC, "PI_PROXY_TUNNEL": "api.anthropic.com"}).check_egress()

    def test_bad_route_refused(self) -> None:
        for name, value in [("PI_PROXY_ROUTE", "Anthropic"), ("PI_PROXY_ROUTE", ""),
                            ("PI_PROXY_ROUTE_HOSTS", ""), ("PI_PROXY_ROUTE_HOSTS", "*.*.x.com"),
                            ("PI_PROXY_ROUTE_HOSTS", "API.x.com"), ("PI_PROXY_ROUTE_HOSTS", "localhost"),
                            ("PI_PROXY_KEY_NAME", "x_key"), ("PI_PROXY_KEY_NAME", "GITHUB_TOKEN"),
                            ("PI_PROXY_AUTH_HEADER", "Host"), ("PI_PROXY_AUTH_HEADER", "x api"),
                            ("PI_PROXY_AUTH_PREFIX", "a\nb"), ("PI_PROXY_PLACEHOLDER", "a b")]:
            with self.assertRaises(RuntimeError, msg=f"{name}={value!r}"):
                load(**{**ANTHROPIC, name: value}).check_egress()


@unittest.skipUnless(shutil.which("openssl"), "needs openssl")
class Certs(unittest.TestCase):
    """The leaf names the route's hosts; a new route keeps the CA Pi trusts."""

    def env(self, d: str, cert: str = "route") -> dict:
        return {"PI_PROXY_CERT": os.path.join(d, "private", cert + ".pem"),
                "PI_PROXY_KEY": os.path.join(d, "private", cert + ".key"),
                "PI_PROXY_CA": os.path.join(d, "certs", "ca.pem")}

    def sans(self, path: str) -> str:
        return subprocess.run(["openssl", "x509", "-in", path, "-noout", "-ext", "subjectAltName"],
                              capture_output=True, text=True, check=True).stdout

    def test_new_route_reissues_the_leaf_only(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            mod = load(**STANDARD, **self.env(d))
            mod.ensure_certs()
            self.assertTrue(mod.certs_ok())
            ca = open(os.path.join(d, "certs", "ca.pem")).read()
            self.assertIn("DNS:openrouter.ai, DNS:*.openrouter.ai", self.sans(mod.CERT))
            mod = load(**ANTHROPIC, **self.env(d))
            self.assertFalse(mod.certs_ok(), "a leaf for other hosts")
            mod.ensure_certs()
            self.assertTrue(mod.certs_ok())
            self.assertEqual(ca, open(os.path.join(d, "certs", "ca.pem")).read(), "the CA is kept")
            self.assertIn("DNS:api.anthropic.com", self.sans(mod.CERT))
            self.assertNotIn("openrouter", self.sans(mod.CERT))

    def test_old_leaf_names(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            # PI_PROXY_CERT may still name the old leaf; it is kept.
            mod = load(**STANDARD, **self.env(d, "openrouter"))
            mod.ensure_certs()
            self.assertTrue(mod.certs_ok())
            # Under the new name, the old leaf is removed.
            mod = load(**STANDARD, **self.env(d))
            mod.ensure_certs()
            self.assertTrue(mod.certs_ok())
            self.assertFalse(os.path.exists(os.path.join(d, "private", "openrouter.pem")))


if __name__ == "__main__":
    unittest.main(verbosity=1)
