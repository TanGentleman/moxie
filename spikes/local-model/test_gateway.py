"""gateway.py against a fake backend that answers like oMLX: the model's
markup already parsed into reasoning_content, content and tool_calls."""
import contextlib
import http.client
import io
import json
import os
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import gateway

CALL = {"id": "call_1", "type": "function",
        "function": {"name": "get_weather", "arguments": '{"city": "Paris"}'}}
USAGE = {"prompt_tokens": 5, "completion_tokens": 9, "total_tokens": 14}


def keepalive(model):
    return {"id": "c1", "object": "chat.completion.chunk", "created": 1, "model": model,
            "choices": [{"index": 0, "delta": {"role": "assistant", "content": ""}, "finish_reason": None}]}


def chunk(delta, finish=None):
    return {"id": "c1", "object": "chat.completion.chunk", "created": 1, "model": "inkling-2-mini",
            "choices": [{"index": 0, "delta": delta, "finish_reason": finish}]}


class Fake(BaseHTTPRequestHandler):
    seen = []

    def log_message(self, *a):
        pass

    def do_GET(self):
        self.send_response(200)
        self.end_headers()

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        Fake.seen.append(body)
        Fake.auth = self.headers.get("Authorization")
        tools = bool(body.get("tools"))
        if body.get("messages") == ["prefill400"]:  # the same refusal, before any reply has started
            raw = json.dumps({"type": "error", "error": {"message": "prompt too large", "type": "invalid_request_error",
                                                         "omlx_code": "prefill_memory_aborted"}}).encode()
            self.send_response(400)
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            return self.wfile.write(raw)
        self.send_response(200)
        if not body.get("stream"):
            msg = {"role": "assistant", "content": None if tools else "Hello there",
                   "reasoning_content": "Need weather." if tools else "hm"}
            if tools:
                msg["tool_calls"] = [CALL]
            data = {"model": body["model"], "usage": USAGE,
                    "choices": [{"index": 0, "message": msg, "finish_reason": "tool_calls" if tools else "stop"}]}
            if body.get("messages") == ["fail"]:
                data = {"error": {"message": "out of memory", "type": "server_error", "param": None, "code": None}}
            if body.get("messages") == ["prefill"]:  # oMLX's memory-guard refusal, after keepalives
                data = {"type": "error", "error": {"message": "prompt too large", "type": "invalid_request_error",
                                                   "param": None, "code": "prefill_memory_exceeded",
                                                   "omlx_code": "prefill_memory_exceeded"}}
            # oMLX sends spaces ahead of a slow reply's JSON.
            raw = b"  " + json.dumps(data).encode()
            if body.get("messages") == ["garbage"]:
                raw = b"<html>no</html>"
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            return self.wfile.write(raw)
        self.end_headers()

        def send(obj):
            self.wfile.write(b"data: " + json.dumps(obj).encode() + b"\n\n")

        self.wfile.write(b": keep-alive\n\n")  # oMLX's other keepalive, an SSE comment
        send(keepalive(body["model"]))
        send(chunk({"role": "assistant"}))  # oMLX's first chunk carries only the role
        if body.get("messages") == ["prefill"]:
            send({"type": "error", "error": {"message": "prompt too large", "type": "invalid_request_error",
                                             "omlx_code": "prefill_memory_exceeded"}})
            self.wfile.write(b"data: [DONE]\n\n")
            return
        if body.get("messages") == ["fail"]:
            send({"error": {"message": "boom", "type": "server_error"}})
            self.wfile.write(b"data: [DONE]\n\n")
            return
        for t in ("Need ", "weather."):
            send(chunk({"reasoning_content": t}))
        send(keepalive(body["model"]))
        if tools:
            send(chunk({"tool_calls": [{"index": 0, **CALL}]}))
        else:
            for t in ("Hello", " there"):
                send(chunk({"content": t}))
        send(chunk({}, "tool_calls" if tools else "stop"))
        if (body.get("stream_options") or {}).get("include_usage"):
            send({"id": "c1", "object": "chat.completion.chunk", "created": 1, "model": "x",
                  "choices": [], "usage": USAGE})
        self.wfile.write(b"data: [DONE]\n\n")


def serve(handler):
    s = ThreadingHTTPServer(("127.0.0.1", 0), handler)
    threading.Thread(target=s.serve_forever, daemon=True).start()
    return s.server_address[1]


