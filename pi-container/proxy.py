#!/usr/bin/env python3
"""Allowlist proxy: tunnels the egress profile's hosts, MITMs the model provider's hosts to add the key, refuses the rest.

run.sh passes the profile (pi-container/egress/*.json, lib/egress.sh):
PI_PROXY_EGRESS is its name, PI_PROXY_TUNNEL the comma-separated hosts to
pass through (unset: none), PI_PROXY_MODEL_RULE "any" or "private" (unset:
private). It passes the model provider (pi-container/providers/*.json,
lib/provider.sh): PI_PROXY_ROUTE is its name, PI_PROXY_ROUTE_HOSTS the hosts
intercepted ("*." matches one more label), PI_PROXY_KEY_NAME the key's name
in PI_ENV_FILE, and the request gets "PI_PROXY_AUTH_HEADER:
PI_PROXY_AUTH_PREFIX KEY" in place of Pi's auth headers. Unset, they are
OpenRouter's. PI_PROXY_MODEL_HOST/PORT (from run.sh's model_url) send those
requests over plain HTTP to that model server instead, with the placeholder
(PI_PROXY_PLACEHOLDER); with "private" model calls go only there, and it
must be a private IPv4 address. The key is read only when there is no model
server: with one, none is needed."""
from __future__ import annotations

import asyncio
import ipaddress
import os
import socket
import ssl
import struct
import subprocess
import sys
import time

MAX_BODY = 64 * 1024 * 1024
ENV_FILE = os.environ.get("PI_ENV_FILE", "")
CERT = os.environ.get("PI_PROXY_CERT", "/private/route.pem")
KEY = os.environ.get("PI_PROXY_KEY", "/private/route.key")
CA = os.environ.get("PI_PROXY_CA", "/certs/ca.pem")
ADDR = os.environ.get("PI_PROXY_ADDR_FILE", "/private/proxy.addr")


def env_int(name: str, default: int) -> int:
    try:
        return int(os.environ.get(name, str(default)))
    except ValueError:
        return 0


