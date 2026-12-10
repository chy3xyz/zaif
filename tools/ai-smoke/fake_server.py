#!/usr/bin/env python3
"""Scriptable OpenAI/Anthropic compatible endpoint for offline zaif tests.

Usage: fake_server.py SCENARIO.json REQUEST_LOG.jsonl
Prints "PORT <n>" on stdout, then answers requests in scenario order.

Scenario file: {"responses": [...], "repeat_last": true}
Each response is one of:
  {"kind": "text",   "text": "..."}
  {"kind": "tool",   "calls": [{"name": "bash", "args": {...}}]}
  {"kind": "status", "status": 400, "body": "..."}
Any response may carry {"delay": 3} to hold the request open, and
{"usage": {"prompt_tokens": N}} to change the token counts it reports (the
budget tests burn a limit in one turn that way).
"""
import json
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

SCENARIO_PATH = sys.argv[1]
LOG_PATH = sys.argv[2]

with open(SCENARIO_PATH) as f:
    SCENARIO = json.load(f)
RESPONSES = SCENARIO.get("responses", [])
REPEAT = SCENARIO.get("repeat_last", True)
STATE = {"i": 0}
LOCK = threading.Lock()

USAGE = {"prompt_tokens": 300, "completion_tokens": 40, "total_tokens": 340,
         "prompt_tokens_details": {"cached_tokens": 128}}
# What the request being answered reports (a scripted response may override it).
CURRENT = dict(USAGE)


def adopt_usage(resp):
    global CURRENT
    u = dict(USAGE)
    override = resp.get("usage") or {}
    u.update(override)
    if "prompt_tokens_details" not in override:
        u["prompt_tokens_details"] = dict(USAGE["prompt_tokens_details"])
    u["total_tokens"] = u["prompt_tokens"] + u["completion_tokens"]
    CURRENT = u


def next_response():
    with LOCK:
        i = STATE["i"]
        STATE["i"] = i + 1
        if i < len(RESPONSES):
            return RESPONSES[i]
        if REPEAT and RESPONSES:
            return RESPONSES[-1]
        return {"kind": "text", "text": "scenario exhausted"}


def log_request(path, headers, body):
    entry = {"path": path, "headers": dict(headers), "body": body}
    with LOCK:
        with open(LOG_PATH, "a") as f:
            f.write(json.dumps(entry) + "\n")


def chat_completion(text=None, calls=None):
    message = {"role": "assistant", "content": text}
    if calls:
        message["tool_calls"] = [
            {"id": "call_%d" % i, "type": "function",
             "function": {"name": c.get("name", "bash"), "arguments": json.dumps(c.get("args", {}))}}
            for i, c in enumerate(calls)
        ]
    return {"id": "chatcmpl-smoke", "object": "chat.completion", "created": 0,
            "model": "deepseek-chat",
            "choices": [{"index": 0, "message": message,
                         "finish_reason": "tool_calls" if calls else "stop"}],
            "usage": CURRENT}


