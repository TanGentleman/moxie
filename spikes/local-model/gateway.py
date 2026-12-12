#!/usr/bin/env python3
"""OpenAI-compatible gateway in front of a local model server (the backend).

It accepts OpenRouter paths (/api/v1/...), drops OpenRouter-only fields, asks
the backend for the model it serves whatever name the client sent, maps
OpenRouter's reasoning.effort to reasoning_effort, and logs one JSON line per
request (no prompt or reply text). The backend parses the model's markup into
reasoning_content, content and tool_calls; replies pass through, with
reasoning_content copied to reasoning for clients that read that name.
Each line carries Pi's session id (x-session-id, which Pi sends to OpenRouter)
so overlapping runs can tell their requests apart. Stdlib only."""
import argparse
import errno
import http.client
import json
import re
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

EFFORTS = {"none", "minimal", "low", "medium", "high", "xhigh", "max"}
SESSION = re.compile(r"^[A-Za-z0-9._:-]{1,128}$")
DROP = ("provider", "transforms", "models", "route", "usage", "plugins")


def rewrite(body, upstream_model):
    effort = body.pop("reasoning_effort", None)
    reasoning = body.pop("reasoning", None)
    if isinstance(reasoning, dict):
        effort = reasoning.get("effort", effort)
    for k in DROP:
        body.pop(k, None)
    if effort in EFFORTS:
        body["reasoning_effort"] = effort
    if upstream_model:
        body["model"] = upstream_model
    if body.get("stream"):
        # The backend sends usage only when asked; the log line wants it.
        body["stream_options"] = {**(body.get("stream_options") or {}), "include_usage": True}
    return effort


class Handler(BaseHTTPRequestHandler):
    upstream = ("127.0.0.1", 8091)
    upstream_model = None  # the backend's name for the model it serves
    model_name = "local"
    log_file = None

    def log_message(self, *a):
        pass

    def _json(self, status, obj):
        data = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _record(self, rec):
        line = json.dumps(rec)
        print(line, file=sys.stderr, flush=True)
        if self.log_file:
            with open(self.log_file, "a") as f:
                f.write(line + "\n")

    def do_GET(self):
        path = self.path.split("?")[0].removeprefix("/api")
        if path == "/health":
            try:
                c = http.client.HTTPConnection(*self.upstream, timeout=5)
                c.request("GET", "/health")
                ok = c.getresponse().status == 200
            except OSError:
                ok = False
            self._json(200 if ok else 503, {"status": "ok" if ok else "loading"})
        elif path == "/v1/models":
            self._json(200, {"object": "list", "data": [
                {"id": self.model_name, "object": "model", "owned_by": "local"}]})
        elif path == "/v1/key":
            self._json(200, {"data": {"label": "local-" + self.model_name}})
        else:
            self._json(404, {"error": {"message": f"no route {path}"}})

    def do_POST(self):
        path = self.path.split("?")[0].removeprefix("/api")
        if path != "/v1/chat/completions":
            return self._json(404, {"error": {"message": f"no route {path}"}})
        t0 = time.monotonic()
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        model = body.get("model") or self.model_name
        stream = bool(body.get("stream"))
        rec = {"ts": time.time(), "model": model, "stream": stream,
               "effort": rewrite(body, self.upstream_model), "messages": len(body.get("messages", [])),
               "tools": len(body.get("tools") or [])}
        session = self.headers.get("x-session-id", "")
        if SESSION.match(session):
            rec["session"] = session
        try:
            conn = http.client.HTTPConnection(*self.upstream, timeout=1800)
            conn.request("POST", "/v1/chat/completions", json.dumps(body),
                         {"Content-Type": "application/json"})
            resp = conn.getresponse()
        except OSError as e:
            rec.update(status=502, error=str(e))
            self._record(rec)
            return self._json(502, {"error": {"message": f"backend: {e}"}})
        rec["status"] = resp.status
        if resp.status != 200:
            data = resp.read()
            rec["error"] = data[:500].decode(errors="replace")
            self._record(rec)
            self.send_response(resp.status)
            self.send_header("Content-Type", resp.getheader("Content-Type", "application/json"))
            self.end_headers()
            self.wfile.write(data)
            return
        try:
            (self._stream if stream else self._whole)(resp, model, rec, t0)
        except (BrokenPipeError, ConnectionResetError):
            rec["error"] = "client disconnected"
        rec["ms"] = round((time.monotonic() - t0) * 1000)
        self._record(rec)

    def _whole(self, resp, model, rec, t0):
        # A slow reply comes as 200 with spaces sent ahead of the JSON (keepalive);
        # an error found after that is in the body, not the status.
        data = json.loads(resp.read())
        if "error" in data:
            rec["error"] = json.dumps(data["error"])[:500]
        data["model"] = model
        for choice in data.get("choices", []):
            msg = choice.get("message") or {}
            reasoning = msg.get("reasoning_content") or msg.get("reasoning") or ""
            if reasoning:
                msg["reasoning_content"] = msg["reasoning"] = reasoning
            rec.update(finish=choice.get("finish_reason"), tool_calls=len(msg.get("tool_calls") or []),
                       reasoning_chars=len(reasoning), content_chars=len(msg.get("content") or ""))
        rec["usage"] = data.get("usage")
        self._json(200, data)

    def _stream(self, resp, model, rec, t0):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "close")
        self.end_headers()
        rec.update(reasoning_chars=0, content_chars=0)

        def send(obj):
            self.wfile.write(b"data: " + json.dumps(obj).encode() + b"\n\n")
            self.wfile.flush()

        finish, usage, calls, sent_role = None, None, set(), False
        for line in resp:
            if not line.startswith(b"data: "):
                continue
            payload = line[6:].strip()
            if payload == b"[DONE]":
                break
            chunk = json.loads(payload)
            if "error" in chunk:
                rec["error"] = json.dumps(chunk["error"])[:500]
                send(chunk)
                continue
            usage = chunk.get("usage") or usage
            chunk["model"] = model
            useful = bool(chunk.get("usage"))
            for choice in chunk.get("choices", []):
                delta = choice.get("delta") or {}
                reasoning = delta.get("reasoning_content") or delta.get("reasoning")
                if reasoning:
                    delta["reasoning_content"] = delta["reasoning"] = reasoning
                    rec["reasoning_chars"] += len(reasoning)
                rec["content_chars"] += len(delta.get("content") or "")
                for tc in delta.get("tool_calls") or []:
                    calls.add(tc.get("index", 0))
                finish = choice.get("finish_reason") or finish
                useful = useful or bool(reasoning or delta.get("content") or delta.get("tool_calls")
                                        or choice.get("finish_reason"))
            # The backend's keepalives are empty deltas; clients need none of them.
            if not useful:
                continue
            if not sent_role:
                for choice in chunk.get("choices", []):
                    choice["delta"] = {"role": "assistant", **(choice.get("delta") or {})}
                    sent_role = True
            if "ttft_ms" not in rec and (rec["reasoning_chars"] or rec["content_chars"] or calls):
                rec["ttft_ms"] = round((time.monotonic() - t0) * 1000)
            send(chunk)
        self.wfile.write(b"data: [DONE]\n\n")
        rec.update(finish=finish, tool_calls=len(calls), usage=usage)