class T(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        handler = type("H", (gateway.Handler,), {"upstream": ("127.0.0.1", serve(Fake)),
                                                 "model_name": "inkling-2-mini", "backend_key": "k1"})
        cls.handler, cls.port = handler, serve(handler)

    def post(self, path, body, headers=None):
        c = http.client.HTTPConnection("127.0.0.1", self.port)
        c.request("POST", path, json.dumps(body), {"Content-Type": "application/json", **(headers or {})})
        return c.getresponse()

    def logged(self, *bodies):
        with tempfile.TemporaryDirectory() as d:
            self.handler.log_file = os.path.join(d, "requests.jsonl")
            try:
                for body, headers in bodies:
                    self.post("/api/v1/chat/completions", body, headers).read()
                # The gateway logs after the reply has gone out.
                for _ in range(100):
                    with open(self.handler.log_file) as f:
                        text = f.read()
                    if text.count("\n") >= len(bodies):
                        break
                    time.sleep(0.02)
            finally:
                self.handler.log_file = None
        return text, [json.loads(l) for l in text.splitlines()]

    def test_log_has_session_not_text(self):
        text, recs = self.logged(*[
            ({"stream": True, "messages": [{"role": "user", "content": "SECRET-PROMPT"}]},
             {"x-session-id": sid} if sid else {})
            for sid in ("0198c5a2-7d1e-7abc-9def-0123456789ab", "bad id\"x", "a" * 129, None)])
        self.assertEqual([r.get("session") for r in recs],
                         ["0198c5a2-7d1e-7abc-9def-0123456789ab", None, None, None])
        self.assertNotIn("SECRET-PROMPT", text)
        self.assertNotIn("Hello", text)
        for r in recs:
            self.assertIn("ttft_ms", r)
            self.assertEqual((r["finish"], r["usage"], r["reasoning_chars"], r["content_chars"]),
                             ("stop", USAGE, len("Need weather."), len("Hello there")))

    def test_tool_call_whole(self):
        r = self.post("/api/v1/chat/completions", {"model": "client/name", "tools": [{}],
                      "reasoning": {"effort": "low"}, "provider": {}, "messages": []})
        d = json.loads(r.read())
        c = d["choices"][0]
        self.assertEqual(c["finish_reason"], "tool_calls")
        self.assertEqual(c["message"]["reasoning_content"], "Need weather.")
        self.assertEqual(c["message"]["reasoning"], "Need weather.")
        self.assertIsNone(c["message"]["content"])
        self.assertEqual(c["message"]["tool_calls"], [CALL])
        self.assertEqual(d["model"], "client/name")
        up = Fake.seen[-1]
        self.assertEqual(up["reasoning_effort"], "low")
        for k in ("provider", "reasoning", "chat_template_kwargs", "stream_options"):
            self.assertNotIn(k, up)
        self.assertEqual(up["model"], "inkling-2-mini")
        self.assertEqual(Fake.auth, "Bearer k1")

    def test_effort(self):
        for body, want in (({"reasoning_effort": "high"}, "high"), ({"reasoning": {"effort": "none"}}, "none"),
                           ({"reasoning": {"effort": "bogus"}}, None), ({}, None)):
            self.post("/v1/chat/completions", {"messages": [], **body}).read()
            self.assertEqual(Fake.seen[-1].get("reasoning_effort"), want, body)

    def test_stream(self):
        for body, want in (({"tools": [{}]}, "tool_calls"), ({}, "stop")):
            r = self.post("/v1/chat/completions", {"model": "client/name", "stream": True, "messages": [],
                                                   "stream_options": {"include_usage": True}, **body})
            chunks = [json.loads(l[6:]) for l in r if l.startswith(b"data: {")]
            with_choices = [c for c in chunks if c["choices"]]
            deltas = [c["choices"][0]["delta"] for c in with_choices]
            self.assertEqual(deltas[0], {"role": "assistant", "reasoning_content": "Need ", "reasoning": "Need "})
            self.assertEqual(["role" in d for d in deltas].count(True), 1)  # keepalives are not chunks
            self.assertTrue(all(c["model"] == "client/name" for c in chunks))
            self.assertEqual(with_choices[-1]["choices"][0]["finish_reason"], want)
            self.assertEqual(chunks[-1]["usage"], USAGE)
            self.assertEqual("".join(d.get("reasoning") or "" for d in deltas), "Need weather.")
            text = "".join(d.get("content") or "" for d in deltas)
            calls = [t for d in deltas for t in d.get("tool_calls", [])]
            self.assertEqual(text, "" if calls else "Hello there")
            self.assertEqual([c["function"]["name"] for c in calls], ["get_weather"] if body else [])
            self.assertEqual(Fake.seen[-1]["stream_options"], {"include_usage": True})

    def test_keepalives_reach_the_client_as_comments(self):
        r = self.post("/v1/chat/completions", {"stream": True, "messages": []})
        lines = [l for l in r.read().split(b"\n\n") if l]
        # The comment, two empty-delta chunks, and the role-only chunk.
        self.assertEqual(lines.count(b": keep-alive"), 4)
        self.assertEqual(lines[0], b": keep-alive")  # before the first token, while the prompt is read

    def test_memory_refusal_reads_as_too_long(self):
        """Pi compacts on an error saying the prompt is too long, and stops on others."""
        want = "Prompt is too long for the memory this Mac has left: prompt too large"
        r = self.post("/v1/chat/completions", {"messages": ["prefill"]})
        self.assertEqual((r.status, json.loads(r.read())["error"]["message"]), (400, want))
        r = self.post("/v1/chat/completions", {"messages": ["prefill400"]})
        self.assertEqual((r.status, json.loads(r.read())["error"]["message"]), (400, want))
        r = self.post("/v1/chat/completions", {"stream": True, "messages": ["prefill"]})
        errors = [json.loads(l[6:])["error"] for l in r if l.startswith(b"data: {") and b'"error"' in l]
        self.assertEqual([e["message"] for e in errors], [want])
        r = self.post("/v1/chat/completions", {"messages": ["fail"]})
        self.assertEqual(json.loads(r.read())["error"]["message"], "out of memory")  # other errors as they are

    def test_usage_chunk_only_when_asked(self):
        r = self.post("/v1/chat/completions", {"stream": True, "messages": []})
        chunks = [json.loads(l[6:]) for l in r if l.startswith(b"data: {")]
        self.assertTrue(all(c["choices"] for c in chunks))
        self.assertEqual(Fake.seen[-1]["stream_options"], {"include_usage": True})
        _, recs = self.logged(({"stream": True, "messages": []}, {}))
        self.assertEqual(recs[0]["usage"], USAGE)  # still logged

    def test_backend_errors_reach_the_client_and_log(self):
        text, recs = self.logged(({"stream": True, "messages": ["fail"]}, {}), ({"messages": ["fail"]}, {}),
                                 ({"messages": ["garbage"]}, {}))
        self.assertIn("boom", recs[0]["error"])
        self.assertEqual((recs[1]["status"], recs[2]["status"]), (500, 502))
        self.assertIn("out of memory", recs[1]["error"])
        r = self.post("/v1/chat/completions", {"stream": True, "messages": ["fail"]})
        self.assertIn(b'"boom"', r.read())
        # Sent after the backend's 200: the gateway gives it a status.
        r = self.post("/v1/chat/completions", {"messages": ["fail"]})
        self.assertEqual(r.status, 500)
        self.assertEqual(json.loads(r.read())["error"]["message"], "out of memory")
        r = self.post("/v1/chat/completions", {"messages": ["prefill"]})
        self.assertEqual(r.status, 400)  # its type, not its string code, gives the status
        self.assertEqual(json.loads(r.read())["error"]["code"], "prefill_memory_exceeded")
        r = self.post("/v1/chat/completions", {"messages": ["garbage"]})
        self.assertEqual(r.status, 502)
        self.assertIn("backend reply", json.loads(r.read())["error"]["message"])

    def test_get(self):
        c = http.client.HTTPConnection("127.0.0.1", self.port)
        for p, code in (("/health", 200), ("/api/v1/models", 200), ("/api/v1/key", 200), ("/x", 404)):
            c.request("GET", p)
            r = c.getresponse()
            body = json.loads(r.read())
            self.assertEqual(r.status, code, p)
            if p.endswith("models"):
                self.assertEqual(body["data"][0]["id"], "inkling-2-mini")
                self.assertNotIn("context_length", body["data"][0])  # no limit given
        self.handler.context = 65536
        try:
            c.request("GET", "/api/v1/models")
            self.assertEqual(json.loads(c.getresponse().read())["data"][0]["context_length"], 65536)
        finally:
            self.handler.context = None

    def check(self, port):
        out = io.StringIO()
        with contextlib.redirect_stdout(out), self.assertRaises(SystemExit) as e:
            gateway.check(f"http://127.0.0.1:{port}", "inkling-2-mini")
        return e.exception.code, out.getvalue()

    def test_check(self):
        code, out = self.check(self.port)
        self.assertEqual(code, 0, out)
        self.assertIn("'Hello there'", out)

        class Failing(Fake):
            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                body["messages"] = ["fail"]
                data = json.dumps(body).encode()
                c = http.client.HTTPConnection("127.0.0.1", T.port)
                c.request("POST", "/v1/chat/completions", data, {"Content-Type": "application/json"})
                r = c.getresponse()
                raw = r.read()
                self.send_response(r.status)
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)
        code, out = self.check(serve(Failing))
        self.assertEqual(code, 1)
        self.assertIn("FAIL  {'message': 'out of memory'", out)

    def test_health_follows_the_backend(self):
        def backend(status, loaded):
            class B(Fake):
                def do_GET(self):
                    body = json.dumps({"status": "x", "engine_pool": {"loaded_count": loaded}}).encode()
                    self.send_response(status)
                    self.end_headers()
                    self.wfile.write(body)
            return serve(B)
        # 503 while oMLX preloads; a failed preload is 200 with nothing loaded.
        for status, loaded, want, state in ((503, 0, 503, "loading"), (200, 1, 200, "ok"), (200, 0, 500, "failed")):
            h = type("H", (gateway.Handler,), {"upstream": ("127.0.0.1", backend(status, loaded))})
            c = http.client.HTTPConnection("127.0.0.1", serve(h))
            c.request("GET", "/health")
            r = c.getresponse()
            self.assertEqual((r.status, json.loads(r.read())["status"]), (want, state))
        self.assertEqual(gateway.backend_health(("127.0.0.1", 1)), "loading")  # nothing listening


if __name__ == "__main__":
    unittest.main()