def chunk(delta, finish=None, usage=None):
    d = {"id": "chatcmpl-smoke", "object": "chat.completion.chunk", "created": 0,
         "model": "deepseek-chat",
         "choices": [{"index": 0, "delta": delta, "finish_reason": finish}]}
    if usage is not None:
        d["usage"] = usage
    return d


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def _body(self):
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length) if length else b"{}"
        try:
            return json.loads(raw.decode("utf-8"))
        except ValueError:
            return {}

    def _send(self, status, payload, ctype="application/json"):
        data = payload.encode("utf-8") if isinstance(payload, str) else json.dumps(payload).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _sse_start(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "close")
        self.end_headers()

    def _sse(self, obj, event=None):
        prefix = ("event: " + event + "\n") if event else ""
        self.wfile.write((prefix + "data: " + json.dumps(obj) + "\n\n").encode("utf-8"))
        self.wfile.flush()

    def do_POST(self):
        body = self._body()
        log_request(self.path, self.headers, body)
        resp = next_response()
        adopt_usage(resp)
        if resp.get("delay"):
            time.sleep(resp["delay"])
        if resp.get("kind") == "status":
            self._send(resp.get("status", 400), resp.get("body", "error"), "text/plain")
            return
        stream = body.get("stream") is True
        if self.path.endswith("/messages"):
            self._anthropic(resp, stream)
        else:
            self._chat(resp, stream)

    # -- OpenAI chat completions -------------------------------------------
    def _chat(self, resp, stream):
        calls = resp.get("calls")
        text = resp.get("text")
        if not stream:
            self._send(200, chat_completion(text, calls))
            return
        self._sse_start()
        self._sse(chunk({"role": "assistant", "content": ""}))
        if calls:
            for i, c in enumerate(calls):
                # A scenario may script an absurd index to check the client
                # drops it instead of growing its accumulator that far.
                idx = c.get("index", i)
                self._sse(chunk({"tool_calls": [{"index": idx, "id": "call_%d" % i,
                                                 "type": "function",
                                                 "function": {"name": c.get("name", "bash"), "arguments": ""}}]}))
                args = json.dumps(c.get("args", {}))
                for pos in range(0, len(args), 24):
                    self._sse(chunk({"tool_calls": [{"index": idx,
                                                     "function": {"arguments": args[pos:pos + 24]}}]}))
            self._sse(chunk({}, "tool_calls", CURRENT))
        else:
            for pos in range(0, len(text), 24):
                self._sse(chunk({"content": text[pos:pos + 24]}))
            self._sse(chunk({}, "stop", CURRENT))
        self.wfile.write(b"data: [DONE]\n\n")
        self.wfile.flush()

    # -- Anthropic messages -------------------------------------------------
    def _anthropic(self, resp, stream):
        calls = resp.get("calls")
        text = resp.get("text") or ""
        usage = {"input_tokens": CURRENT["prompt_tokens"], "output_tokens": CURRENT["completion_tokens"],
                 "cache_read_input_tokens": CURRENT["prompt_tokens_details"].get("cached_tokens", 0)}
        if not stream:
            content = [{"type": "tool_use", "id": "toolu_%d" % i, "name": c.get("name", "bash"),
                        "input": c.get("args", {})} for i, c in enumerate(calls or [])] or \
                      [{"type": "text", "text": text}]
            self._send(200, {"id": "msg_smoke", "type": "message", "role": "assistant",
                             "model": "claude-smoke", "content": content, "usage": usage,
                             "stop_reason": "tool_use" if calls else "end_turn"})
            return
        self._sse_start()
        self._sse({"type": "message_start",
                   "message": {"id": "msg_smoke", "type": "message", "role": "assistant",
                               "model": "claude-smoke", "content": [],
                               "stop_reason": None, "usage": usage}}, "message_start")
        if calls:
            for i, c in enumerate(calls):
                idx = c.get("index", i)
                self._sse({"type": "content_block_start", "index": idx,
                           "content_block": {"type": "tool_use", "id": "toolu_%d" % i,
                                             "name": c.get("name", "bash"), "input": {}}},
                          "content_block_start")
                args = json.dumps(c.get("args", {}))
                for pos in range(0, len(args), 24):
                    self._sse({"type": "content_block_delta", "index": idx,
                               "delta": {"type": "input_json_delta", "partial_json": args[pos:pos + 24]}},
                              "content_block_delta")
                self._sse({"type": "content_block_stop", "index": idx}, "content_block_stop")
            stop = "tool_use"
        else:
            self._sse({"type": "content_block_start", "index": 0,
                       "content_block": {"type": "text", "text": ""}}, "content_block_start")
            for pos in range(0, len(text), 24):
                self._sse({"type": "content_block_delta", "index": 0,
                           "delta": {"type": "text_delta", "text": text[pos:pos + 24]}},
                          "content_block_delta")
            self._sse({"type": "content_block_stop", "index": 0}, "content_block_stop")
            stop = "end_turn"
        self._sse({"type": "message_delta", "delta": {"stop_reason": stop, "stop_sequence": None},
                   "usage": {"output_tokens": CURRENT["completion_tokens"]}}, "message_delta")
        self._sse({"type": "message_stop"}, "message_stop")


def main():
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.daemon_threads = True
    sys.stdout.write("PORT %d\n" % server.server_port)
    sys.stdout.flush()
    server.serve_forever()


if __name__ == "__main__":
    main()