PORT = env_int("PI_PROXY_PORT", 8888)
UPSTREAM_HOST = os.environ.get("PI_PROXY_MODEL_HOST", "")
UPSTREAM_PORT = env_int("PI_PROXY_MODEL_PORT", 80) if UPSTREAM_HOST else 443
UPSTREAM_TLS = not UPSTREAM_HOST
LOCKED_CIDR = os.environ.get("PI_PROXY_LOCKED_CIDR", "172.30.240.0/24")
EGRESS = os.environ.get("PI_PROXY_EGRESS", "")
TUNNEL = frozenset(h for h in os.environ.get("PI_PROXY_TUNNEL", "").split(",") if h)
MODEL_RULE = os.environ.get("PI_PROXY_MODEL_RULE", "private")
ROUTE = os.environ.get("PI_PROXY_ROUTE", "openrouter")
ROUTE_HOSTS = tuple(h for h in os.environ.get("PI_PROXY_ROUTE_HOSTS", "openrouter.ai,*.openrouter.ai").split(",") if h)
KEY_NAME = os.environ.get("PI_PROXY_KEY_NAME", "OPENROUTER_API_KEY")
AUTH_HEADER = os.environ.get("PI_PROXY_AUTH_HEADER", "Authorization")
AUTH_PREFIX = os.environ.get("PI_PROXY_AUTH_PREFIX", "Bearer ")
PLACEHOLDER = os.environ.get("PI_PROXY_PLACEHOLDER", "sk-or-v1-placeholder")
# Pi's own auth headers, every one replaced by the route's.
AUTH_HEADERS = {"authorization", "x-api-key", "x-goog-api-key", "api-key"}
# Offline upstreams: the Mac's container bridge, or another host-only address.
LOCAL_NETS = [ipaddress.ip_network(n) for n in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16")]


def safe(value: str, limit: int = 200) -> str:
    """Keep client-controlled log fields printable and short."""
    text = "".join(c if 32 <= ord(c) < 127 else "?" for c in value)
    return text[:limit]


def log(msg: str) -> None:
    print(time.strftime("%H:%M:%S"), msg, file=sys.stderr, flush=True)


def file_mode(path: str) -> int:
    return os.stat(path).st_mode & 0o777


def check_key(value: str) -> str:
    if not value or any(c in value for c in "\r\n\x00 ") or value == PLACEHOLDER:
        raise RuntimeError(f"{KEY_NAME} is missing or not a single token")
    return value


def route_key() -> str:
    if not ENV_FILE:
        raise RuntimeError("PI_ENV_FILE is not set")
    if file_mode(ENV_FILE) & 0o077:
        raise RuntimeError("env file is readable by group or other")
    value = ""
    with open(ENV_FILE, encoding="utf-8") as fh:
        for line in fh:
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            name, raw = line.split("=", 1)
            if name.strip() == KEY_NAME:
                value = raw.strip()
    return check_key(value)


def allowed_tunnel(host: str) -> bool:
    return host.lower().rstrip(".") in TUNNEL


def host_pattern_ok(pattern: str) -> bool:
    name = pattern[2:] if pattern.startswith("*.") else pattern
    return (name == name.lower() and "." in name and len(name) <= 253
            and all(label and len(label) <= 63 and all(c.isalnum() or c == "-" for c in label)
                    and label[0] != "-" and label[-1] != "-" for label in name.split(".")))


def route_host(host: str) -> bool:
    """Whether pi-proxy intercepts host for the model provider: an exact
    name, or "*.DOMAIN" with one label in front, as a certificate's wildcard."""
    host = host.lower().rstrip(".")
    for pattern in ROUTE_HOSTS:
        if pattern.startswith("*."):
            label, dot, rest = host.partition(".")
            if dot and label and rest == pattern[2:]:
                return True
        elif host == pattern:
            return True
    return False


def local_upstream(host: str) -> bool:
    try:
        ip = ipaddress.ip_address(host)
    except ValueError:
        return False
    return ip.version == 4 and any(ip in net for net in LOCAL_NETS)


def check_egress() -> None:
    if not 1 <= UPSTREAM_PORT <= 65535:
        raise RuntimeError("PI_PROXY_MODEL_PORT must be between 1 and 65535")
    if not EGRESS or not all(c.islower() or c.isdigit() or c == "-" for c in EGRESS) or len(EGRESS) > 32:
        raise RuntimeError(f"PI_PROXY_EGRESS must name the egress profile, not {safe(EGRESS, 40)!r}")
    if not ROUTE or not all(c.islower() or c.isdigit() or c == "-" for c in ROUTE) or len(ROUTE) > 32:
        raise RuntimeError(f"PI_PROXY_ROUTE must name the model provider, not {safe(ROUTE, 40)!r}")
    if not ROUTE_HOSTS or len(ROUTE_HOSTS) > 16 or not all(host_pattern_ok(h) for h in ROUTE_HOSTS):
        raise RuntimeError(f"PI_PROXY_ROUTE_HOSTS must list 1 to 16 lowercase host names, not "
                           f"{safe(','.join(ROUTE_HOSTS), 80)!r}")
    if not KEY_NAME or not all(c.isupper() or c.isdigit() or c == "_" for c in KEY_NAME) or KEY_NAME == "GITHUB_TOKEN":
        raise RuntimeError(f"PI_PROXY_KEY_NAME must be the key's env-file name, not {safe(KEY_NAME, 40)!r}")
    if not AUTH_HEADER or not all(c.isalnum() or c == "-" for c in AUTH_HEADER) or AUTH_HEADER.lower() in {
            "host", "content-length", "transfer-encoding", "connection", "proxy-authorization", "proxy-connection", "cookie"}:
        raise RuntimeError(f"PI_PROXY_AUTH_HEADER must be an HTTP header name, not {safe(AUTH_HEADER, 40)!r}")
    if len(AUTH_PREFIX) > 32 or not all(32 <= ord(c) < 127 for c in AUTH_PREFIX):
        raise RuntimeError("PI_PROXY_AUTH_PREFIX must be at most 32 printable characters")
    if not PLACEHOLDER or not all(c.isalnum() or c in "._-" for c in PLACEHOLDER):
        raise RuntimeError("PI_PROXY_PLACEHOLDER must be letters, digits, dots, dashes or underscores")
    for host in TUNNEL:
        if host != host.lower() or not all(c.isalnum() or c in ".-" for c in host) or "." not in host:
            raise RuntimeError(f"PI_PROXY_TUNNEL has a bad host {safe(host, 80)!r}")
        if route_host(host):
            raise RuntimeError(f"PI_PROXY_TUNNEL cannot list {safe(host, 80)}; route {ROUTE} intercepts it to add the key")
    if MODEL_RULE == "any":
        return
    if MODEL_RULE != "private":
        raise RuntimeError(f"PI_PROXY_MODEL_RULE must be any or private, not {safe(MODEL_RULE, 40)!r}")
    if not UPSTREAM_HOST:
        raise RuntimeError(f"egress {safe(EGRESS, 40)} needs PI_PROXY_MODEL_HOST, the local model server")
    if not local_upstream(UPSTREAM_HOST):
        raise RuntimeError(f"egress {safe(EGRESS, 40)} needs PI_PROXY_MODEL_HOST to be a private IPv4 address "
                           f"(10/8, 172.16/12, 192.168/16, 169.254/16), not {safe(UPSTREAM_HOST, 80)!r}")


async def pipe(src: asyncio.StreamReader, dst: asyncio.StreamWriter) -> None:
    try:
        while chunk := await src.read(65536):
            dst.write(chunk)
            await dst.drain()
    except Exception:
        pass
    finally:
        try:
            dst.close()
        except Exception:
            pass


async def read_headers(reader: asyncio.StreamReader) -> list[bytes]:
    lines: list[bytes] = []
    size = 0
    while True:
        line = await asyncio.wait_for(reader.readline(), 30)
        if line in (b"", b"\r\n", b"\n"):
            if not line and not lines:
                raise EOFError
            break
        size += len(line)
        if len(line) > 16384 or size > 65536:
            raise ValueError("headers too large")
        lines.append(line)
    return lines


async def read_body(reader: asyncio.StreamReader, headers: list[bytes]) -> bytes:
    length = None
    chunked = False
    for line in headers:
        name, _, value = line.decode("latin1").partition(":")
        if name.lower() == "content-length":
            length = int(value.strip())
        elif name.lower() == "transfer-encoding" and "chunked" in value.lower():
            chunked = True
    if length is not None:
        if length > MAX_BODY:
            raise ValueError("body too large")
        return await reader.readexactly(length)
    if not chunked:
        return b""
    body = bytearray()
    while True:
        size_line = await reader.readline()
        try:
            size = int(size_line.split(b";", 1)[0], 16)
        except ValueError as exc:
            raise ValueError("bad chunk size") from exc
        if size == 0:
            await reader.readline()
            return bytes(body)
        if len(body) + size > MAX_BODY:
            raise ValueError("body too large")
        body += await reader.readexactly(size)
        await reader.readline()


def header_map(headers: list[bytes]) -> list[tuple[str, str]]:
    pairs = []
    for line in headers:
        name, sep, value = line.decode("latin1").partition(":")
        if sep:
            pairs.append((name.strip(), value.strip()))
    return pairs


async def tunnel(client_r: asyncio.StreamReader, client_w: asyncio.StreamWriter, host: str) -> None:
    try:
        remote_r, remote_w = await asyncio.wait_for(asyncio.open_connection(host, 443), 20)
    except Exception as exc:
        log(f"github connect failed {safe(host)}: {safe(str(exc))}")
        client_w.write(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        await client_w.drain()
        return
    client_w.write(b"HTTP/1.1 200 Connection Established\r\n\r\n")
    await client_w.drain()
    await asyncio.gather(pipe(client_r, remote_w), pipe(remote_r, client_w))


_server_ctx: ssl.SSLContext | None = None
_upstream_ctx: ssl.SSLContext | None = None


def server_context() -> ssl.SSLContext:
    global _server_ctx
    if _server_ctx is None:
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.minimum_version = ssl.TLSVersion.TLSv1_2
        ctx.load_cert_chain(CERT, KEY)
        ctx.set_alpn_protocols(["http/1.1"])
        _server_ctx = ctx
    return _server_ctx


def upstream_context() -> ssl.SSLContext | None:
    global _upstream_ctx
    if not UPSTREAM_TLS:
        return None
    if _upstream_ctx is None:
        _upstream_ctx = ssl.create_default_context()
    return _upstream_ctx


async def forward_model(host: str, method: str, target: str, headers: list[bytes], body: bytes, writer: asyncio.StreamWriter) -> None:
    # The real key goes only to the provider's own host; a model_url server gets the placeholder.
    key = PLACEHOLDER if UPSTREAM_HOST else route_key()
    upstream = UPSTREAM_HOST or host
    if MODEL_RULE != "any" and not local_upstream(upstream):
        raise PermissionError(upstream)
    drop = AUTH_HEADERS | {AUTH_HEADER.lower(), "proxy-authorization", "proxy-connection", "connection",
                           "transfer-encoding", "content-length", "host"}
    pairs = [(n, v) for n, v in header_map(headers) if n.lower() not in drop]
    host_header = upstream if UPSTREAM_PORT == 443 else f"{upstream}:{UPSTREAM_PORT}"
    pairs.append(("Host", host_header))
    pairs.append((AUTH_HEADER, AUTH_PREFIX + key))
    pairs.append(("Content-Length", str(len(body))))
    pairs.append(("Connection", "close"))
    request = (method + " " + target + " HTTP/1.1\r\n").encode()
    request += "".join(f"{n}: {v}\r\n" for n, v in pairs).encode() + b"\r\n" + body
    remote_r, remote_w = await asyncio.wait_for(
        asyncio.open_connection(upstream, UPSTREAM_PORT, ssl=upstream_context()), 20)
    try:
        remote_w.write(request)
        await remote_w.drain()
        while chunk := await asyncio.wait_for(remote_r.read(65536), 600):
            writer.write(chunk)
            await writer.drain()
    finally:
        remote_w.close()


async def mitm(reader: asyncio.StreamReader, writer: asyncio.StreamWriter, host: str) -> None:
    writer.write(b"HTTP/1.1 200 Connection Established\r\n\r\n")
    await writer.drain()
    await writer.start_tls(server_context())
    while True:
        try:
            head = await read_headers(reader)
        except (EOFError, asyncio.IncompleteReadError, ConnectionError):
            return
        parts = head[0].decode("latin1").split()
        if len(parts) < 2:
            return
        method, target = parts[0], parts[1]
        path = target.split("?", 1)[0]
        if ".." in path or not path.startswith("/"):
            writer.write(b"HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            await writer.drain()
            return
        body = await asyncio.wait_for(read_body(reader, head[1:]), 120)
        log(f"{ROUTE} {safe(method, 20)} {safe(host)}{safe(path)}")
        try:
            await forward_model(host, method, target, head[1:], body, writer)
        except Exception as exc:
            log(f"{ROUTE} failed {type(exc).__name__}")
            writer.write(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            await writer.drain()
        return


async def handle(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
    try:
        head = await read_headers(reader)
        parts = head[0].decode("latin1").split()
        if len(parts) < 2:
            return
        method, target = parts[0], parts[1]
        if method == "CONNECT":
            host, _, port = target.partition(":")
            if port != "443" or not host or any(c in host for c in " /\\"):
                raise PermissionError(target)
            if allowed_tunnel(host):
                log(f"allow {safe(host)}")
                await tunnel(reader, writer, host)
                return
            if route_host(host):
                await mitm(reader, writer, host.lower().rstrip("."))
                return
            raise PermissionError(host)
        if method == "GET" and target.split("?", 1)[0] == "/health":
            body = b"pi-container-proxy\n"
            writer.write(b"HTTP/1.1 200 OK\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s" % (len(body), body))
            await writer.drain()
            return
        if method == "GET" and target.split("?", 1)[0] == "/egress":
            # run.sh check reads the mode the proxy enforces, not the one it asked for.
            body = EGRESS.encode() + b"\n"
            writer.write(b"HTTP/1.1 200 OK\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s" % (len(body), body))
            await writer.drain()
            return
        if method == "GET" and target.split("?", 1)[0] == "/route":
            # run.sh check reads the model provider the proxy routes, too.
            body = ROUTE.encode() + b"\n"
            writer.write(b"HTTP/1.1 200 OK\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s" % (len(body), body))
            await writer.drain()
            return
        raise PermissionError(target)
    except PermissionError as exc:
        log(f"deny {safe(str(exc))}")
        writer.write(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        await writer.drain()
    except EOFError:
        pass
    except Exception as exc:
        log(f"error {type(exc).__name__}")
        try:
            writer.write(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            await writer.drain()
        except Exception:
            pass
    finally:
        try:
            writer.close()
        except Exception:
            pass


def openssl(args: list[str]) -> None:
    # Key generation writes progress to stderr; hide it.
    subprocess.run(args, check=True, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def openssl_ok(args: list[str]) -> bool:
    try:
        return subprocess.run(args, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                              stderr=subprocess.DEVNULL).returncode == 0
    except OSError:
        return False


def ca_key_path() -> str:
    return os.path.join(os.path.dirname(CERT), "ca.key")


def hosts_file() -> str:
    """The route hosts the leaf certificate was issued for."""
    return CERT + ".hosts"


def leaf_hosts() -> str:
    return ",".join(ROUTE_HOSTS) + "\n"


def ca_ok() -> bool:
    # Warn before expiry.
    return (os.path.isfile(CA) and os.path.isfile(ca_key_path())
            and openssl_ok(["openssl", "x509", "-checkend", "2592000", "-noout", "-in", CA]))


def leaf_ok() -> bool:
    if not (os.path.isfile(CERT) and os.path.isfile(KEY)):
        return False
    try:
        with open(hosts_file(), encoding="utf-8") as fh:
            if fh.read() != leaf_hosts():
                return False
    except OSError:
        return False
    return (openssl_ok(["openssl", "x509", "-checkend", "2592000", "-noout", "-in", CERT])
            and openssl_ok(["openssl", "verify", "-CAfile", CA, CERT]))


def certs_ok() -> bool:
    if not (ca_ok() and leaf_ok()):
        return False
    try:
        server_context()
    except Exception:
        return False
    return True


def ensure_certs() -> None:
    """Keep the CA Pi trusts while it is valid; issue a leaf for the route's
    hosts whenever they change, so a new provider does not replace ca.pem
    under a running Pi."""
    global _server_ctx
    if certs_ok():
        return
    _server_ctx = None
    private = os.path.dirname(CERT)
    os.makedirs(private, exist_ok=True)
    os.makedirs(os.path.dirname(CA), exist_ok=True)
    if not ca_ok():
        log("regenerating the CA")
        openssl(
            ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-sha256", "-days", "3650", "-nodes",
             "-keyout", ca_key_path(), "-out", CA, "-subj", "/CN=pi-container proxy"])
        os.chmod(CA, 0o644)
        os.chmod(ca_key_path(), 0o600)
    log(f"issuing a TLS certificate for {','.join(ROUTE_HOSTS)}")
    csr = os.path.join(private, "route.csr")
    ext = os.path.join(private, "route.ext")
    openssl(
        ["openssl", "req", "-newkey", "rsa:2048", "-nodes", "-keyout", KEY, "-out", csr, "-subj", "/CN=" + ROUTE_HOSTS[0]])
    with open(ext, "w", encoding="utf-8") as fh:
        fh.write("subjectAltName=" + ",".join("DNS:" + h for h in ROUTE_HOSTS) + "\n"
                 "basicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\n")
    openssl(
        ["openssl", "x509", "-req", "-in", csr, "-CA", CA, "-CAkey", ca_key_path(),
         "-CAserial", os.path.join(private, "ca.srl"), "-CAcreateserial",
         "-out", CERT, "-days", "825", "-sha256", "-extfile", ext])
    for path in (KEY, CERT):
        os.chmod(path, 0o600)
    with open(hosts_file(), "w", encoding="utf-8") as fh:
        fh.write(leaf_hosts())
    # The last two: the leaf from before each route had its own, unless
    # PI_PROXY_CERT/KEY still name them.
    for path in (csr, ext, os.path.join(private, "openrouter.pem"), os.path.join(private, "openrouter.key")):
        if path in (CERT, KEY):
            continue
        try:
            os.remove(path)
        except OSError:
            pass
    if not certs_ok():
        raise RuntimeError("generated TLS certificates do not verify")


def iface_ipv4(name: str) -> str | None:
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        packed = struct.pack("256s", name.encode()[:15])
        return socket.inet_ntoa(fcntl_ioctl(sock, packed)[20:24])
    except OSError:
        return None
    finally:
        sock.close()


def fcntl_ioctl(sock: socket.socket, packed: bytes) -> bytes:
    import fcntl
    return fcntl.ioctl(sock.fileno(), 0x8915, packed)


def default_iface() -> str | None:
    try:
        lines = open("/proc/net/route", encoding="utf-8").read().splitlines()[1:]
    except OSError:
        return None
    for line in lines:
        iface, dest, *_rest = line.split()
        if dest == "00000000":
            return iface
    return None


def locked_network() -> ipaddress.IPv4Network | None:
    try:
        return ipaddress.ip_network(LOCKED_CIDR, strict=False)
    except ValueError:
        return None


def usable_locked_ip(ip: str | None, default_ip: str | None) -> bool:
    if not ip or ip in {"0.0.0.0", "255.255.255.255"} or ip == default_ip:
        return False
    network = locked_network()
    if network is not None:
        try:
            return ipaddress.ip_address(ip) in network
        except ValueError:
            return False
    return True


def locked_ip() -> str | None:
    """Pick the non-default interface; that is the only one Pi can reach."""
    default = default_iface()
    default_ip = iface_ipv4(default) if default else None
    forced = os.environ.get("PI_PROXY_BIND", "")
    if forced:
        return forced if usable_locked_ip(forced, default_ip) else None
    if not default:
        return None
    try:
        names = sorted(os.listdir("/sys/class/net"))
    except OSError:
        return None
    chosen = None
    for name in names:
        if name == "lo" or name == default:
            continue
        ip = iface_ipv4(name)
        if usable_locked_ip(ip, default_ip):
            chosen = ip
    return chosen


def clear_addr() -> None:
    try:
        os.remove(ADDR)
    except OSError:
        pass


def publish_addr(bind: str) -> None:
    """Publish the bound address for run.sh."""
    directory = os.path.dirname(ADDR)
    if directory:
        os.makedirs(directory, exist_ok=True)
    tmp = ADDR + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        fh.write(bind + "\n")
        fh.flush()
        os.fsync(fh.fileno())
    os.chmod(tmp, 0o644)
    os.replace(tmp, ADDR)


def main() -> None:
    if sys.version_info < (3, 11):
        raise SystemExit("proxy: needs Python 3.11 or newer (StreamWriter.start_tls)")
    if not 1 <= PORT <= 65535:
        raise SystemExit("proxy: PI_PROXY_PORT must be between 1 and 65535")
    clear_addr()
    try:
        check_egress()
        if not UPSTREAM_HOST:
            route_key()
        ensure_certs()
        server_context()
    except Exception as exc:
        raise SystemExit(f"proxy: {exc}") from exc
    bind = None
    for _ in range(50):
        bind = locked_ip()
        if bind:
            break
        time.sleep(0.1)
    if not bind:
        raise SystemExit(f"proxy: no address on the locked network (expected {LOCKED_CIDR})")

    async def serve() -> None:
        server = await asyncio.start_server(handle, bind, PORT)
        publish_addr(bind)
        log(f"listening {bind}:{PORT}")
        async with server:
            await server.serve_forever()

    asyncio.run(serve())


if __name__ == "__main__":
    main()