def check(base, model):
    """Smoke test against a running gateway."""
    def post(body):
        c = http.client.HTTPConnection(base.split("//")[1], timeout=600)
        c.request("POST", "/v1/chat/completions", json.dumps(body), {"Content-Type": "application/json"})
        return c.getresponse()

    tool = {"type": "function", "function": {
        "name": "get_weather", "description": "Current weather for a city.",
        "parameters": {"type": "object", "properties": {"city": {"type": "string"}}, "required": ["city"]}}}
    t, host = time.monotonic(), base.split("//")[1]
    while True:
        try:
            c = http.client.HTTPConnection(host, timeout=5)
            c.request("GET", "/health")
            if c.getresponse().status == 200:
                break
        except OSError:
            pass
        if time.monotonic() - t > 600:
            sys.exit("gateway or backend not up after 600s")
        time.sleep(2)
    print(f"ready      {time.monotonic() - t:5.1f}s")
    t = time.monotonic()
    r = post({"model": model, "reasoning_effort": "low", "tools": [tool],
              "messages": [{"role": "user", "content": "What's the weather in Paris? Use the tool."}]})
    reply = json.loads(r.read())
    if "choices" not in reply:
        print(f"tool call  {time.monotonic() - t:5.1f}s  FAIL  {reply.get('error', reply)}")
        sys.exit(1)
    msg = reply["choices"][0]["message"]
    calls = msg.get("tool_calls") or []
    print(f"tool call  {time.monotonic() - t:5.1f}s  {'ok' if calls else 'FAIL'}  {[c['function'] for c in calls] or msg}")
    t = time.monotonic()
    r = post({"model": model, "stream": True, "reasoning_effort": "none",
              "max_tokens": 512, "messages": [{"role": "user", "content": "Say hello in five words."}]})
    text, reasoning, finish = "", 0, None
    for line in r:
        if line.startswith(b"data: {"):
            chunk = json.loads(line[6:])
            if "error" in chunk:
                print(f"stream     {time.monotonic() - t:5.1f}s  FAIL  {chunk['error']}")
                sys.exit(1)
            if not chunk["choices"]:  # the usage chunk
                continue
            choice = chunk["choices"][0]
            text += choice["delta"].get("content") or ""
            reasoning += len(choice["delta"].get("reasoning_content") or "")
            finish = choice.get("finish_reason") or finish
    why = "" if text.strip() else f"  (finish={finish}, reasoning chars={reasoning})"
    print(f"stream     {time.monotonic() - t:5.1f}s  {'ok' if text.strip() else 'FAIL'}  {text.strip()!r}{why}")
    sys.exit(0 if calls and text.strip() else 1)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--listen", action="append", help="HOST:PORT, repeatable (default 127.0.0.1:8090)")
    ap.add_argument("--upstream", default="127.0.0.1:8091", help="the backend, HOST:PORT")
    ap.add_argument("--upstream-model", help="model name to send the backend")
    ap.add_argument("--model-name", default="local", help="name in /v1/models and replies")
    ap.add_argument("--log")
    ap.add_argument("--check", metavar="URL")
    a = ap.parse_args()
    if a.check:
        return check(a.check, a.model_name)
    uh, up = a.upstream.rsplit(":", 1)
    Handler.upstream, Handler.log_file = (uh, int(up)), a.log
    Handler.upstream_model, Handler.model_name = a.upstream_model, a.model_name
    first, *rest = [(h, int(p)) for h, p in (x.rsplit(":", 1) for x in a.listen or ["127.0.0.1:8090"])]
    for addr in rest:
        threading.Thread(target=serve, args=(addr, a.upstream), daemon=True).start()
    serve(first, a.upstream)


def serve(addr, upstream):
    # The container network's host address exists only while a container runs.
    waiting = False
    while True:
        try:
            srv = ThreadingHTTPServer(addr, Handler)
            break
        except OSError as e:
            if e.errno != errno.EADDRNOTAVAIL:
                raise
            if not waiting:
                print(f"gateway waiting for {addr[0]} (appears when a container starts)", file=sys.stderr, flush=True)
                waiting = True
            time.sleep(1)
    print(f"gateway on http://{addr[0]}:{addr[1]}/v1 -> backend {upstream}", file=sys.stderr, flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
