#!/usr/bin/env python3
"""Offline smoke tests for zaif: the real binary against a fake provider.

No network and no API key: every request goes to tools/ai-smoke/fake_server.py,
which replays a scripted conversation. Covers the behaviours that live-model
testing kept regressing:

  basic      tool round-trip, transcript, result.md, meter, workdir in prompt
  image      a provider rejecting an image is stripped and the run continues
  anthropic  Messages API wire shape (headers, tool_use/tool_result, system)
  config     a new session inherits the shared config at the AI dir root
  lock       a second process on the same session exits with "busy"
  resume     max_turns exit code, then the next run continues the task
  elapsed    a resumed run reports its own duration, not the session age
  budget     --max-cost stops before the next request and a raised limit resumes
  session-name  a name that would escape the AI directory is rejected
  session-rm --list --json shape, then --rm busy, missing, traversal and removal
  project    AGENTS.md reaches the prompt from a subdirectory, and how to skip it
  interrupt  Ctrl+C kills the running command, keeps the transcript, exits 130
  overflow   a "too long" rejection drops the oldest turns and retries once
  changes    result.md lists the files a task added, modified and removed
  stats      --stats and --stats --json agree with --list --json
  bad-numbers  absurd tool indexes and negative usage counts are neutralised
  session-perms  session files are owner-only; a lock that cannot be opened is not ignored
  big-output  a megabyte-sized command output is trimmed without reading it whole
  web        the browser gateway: page, assets, token gating, a terminal over a WebSocket
  host       tmux select-pane and zeg rename-pane get the pane id and the meter title
  repl-new   a session that has never run opens the REPL instead of refusing
  autocli    the prompt teaches autocli only when it is installed
  zcli       the prompt notes zcli only when installed, with wording for a zcli project
  queue      provider queue: no API call, a request file and a reply file answer the turn
  skills     skills_dir and project_skills_dir reach the prompt; zaif skills lists and checks
  probe      a request to an unreachable endpoint fails inside the connect budget
  persona    the session persona.md reaches the system prompt; persona_file overrides it
  memory     the memory index and its notes reach the prompt; memory_dir overrides it
  recall     zaif recall: ranked line snippets across memory, notes, transcript, life log and result.md
  facet      a named persona facet replaces persona.md and shares one memory store
  facet-switch  --facet overrides one run only; REPL /facet switches, persists and rebuilds the prompt
  log        the life log: one JSON line per finished task and `zaif log`
  commands   the command registry remembers successful bash commands and names them in the prompt
  migrate    an old-style session gains format version 1, a backup and a matching sha; --dry-run/--check write nothing
  export     a session archive round-trips to a new AI directory, lists, runs again, refuses collisions and traversal
  attach     a second terminal attaches to a running REPL over its local socket
  capabilities  the effective capability summary: sandbox none, workdir, limits, env filter, web, attach
  sandbox     the bash sandbox: workspace writes stay in bounds, read-only denies writes
  guard      the instruction guard: a bash call that writes a skill is warned about and listed by zaif guard
  release    tools/release.sh builds a named target's archive, layout and sha256
  install    install.sh: target detection for four hosts, dry-run URLs, a checksum-verified install
  provider-options  temperature, max_tokens and extra_headers reach both provider bodies
  tool-priming  built-in usage hints and Makefile/package.json commands reach the prompt
  hooks      pre_bash blocks a command with its output, post_bash appends its output and env, timeout
  mcp        the MCP bridge: list/call a stdio server over JSON-RPC and the prompt note

Usage: python3 tools/ai-smoke/run.py [--keep] [--case-timeout=SECONDS] [case ...]
"""
import glob
import hashlib
import io
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tarfile
import tempfile
import threading
import time


class CaseTimeout(Exception):
    """A case ran longer than the watchdog allows."""


def _on_alarm(signum, frame):
    raise CaseTimeout("watchdog")


def run_case(fn, root, seconds):
    """Run one case with a deadline.

    A case that hangs would otherwise hold a CI runner for hours; the alarm
    interrupts the blocking call, and the caller reports which case it was.
    """
    previous = signal.signal(signal.SIGALRM, _on_alarm)
    signal.alarm(seconds)
    try:
        return fn(root)
    finally:
        signal.alarm(0)
        signal.signal(signal.SIGALRM, previous)

import web_client

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
ZAIF = os.environ.get("ZAIF_BIN") or os.path.join(REPO, "zig-out", "bin", "zaif")
FAKE = os.path.join(HERE, "fake_server.py")
METER = re.compile(r"\[harness\] turn (\d+) \| context (\d+) tokens \| .* ([0-9.]+) min elapsed")

failures = []
servers = []


def check(name, cond, detail=""):
    if cond:
        print("  ok   %s" % name)
    else:
        print("  FAIL %s %s" % (name, detail))
        failures.append(name)


def start_server(root, name, responses, repeat_last=True):
    scenario = os.path.join(root, "scenario-%s.json" % name)
    log = os.path.join(root, "requests-%s.jsonl" % name)
    if os.path.exists(log):
        os.remove(log)
    with open(scenario, "w") as f:
        json.dump({"responses": responses, "repeat_last": repeat_last}, f)
    proc = subprocess.Popen([sys.executable, FAKE, scenario, log],
                            stdout=subprocess.PIPE, text=True)
    line = proc.stdout.readline().strip()
    port = int(line.split()[1])
    servers.append(proc)
    return proc, port, log


def requests_of(log):
    if not os.path.exists(log):
        return []
    with open(log) as f:
        return [json.loads(line) for line in f if line.strip()]


def system_text(body):
    if isinstance(body.get("system"), str):
        return body["system"]
    for m in body.get("messages", []):
        if m.get("role") == "system":
            return m.get("content") or ""
    return ""


class Env:
    def __init__(self, root, name):
        self.root = root
        self.ai = os.path.join(root, "ai")
        self.session = name
        self.dir = os.path.join(self.ai, name)
        self.path_prepend = None
        os.makedirs(self.dir, exist_ok=True)

    def shared_config(self, port, **extra):
        cfg = {"model": "deepseek-chat", "api_base": "http://127.0.0.1:%d/v1" % port,
               "api_key_env": "SMOKE_KEY"}
        cfg.update(extra)
        with open(os.path.join(self.ai, "config.json"), "w") as f:
            json.dump(cfg, f)

    def config(self, **cfg):
        with open(os.path.join(self.dir, "config.json"), "w") as f:
            json.dump(cfg, f)

    def env(self):
        e = dict(os.environ)
        e["ZAIF_AI_DIR"] = self.ai
        e["SMOKE_KEY"] = "smoke-key"
        if self.path_prepend:
            e["PATH"] = self.path_prepend + os.pathsep + e.get("PATH", "")
        return e

    def run(self, prompt, workdir, extra=(), timeout=90, background=False):
        cmd = [ZAIF, "-p", prompt, "--session", self.session, "--workdir", workdir] + list(extra)
        if background:
            return subprocess.Popen(cmd, env=self.env(), cwd=workdir,
                                    stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        return subprocess.run(cmd, env=self.env(), cwd=workdir, capture_output=True,
                              text=True, timeout=timeout)

    def cli(self, *args, timeout=60):
        return subprocess.run([ZAIF, *args], env=self.env(), capture_output=True,
                              text=True, timeout=timeout)

    def transcript(self):
        with open(os.path.join(self.dir, "transcript.json")) as f:
            doc = json.load(f)
        return doc["items"] if isinstance(doc, dict) else doc

    def meta(self):
        with open(os.path.join(self.dir, "state", "meta.json")) as f:
            return json.load(f)

    def result(self):
        with open(os.path.join(self.dir, "log", "result.md")) as f:
            return f.read()


def _make_reply(kind, msg):
    """Build an OpenAI chat-completions reply body for one queued answer."""
    if kind == "tool":
        calls = []
        for i, c in enumerate(msg.get("calls", [])):
            calls.append({"id": "call_%d" % i, "type": "function",
                          "function": {"name": c["name"], "arguments": json.dumps(c.get("args", {}))}})
        message = {"role": "assistant", "content": None, "tool_calls": calls}
        finish = "tool_calls"
    else:
        message = {"role": "assistant", "content": msg.get("text", "")}
        finish = "stop"
    return {"id": "chatcmpl-q", "object": "chat.completion", "model": "queue",
            "choices": [{"index": 0, "message": message, "finish_reason": finish}],
            "usage": {"prompt_tokens": 0, "completion_tokens": 0, "total_tokens": 0}}

def build_reply(qdir, replies):
    """Answer queued requests like the local agent the queue provider is for."""
    answered = 0
    deadline = time.monotonic() + 45
    while answered < len(replies) and time.monotonic() < deadline:
        for path in sorted(glob.glob(os.path.join(qdir, "*.request.json"))):
            rid = os.path.basename(path)[:-len(".request.json")]
            reply = os.path.join(qdir, rid + ".reply.json")
            if os.path.exists(reply):
                continue
            try:
                with open(path) as f:
                    json.load(f)
            except (OSError, ValueError):
                continue
            kind = replies[min(answered, len(replies) - 1)]
            tmp = reply + ".tmp"
            with open(tmp, "w") as f:
                json.dump(_make_reply(kind.get("kind"), kind), f)
            os.replace(tmp, reply)
            answered += 1
            if answered >= len(replies):
                break
        time.sleep(0.05)

def case_basic(root):
    print("basic")
    env = Env(root, "basic")
    work = os.path.join(root, "work-basic")
    os.makedirs(work, exist_ok=True)
    marker = os.path.join(work, "marker.txt")
    _, port, log = start_server(root, "basic", [
        {"kind": "tool", "calls": [{"name": "bash", "args": {
            "command": "printf hello > marker.txt && echo tool-ran", "description": "write marker"}}]},
        {"kind": "text", "text": "all done"},
    ])
    env.shared_config(port)
    proc = env.run("Run the bash step, then report.", work)
    check("exit 0", proc.returncode == 0, proc.stderr[-300:])
    check("bash tool really ran", os.path.exists(marker) and open(marker).read() == "hello")
    check("result.md carries the answer and meter",
          "all done" in env.result() and METER.search(env.result()) is not None)
    items = env.transcript()
    roles = [i.get("role") for i in items
             if "[harness] turn " not in json.dumps(i.get("content"))]
    check("transcript keeps user/assistant/tool turns",
          roles == ["user", "assistant", "tool", "assistant"], roles)
    meters = [i for i in items if "[harness] turn " in json.dumps(i.get("content"))]
    check("one meter line per turn", len(meters) == 2, len(meters))
    reqs = requests_of(log)
    check("two provider calls (tool turn then answer)", len(reqs) == 2, len(reqs))
    system = reqs[0]["body"]["messages"][0]
    check("system prompt names the working directory",
          system["role"] == "system" and work in system["content"])
    tool_reply = json.dumps(reqs[1]["body"])
    check("tool output is fed back to the model", "tool-ran" in tool_reply)
    check("usage is metered", env.meta()["input_tokens"] > 0 and env.meta()["cost_usd"] > 0,
          env.meta().get("cost_usd"))
    return env


def case_image(root):
    print("image")
    env = Env(root, "image")
    work = os.path.join(root, "work-image")
    os.makedirs(work, exist_ok=True)
    png = os.path.join(work, "px.png")
    with open(png, "wb") as f:
        f.write(bytes.fromhex("89504e470d0a1a0a0000000d4948445200000001000000010806000000"
                              "1f15c4890000000d4944415478da63f8cfc0f01f00050001ffabce36890000000049454e44ae426082"))
    _, port, log = start_server(root, "image", [
        {"kind": "status", "status": 400, "body": json.dumps(
            {"error": {"message": "invalid image_url: unsupported content type"}})},
        {"kind": "text", "text": "the image was rejected"},
    ])
    env.shared_config(port)
    proc = env.run("Look at this image.", work, extra=["-i", png])
    check("exit 0 after the rejection", proc.returncode == 0, proc.stderr[-300:])
    text = json.dumps(env.transcript())
    check("transcript records the removal", "removed" in text and "input_image" not in text)
    reqs = requests_of(log)
    check("a retry without the image followed", len(reqs) >= 2 and "image_url" not in json.dumps(reqs[-1]["body"]))


def case_anthropic(root):
    print("anthropic")
    env = Env(root, "anthropic")
    work = os.path.join(root, "work-anthropic")
    os.makedirs(work, exist_ok=True)
    marker = os.path.join(work, "anthropic.txt")
    _, port, log = start_server(root, "anthropic", [
        {"kind": "tool", "calls": [{"name": "bash", "args": {
            "command": "printf anthropic > anthropic.txt; echo ok", "description": "write file"}}]},
        {"kind": "text", "text": "anthropic path ok"},
    ])
    env.shared_config(port, provider="anthropic", api_base="http://127.0.0.1:%d" % port)
    proc = env.run("Run the bash step, then report.", work)
    check("exit 0", proc.returncode == 0, proc.stderr[-300:])
    check("bash tool ran on the anthropic path", os.path.exists(marker))
    reqs = requests_of(log)
    check("Messages API endpoint used", all(r["path"].endswith("/v1/messages") for r in reqs), reqs[0]["path"])
    headers = {k.lower(): v for k, v in reqs[0]["headers"].items()}
    check("anthropic headers", headers.get("x-api-key") == "smoke-key"
          and headers.get("anthropic-version") == "2023-06-01", headers.get("anthropic-version"))
    body = reqs[0]["body"]
    check("system is a top-level field", isinstance(body.get("system"), str) and body["system"])
    second = json.dumps(reqs[1]["body"])
    check("tool_use is answered with tool_result", "tool_result" in second and "toolu_0" in second)


def case_tools(root):
    print("tools")
    env = Env(root, "tools")
    work = os.path.join(root, "work-tools")
    bindir = os.path.join(root, "bin-tools")
    os.makedirs(work, exist_ok=True)
    os.makedirs(bindir, exist_ok=True)
    probe = os.path.join(bindir, "zaif-smoke-probe")
    with open(probe, "w") as f:
        f.write("#!/bin/sh\necho probe\n")
    os.chmod(probe, 0o755)
    env.path_prepend = bindir
    _, port, log = start_server(root, "tools", [{"kind": "text", "text": "ok"}])
    env.shared_config(port)
    env.config(model="deepseek-chat", api_base="http://127.0.0.1:%d/v1" % port,
               api_key_env="SMOKE_KEY", provider="openai-chat",
               extra_tools=["zaif-smoke-probe=does the probe thing", "zaif-smoke-absent"])
    proc = env.run("Say ok.", work)
    check("exit 0", proc.returncode == 0, proc.stderr[-300:])
    system = system_text(requests_of(log)[0]["body"])
    check("configured tool is advertised", "zaif-smoke-probe" in system)
    check("absent tool is not advertised", "zaif-smoke-absent" not in system, system[:200])
    check("the tool list stays one sentence", "bash also has:" in system)
    check("hint is shown next to the command", "zaif-smoke-probe (does the probe thing)" in system)


def case_escalate(root):
    print("escalate")
    env = Env(root, "escalate")
    work = os.path.join(root, "work-escalate")
    bindir = os.path.join(root, "bin-escalate")
    os.makedirs(work, exist_ok=True)
    os.makedirs(bindir, exist_ok=True)
    probe = os.path.join(bindir, "zedit")
    with open(probe, "w") as f:
        f.write("#!/bin/sh\nexit 0\n")
    os.chmod(probe, 0o755)
    env.path_prepend = bindir
    _, port, log = start_server(root, "escalate", [
        {"kind": "tool", "calls": [{"name": "bash", "args": {"command": "exit 3"}}]},
        {"kind": "tool", "calls": [{"name": "bash", "args": {"command": "exit 3"}}]},
        {"kind": "text", "text": "gave up"},
    ])
    env.shared_config(port)
    env.config(model="deepseek-chat", provider="openai-chat",
               api_base="http://127.0.0.1:%d/v1" % port, api_key_env="SMOKE_KEY",
               extra_tools=["zedit=exact replace"])
    proc = env.run("Try the command.", work)
    check("exit 0", proc.returncode == 0, proc.stderr[-300:])
    body = json.dumps(requests_of(log)[-1]["body"])
    check("the same command failing twice triggers the nudge", "that command failed twice" in body)
    check("the nudge names the installed tool", "zedit" in body)

    env2 = Env(root, "escalate-ok")
    _, port2, log2 = start_server(root, "escalate-ok", [
        {"kind": "tool", "calls": [{"name": "bash", "args": {"command": "true"}}]},
        {"kind": "tool", "calls": [{"name": "bash", "args": {"command": "true"}}]},
        {"kind": "text", "text": "done"},
    ])
    env2.shared_config(port2)
    env2.config(model="deepseek-chat", provider="openai-chat",
                api_base="http://127.0.0.1:%d/v1" % port2, api_key_env="SMOKE_KEY",
                extra_tools=["zedit=exact replace"])
    env2.path_prepend = bindir
    proc2 = env2.run("Run the command.", work)
    body2 = json.dumps(requests_of(log2)[-1]["body"])
    check("successful commands stay quiet", proc2.returncode == 0 and "that command failed twice" not in body2)

    env3 = Env(root, "escalate-mixed")
    _, port3, log3 = start_server(root, "escalate-mixed", [
        {"kind": "tool", "calls": [{"name": "bash", "args": {"command": "exit 3"}}]},
        {"kind": "tool", "calls": [{"name": "bash", "args": {"command": "exit 4"}}]},
        {"kind": "tool", "calls": [{"name": "bash", "args": {"command": "exit 5"}}]},
        {"kind": "text", "text": "gave up"},
    ])
    env3.shared_config(port3)
    env3.config(model="deepseek-chat", provider="openai-chat",
                api_base="http://127.0.0.1:%d/v1" % port3, api_key_env="SMOKE_KEY",
                extra_tools=["zedit=exact replace"])
    env3.path_prepend = bindir
    proc3 = env3.run("Try the commands.", work)
    body3 = json.dumps(requests_of(log3)[-1]["body"])
    check("three different failures stay quiet", proc3.returncode == 0 and "that command failed twice" not in body3)

def case_compact(root):
    print("compact")
    env = Env(root, "compact")
    work = os.path.join(root, "work-compact")
    os.makedirs(work, exist_ok=True)
    _, port, log = start_server(root, "compact", [
        {"kind": "tool", "calls": [{"name": "bash", "args": {"command": "seq 1 4000"}}]},
        {"kind": "text", "text": "done"},
    ])
    env.shared_config(port)
    env.config(model="deepseek-chat", provider="openai-chat",
               api_base="http://127.0.0.1:%d/v1" % port, api_key_env="SMOKE_KEY",
               compact_over_tokens=100, compact_after_turns=0)
    proc = env.run("Print a lot, then report.", work)
    check("exit 0", proc.returncode == 0, proc.stderr[-300:])
    body = json.dumps(requests_of(log)[-1]["body"])
    check("pressure triggers elision", "elided to save context" in body)

    env2 = Env(root, "compact-off")
    _, port2, log2 = start_server(root, "compact-off", [
        {"kind": "tool", "calls": [{"name": "bash", "args": {"command": "seq 1 4000"}}]},
        {"kind": "text", "text": "done"},
    ])
    env2.shared_config(port2)
    env2.config(model="deepseek-chat", provider="openai-chat",
                api_base="http://127.0.0.1:%d/v1" % port2, api_key_env="SMOKE_KEY")
    proc2 = env2.run("Print a lot, then report.", work)
    body2 = json.dumps(requests_of(log2)[-1]["body"])
    check("no threshold means no elision", proc2.returncode == 0 and "elided to save context" not in body2)

def make_png(path, w, h):
    import struct
    import zlib

    def chunk(tag, data):
        return (struct.pack(">I", len(data)) + tag + data
                + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF))

    row = b"\x00" + b"\xff\xff\xff" * w
    png = (b"\x89PNG\r\n\x1a\n"
           + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
           + chunk(b"IDAT", zlib.compress(row * h))
           + chunk(b"IEND", b""))
    with open(path, "wb") as f:
        f.write(png)


def case_resize(root):
    print("resize")
    env = Env(root, "resize")
    work = os.path.join(root, "work-resize")
    os.makedirs(work, exist_ok=True)
    big = os.path.join(work, "big.png")
    make_png(big, 1200, 1200)
    _, port, _ = start_server(root, "resize", [{"kind": "text", "text": "ok"}])
    env.shared_config(port)
    env.config(model="deepseek-chat", provider="openai-chat",
               api_base="http://127.0.0.1:%d/v1" % port, api_key_env="SMOKE_KEY",
               image_max_pixels=100_000)
    proc = env.run("Describe the image.", work, extra=["-i", big])
    text = json.dumps(env.transcript())
    resized = "resized from 1200x1200" in text
    no_tool = "no image tool is installed" in text
    check("oversized image is shrunk or reported", proc.returncode == 0 and (resized or no_tool), text[:200])

def case_repl(root):
    print("repl")
    env = Env(root, "repl")
    work = os.path.join(root, "work-repl")
    os.makedirs(work, exist_ok=True)
    _, port, _ = start_server(root, "repl", [{"kind": "text", "text": "ok"}])
    env.shared_config(port)
    env.config(model="deepseek-chat", provider="openai-chat",
               api_base="http://127.0.0.1:%d/v1" % port, api_key_env="SMOKE_KEY")
    with open(os.path.join(env.dir, "transcript.json"), "w") as f:
        json.dump({"items": [{"role": "user", "content": "hi"},
                              {"role": "assistant", "content": "ok"}]}, f)
    os.makedirs(os.path.join(env.dir, "state"), exist_ok=True)
    with open(os.path.join(env.dir, "state", "meta.json"), "w") as f:
        json.dump({"version": "0.1", "turn": 1, "saved_len": 2}, f)
    proc = subprocess.run([ZAIF, "--session", "repl"], cwd=work, env=env.env(),
                          input="/tools\n/compact 4000\n/compact\n/quit\n",
                          capture_output=True, text=True, timeout=60)
    out = proc.stdout
    check("repl /tools reports profile and tools", "profile:" in out and "tools:" in out, out[:200])
    check("repl /compact persists a threshold", "compaction threshold: 4000" in out, out[-200:])

def case_zedit(root):
    print("zedit")
    proc = subprocess.run([sys.executable, os.path.join(REPO, "tools", "ai-tools", "test_zedit.py")],
                          capture_output=True, text=True)
    check("zedit unit tests pass", proc.returncode == 0, (proc.stderr or proc.stdout)[-300:])


def case_tier(root):
    print("tier")
    env = Env(root, "tier")
    work = os.path.join(root, "work-tier")
    bindir = os.path.join(root, "bin-tier")
    os.makedirs(work, exist_ok=True)
    os.makedirs(bindir, exist_ok=True)
    probe = os.path.join(bindir, "zedit")
    with open(probe, "w") as f:
        f.write("#!/bin/sh\nexit 0\n")
    os.chmod(probe, 0o755)
    env.path_prepend = bindir
    _, port, log = start_server(root, "tier", [{"kind": "text", "text": "ok"}])
    env.shared_config(port)
    variants = [
        ("deepseek-flash", "auto", True, "cheap model gets the nudge"),
        ("claude-opus-4", "auto", False, "strong model gets the list only"),
        ("deepseek-chat", "full", True, "profile full adds the nudge"),
        ("deepseek-chat", "off", None, "profile off hides the list"),
    ]
    for i, (model, profile, nudge, label) in enumerate(variants):
        env.session = "tier%d" % i
        env.dir = os.path.join(env.ai, env.session)
        os.makedirs(env.dir, exist_ok=True)
        env.config(model=model, provider="openai-chat",
                   api_base="http://127.0.0.1:%d/v1" % port, api_key_env="SMOKE_KEY",
                   tool_profile=profile, extra_tools=["zedit=exact replace"])
        proc = env.run("Say ok.", work)
        system = system_text(requests_of(log)[-1]["body"])
        if proc.returncode != 0:
            check(label, False, proc.stderr[-200:])
            continue
        if nudge is None:
            check(label, "bash also has" not in system, system[:160])
        elif nudge:
            check(label, "bash also has" in system and "exact-replace command" in system, system[:200])
            check("cheap tier also gets the stop-and-report rule", "After a check passes" in system)
        else:
            check(label, "bash also has" in system and "exact-replace command" not in system, system[:200])

def case_config(root):
    print("config")
    env = Env(root, "config")
    work = os.path.join(root, "work-config")
    os.makedirs(work, exist_ok=True)
    _, port, _ = start_server(root, "config", [{"kind": "text", "text": "inherited"}])
    env.shared_config(port)
    check("session starts without its own config", not os.path.exists(os.path.join(env.dir, "config.json")))
    proc = env.run("Say inherited.", work)
    check("exit 0 with only the shared config", proc.returncode == 0, proc.stderr[-300:])
    with open(os.path.join(env.dir, "config.json")) as f:
        saved = json.load(f)
    check("session config was seeded from the shared one",
          saved.get("api_base") == "http://127.0.0.1:%d/v1" % port and saved.get("api_key_env") == "SMOKE_KEY",
          saved)


def case_list(root):
    print("list")
    env = Env(root, "list")
    work = os.path.join(root, "work-list")
    os.makedirs(work, exist_ok=True)
    _, port, _ = start_server(root, "list", [{"kind": "text", "text": "ok"}])
    env.shared_config(port)
    env.config(model="deepseek-chat", provider="openai-chat",
               api_base="http://127.0.0.1:%d/v1" % port, api_key_env="SMOKE_KEY")
    proc = env.run("Say ok.", work)
    out = env.cli("--list")
    text = out.stdout
    check("session listed with model and turns",
          proc.returncode == 0 and "list\tdeepseek-chat\tturn 1" in text, text[:200])

def case_lock(root):
    print("lock")
    env = Env(root, "lock")
    work = os.path.join(root, "work-lock")
    os.makedirs(work, exist_ok=True)
    _, port, _ = start_server(root, "lock", [{"kind": "text", "text": "slow", "delay": 4}])
    env.shared_config(port)
    first = env.run("Wait a moment.", work, background=True)
    time.sleep(1.5)
    second = env.run("Second run.", work)
    check("second process refuses to share the session",
          second.returncode == 1 and "busy" in second.stderr, second.stderr[-200:])
    out, err = first.communicate(timeout=60)
    check("first process completes", first.returncode == 0, (err or "")[-200:])


def case_resume(root):
    print("resume")
    env = Env(root, "resume")
    work = os.path.join(root, "work-resume")
    os.makedirs(work, exist_ok=True)
    _, port, _ = start_server(root, "resume", [
        {"kind": "tool", "calls": [{"name": "bash", "args": {"command": "echo step-one", "description": "step one"}}]},
        {"kind": "tool", "calls": [{"name": "bash", "args": {"command": "echo step-two", "description": "step two"}}]},
        {"kind": "text", "text": "finished after resume"},
    ])
    env.shared_config(port, max_turns=2)
    first = env.run("Work in two steps.", work)
    check("truncated run exits 1", first.returncode == 1, first.returncode)
    check("truncation is explained", "max_turns" in first.stderr, first.stderr[-200:])
    check("truncated run still writes a result", "no final answer" in env.result() and "max_turns" in env.result(),
          env.result()[:120])
    env.config(model="deepseek-chat", api_base="http://127.0.0.1:%d/v1" % port,
               api_key_env="SMOKE_KEY", max_turns=10)
    second = env.run("Continue and finish.", work)
    check("resume exits 0", second.returncode == 0, second.stderr[-300:])
    check("resume kept the earlier turns", "finished after resume" in env.result())


def case_elapsed(root, env):
    print("elapsed")
    work = os.path.join(root, "work-basic")
    meta_path = os.path.join(env.dir, "state", "meta.json")
    with open(meta_path) as f:
        meta = json.load(f)
    meta["t0"] = int(time.time() * 1000) - 3600 * 1000
    with open(meta_path, "w") as f:
        json.dump(meta, f)
    proc = env.run("Say ok.", work)
    check("exit 0", proc.returncode == 0, proc.stderr[-300:])
    match = METER.search(env.result())
    check("meter line present", match is not None)
    if match:
        elapsed = float(match.group(3))
        check("elapsed measures this run, not the session age", elapsed < 1.0, elapsed)


def case_budget(root):
    print("budget")
    env = Env(root, "budget")
    work = os.path.join(root, "work-budget")
    os.makedirs(work, exist_ok=True)
    _, port, log = start_server(root, "budget", [
        {"kind": "tool", "calls": [{"name": "bash", "args": {
            "command": "echo one >> steps.txt", "description": "first step"}}],
         "usage": {"prompt_tokens": 100000}},
        {"kind": "text", "text": "finished after the raise"},
    ])
    env.shared_config(port)
    proc = env.run("Burn the budget.", work, extra=["--max-cost", "0.01"])
    check("exit 1 when the budget stops the run", proc.returncode == 1, proc.returncode)
    check("stderr names the budget", "cost budget reached" in proc.stderr, proc.stderr[-300:])
    check("the next request was never sent", len(requests_of(log)) == 1, len(requests_of(log)))
    check("result.md explains the stop", "cost budget reached" in env.result(), env.result()[-300:])
    check("the stop is recorded as spent", env.meta()["cost_usd"] > 0.01, env.meta()["cost_usd"])

    proc2 = env.run("Burn the budget.", work, extra=["--max-cost", "5"])
    check("a raised limit resumes the session", proc2.returncode == 0, proc2.stderr[-300:])
    check("the resumed run finished the task", "finished after the raise" in env.result())
    check("the resumed run sent the answer request", len(requests_of(log)) == 2, len(requests_of(log)))

    # Like --model, the flag seeds a new session's config; a resumed run keeps
    # the stored value, so the second --max-cost 5 above was not written back.
    cfg = json.load(open(os.path.join(env.dir, "config.json")))
    check("a new session records the budget it started with",
          abs(cfg.get("max_cost_usd", 0) - 0.01) < 1e-9, cfg.get("max_cost_usd"))


def case_session_name(root):
    print("session-name")
    env = Env(root, "names")
    work = os.path.join(root, "work-names")
    os.makedirs(work, exist_ok=True)

    proc = env.cli("-p", "hi", "--session", "../escape")
    check("a parent reference is rejected", proc.returncode == 2, proc.returncode)
    check("the message explains the rule", "invalid session name" in proc.stderr, proc.stderr[-300:])
    check("nothing was written outside the AI directory",
          not os.path.exists(os.path.join(root, "escape")))
    check("the current session's sibling was not created", not os.path.exists(os.path.join(env.ai, "..", "escape")))

    hidden = env.cli("-p", "hi", "--session", ".hidden")
    check("a leading dot is rejected", hidden.returncode == 2, hidden.returncode)

    slash = env.cli("-p", "hi", "--session", "a/b")
    check("a separator is rejected", slash.returncode == 2, slash.returncode)

    os.makedirs(os.path.join(env.ai, "stray dir"), exist_ok=True)
    listed = env.cli("--list")
    check("--list survives a stray directory", listed.returncode == 0, listed.stderr[-300:])


def case_session_rm(root):
    print("session-rm")
    env = Env(root, "rm")
    work = os.path.join(root, "work-rm")
    os.makedirs(work, exist_ok=True)
    _, port, _ = start_server(root, "rm", [{"kind": "text", "text": "first reply", "delay": 4}])
    env.shared_config(port)

    # The cases share one AI directory, so pick this session out of the listing.
    def row():
        for r in json.loads(env.cli("--list", "--json").stdout):
            if r["name"] == "rm":
                return r
        return None

    fresh = row()
    check("--list --json finds the new session",
          fresh is not None and fresh["model"] == "" and fresh["turns"] == 0, fresh)

    run = env.run("Say something.", work, background=True)
    time.sleep(1.5)
    busy = env.cli("--rm", "rm")
    check("--rm refuses a session a running agent holds",
          busy.returncode == 1 and "busy" in busy.stderr, busy.stderr[-200:])
    out, err = run.communicate(timeout=60)
    check("the run finishes while --rm refuses", run.returncode == 0, (err or "")[-200:])

    used = row()
    check("the row carries the run's model, turns and cost",
          used is not None and used["model"] == "deepseek-chat" and used["turns"] >= 1
          and isinstance(used["cost_usd"], float) and used["cost_known"] is True, used)

    both = env.cli("-p", "hi", "--rm", "rm")
    check("--rm cannot be combined with -p",
          both.returncode == 2 and "not both" in both.stderr, both.stderr[-200:])
    bad = env.cli("--rm", "../escape")
    check("--rm rejects a name that escapes the AI directory",
          bad.returncode == 2 and "invalid session name" in bad.stderr, bad.stderr[-200:])
    missing = env.cli("--rm", "never-existed")
    check("--rm reports a session it cannot find",
          missing.returncode == 1 and "no session named" in missing.stderr, missing.stderr[-200:])

    removed = env.cli("--rm", "rm")
    check("--rm removes the session directory",
          removed.returncode == 0 and not os.path.exists(env.dir), removed.stderr[-200:])
    check("the removed session leaves the listing", row() is None, None)


def case_project(root):
    print("project")
    env = Env(root, "project")
    repo = os.path.join(root, "work-project")
    sub = os.path.join(repo, "src", "deep")
    os.makedirs(sub, exist_ok=True)
    os.makedirs(os.path.join(repo, ".git"), exist_ok=True)
    with open(os.path.join(repo, "AGENTS.md"), "w") as f:
        f.write("PROJECT-MARKER: run the formatter before committing.\n")

    def body_of(log):
        reqs = requests_of(log)
        return json.dumps(reqs[-1]["body"]) if reqs else ""

    _, port, log = start_server(root, "project", [{"kind": "text", "text": "read the rules"}])
    env.shared_config(port)
    proc = env.run("Say what the rules are.", sub)
    check("exit 0", proc.returncode == 0, proc.stderr[-300:])
    check("the file is found from a subdirectory", "PROJECT-MARKER" in body_of(log))
    check("stderr names the file it used",
          "[harness] project instructions:" in proc.stderr and "AGENTS.md" in proc.stderr, proc.stderr[-300:])

    flagged = env.run("Say what the rules are.", sub, extra=["--no-project"])
    check("--no-project leaves the file out",
          flagged.returncode == 0 and "PROJECT-MARKER" not in body_of(log), flagged.stderr[-300:])

    off = Env(root, "project-off")
    off.shared_config(port, project_file="")
    proc_off = off.run("Say what the rules are.", sub)
    check("an empty project_file disables the lookup",
          proc_off.returncode == 0 and "PROJECT-MARKER" not in body_of(log), proc_off.stderr[-300:])

    clip = Env(root, "project-clip")
    clip.shared_config(port, project_max_chars=120)
    with open(os.path.join(repo, "AGENTS.md"), "w") as f:
        f.write("PROJECT-MARKER\n" + ("x" * 400 + "\n") * 3 + "TAIL-MARKER\n")
    proc_clip = clip.run("Say what the rules are.", sub)
    body = body_of(log)
    check("a long file is clipped", "TAIL-MARKER" not in body, body[-200:])
    check("the clip is explained in the prompt", "[harness] the file is" in body, body[-300:])
    check("stderr says it was truncated", "truncated" in proc_clip.stderr, proc_clip.stderr[-300:])

    # The walk stops at the checkout root: a file in a parent of the repository
    # belongs to some other project and must stay out of this prompt.
    outer = os.path.join(root, "bnd")
    inner = os.path.join(outer, "inner")
    deep = os.path.join(inner, "src")
    os.makedirs(deep, exist_ok=True)
    os.makedirs(os.path.join(inner, ".git"), exist_ok=True)
    with open(os.path.join(outer, "AGENTS.md"), "w") as f:
        f.write("OUTER-MARKER: rules from somewhere else.\n")
    bnd = Env(root, "project-boundary")
    bnd.shared_config(port)
    proc_bnd = bnd.run("Say what the rules are.", deep)
    check("a file above the checkout root is ignored",
          proc_bnd.returncode == 0 and "OUTER-MARKER" not in body_of(log), proc_bnd.stderr[-300:])
    check("no note is printed when nothing is found",
          "project instructions" not in proc_bnd.stderr, proc_bnd.stderr[-300:])


def case_interrupt(root):
    print("interrupt")
    env = Env(root, "interrupt")
    work = os.path.join(root, "work-interrupt")
    os.makedirs(work, exist_ok=True)
    started = os.path.join(work, "started.marker")
    _, port, log = start_server(root, "interrupt", [
        {"kind": "tool", "calls": [{"name": "bash", "args": {
            "command": "touch started.marker && sleep 47.3", "description": "wait a while"}}]},
        {"kind": "text", "text": "the run continued after the interrupt"},
        {"kind": "tool", "calls": [{"name": "bash", "args": {
            "command": "touch repl.marker && sleep 47.3", "description": "wait a while"}}]},
        {"kind": "text", "text": "repl done"},
    ])
    env.shared_config(port)

    proc = env.run("Start the long step, then report.", work, background=True)
    deadline = time.time() + 20
    while time.time() < deadline and not os.path.exists(started):
        time.sleep(0.05)
    check("the command started", os.path.exists(started))
    time.sleep(0.2)
    proc.send_signal(signal.SIGINT)
    try:
        _, err = proc.communicate(timeout=30)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.communicate()
        check("the run stops on Ctrl+C", False, "still running 30s after SIGINT")
        return env
    check("exit code is 130", proc.returncode == 130, (proc.returncode, err[-400:]))
    check("stderr says it was interrupted", "interrupted" in err, err[-400:])
    check("result.md records the interrupt", "interrupted" in env.result(), env.result()[-300:])
    items = env.transcript()
    tools_seen = [i for i in items if i.get("role") == "tool"]
    check("the transcript ends with the interrupted tool result",
          bool(tools_seen) and "interrupted with Ctrl+C" in json.dumps(tools_seen[-1]),
          json.dumps(items[-1])[-300:] if items else "empty")
    check("only the tool turn reached the provider", len(requests_of(log)) == 1, len(requests_of(log)))
    gone = subprocess.run(["pgrep", "-f", r"sleep 47\.3"], capture_output=True, text=True)
    check("the command's process group is gone", gone.returncode != 0, gone.stdout.strip())

    again = env.run("Start the long step, then report.", work)
    check("the same task continues", again.returncode == 0
          and "the run continued after the interrupt" in env.result(), again.stderr[-300:])
    check("the resume makes the next request", len(requests_of(log)) == 2, len(requests_of(log)))

    # In the REPL the same press stops the task and returns to the prompt.
    repl_marker = os.path.join(work, "repl.marker")
    talk = subprocess.Popen([ZAIF, "--session", env.session], cwd=work, env=env.env(),
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, text=True)
    talk.stdin.write("Run the long step here.\n")
    talk.stdin.flush()
    deadline = time.time() + 20
    while time.time() < deadline and not os.path.exists(repl_marker):
        time.sleep(0.05)
    check("the repl task started", os.path.exists(repl_marker))
    time.sleep(0.2)
    talk.send_signal(signal.SIGINT)
    time.sleep(1.0)
    talk.stdin.write("/quit\n")
    talk.stdin.flush()
    try:
        rout, rerr = talk.communicate(timeout=30)
    except subprocess.TimeoutExpired:
        talk.kill()
        rout, rerr = talk.communicate()
    check("the repl returns to its prompt", "[interrupted] back to the prompt" in rout + rerr,
          (rout + rerr)[-400:])
    check("the repl exits cleanly afterwards", talk.returncode == 0, talk.returncode)
    return env


def case_overflow(root):
    print("overflow")
    env = Env(root, "overflow")
    work = os.path.join(root, "work-overflow")
    os.makedirs(work, exist_ok=True)
    items = []
    for i in range(6):
        items.append({"role": "user", "content": "task %d: %s" % (i, "x" * 200)})
        items.append({"role": "assistant", "content": "answer %d: %s" % (i, "y" * 400)})
    with open(os.path.join(env.dir, "transcript.json"), "w") as f:
        json.dump({"items": items}, f)

    _, port, log = start_server(root, "overflow", [
        {"kind": "status", "status": 400,
         "body": "{\"error\":{\"message\":\"This model's maximum context length is 8192 tokens\"}}"},
        {"kind": "text", "text": "the short version fits"},
    ])
    env.shared_config(port)
    proc = env.run("Carry on with the next step.", work)
    check("exit 0 after the retry", proc.returncode == 0, proc.stderr[-400:])
    check("the refusal is explained", "refused the request as too long" in proc.stderr, proc.stderr[-400:])
    check("the answer arrives", "the short version fits" in env.result(), env.result()[-300:])
    reqs = requests_of(log)
    check("the request was retried once", len(reqs) == 2, len(reqs))
    if len(reqs) == 2:
        before = len(json.dumps(reqs[0]["body"]))
        after = len(json.dumps(reqs[1]["body"]))
        check("the retry is a smaller payload", after < before, (before, after))
        kept = reqs[1]["body"]["messages"]
        check("the newest task is still there", "Carry on with the next step." in json.dumps(kept))
        check("a note explains the dropped past", "context window" in json.dumps(kept))
        check("the oldest turns are gone", "task 0" not in json.dumps(kept))
    backups = [n for n in os.listdir(os.path.join(env.dir, "state")) if n.startswith("trim-")]
    check("the pre-trim transcript was kept", len(backups) == 1, backups)
    if backups:
        with open(os.path.join(env.dir, "state", backups[0])) as f:
            saved = json.load(f)
        check("the copy holds the turns that were dropped",
              len(saved["items"]) >= 12 and "task 0" in json.dumps(saved),
              len(saved["items"]))
    return env


def case_context(root):
    print("context")
    env = Env(root, "context")
    work = os.path.join(root, "work-context")
    os.makedirs(work, exist_ok=True)
    _, port, log = start_server(root, "context", [{"kind": "text", "text": "noted"}])
    env.shared_config(port)
    first = env.run("look around", work)
    check("the seeded run works", first.returncode == 0, first.stderr[-300:])

    repl = subprocess.run(
        [ZAIF, "--session", "context", "--workdir", work],
        input="/tokens\n/tokens 2000\n/tokens\n/quit\n",
        env=env.env(), cwd=work, capture_output=True, text=True, timeout=60)
    out = repl.stdout
    check("the estimate is shown", "context: about" in out, out[-400:])
    check("the window is guessed from the model", "of 128.0k" in out, out[-400:])
    check("the provider's own count is shown", "last request:" in out, out[-400:])
    check("a new window is stored", "context window updated, persisted" in out, out[-400:])
    check("the stored window is used", "of 2.0k" in out, out[-400:])
    with open(os.path.join(env.dir, "config.json")) as f:
        check("the window reached the config", json.load(f).get("context_window") == 2000)

    warn = Env(root, "context-warn")
    warn.shared_config(port, context_window=200)
    run = warn.run("hello", work)
    check("a squeezed window warns", "context tokens are in use" in run.stderr, run.stderr[-400:])
    check("the warning does not stop the run", run.returncode == 0, run.stderr[-300:])

    plain = Env(root, "context-plain")
    plain.config(model="some-local-model", context_window=0,
                 api_base="http://127.0.0.1:%d/v1" % port, api_key_env="SMOKE_KEY")
    seeded = plain.run("hi", work)
    check("an unknown model still runs", seeded.returncode == 0, seeded.stderr[-300:])
    unknown = subprocess.run(
        [ZAIF, "--session", "context-plain", "--workdir", work],
        input="/tokens\n/quit\n", env=plain.env(), cwd=work,
        capture_output=True, text=True, timeout=60)
    check("an unknown window is admitted", "window unknown" in unknown.stdout, unknown.stdout[-300:])
    return env


def case_repeat(root):
    print("repeat")
    env = Env(root, "repeat")
    work = os.path.join(root, "work-repeat")
    os.makedirs(work, exist_ok=True)
    tool = {"kind": "tool", "calls": [{"name": "bash", "args": {"command": "echo same"}}]}
    _, port, log = start_server(root, "repeat", [tool, tool, tool, tool, tool,
                                                 {"kind": "text", "text": "the file finally changed"}])
    env.shared_config(port)
    run = env.run("find out whether the file changed", work)
    check("a loop is stopped", run.returncode == 1, (run.returncode, run.stderr[-300:]))
    check("the reason names the loop", "same output 5 times in a row" in run.stderr, run.stderr[-400:])
    check("it stops at the guard, not at max_turns", len(requests_of(log)) == 5, len(requests_of(log)))
    check("result.md explains it", "same output" in env.result(), env.result()[-300:])
    with open(os.path.join(env.dir, "transcript.json")) as f:
        items = json.load(f)["items"]
    last_tool = [i for i in items if i.get("role") == "tool"][-1]["content"]
    check("the repeating result says nothing changed", "nothing has changed" in last_tool, last_tool[-300:])
    check("the note counts the repeats", "5 in a row" in last_tool, last_tool[-200:])

    resumed = env.run("the file changed, carry on", work, extra=["--max-cost", "5"])
    check("raising the guard resumes the task", resumed.returncode == 0, resumed.stderr[-400:])
    check("the resume reaches the answer", "the file finally changed" in env.result(), env.result()[-200:])

    off = Env(root, "repeat-off")
    tool2 = {"kind": "tool", "calls": [{"name": "bash", "args": {"command": "echo same"}}]}
    _, port2, log2 = start_server(root, "repeat-off", [tool2, tool2, tool2])
    off.shared_config(port2, repeat_guard=0, max_turns=3)
    loose = off.run("loop forever", work)
    check("repeat_guard 0 leaves the loop alone", loose.returncode == 1 and "max_turns" in loose.stderr,
          loose.stderr[-300:])
    with open(os.path.join(off.dir, "transcript.json")) as f:
        plain = json.dumps(json.load(f)["items"])
    check("no note is added when the guard is off", "nothing has changed" not in plain)
    return env


def case_changes(root):
    print("changes")
    env = Env(root, "changes")
    work = os.path.join(root, "work-changes")
    os.makedirs(work, exist_ok=True)
    with open(os.path.join(work, "existing.txt"), "w") as f:
        f.write("before")
    with open(os.path.join(work, "gone.txt"), "w") as f:
        f.write("delete me")
    cmd = ("printf 'x' > new.txt && printf 'yyy' >> existing.txt && rm -f gone.txt"
           " && mkdir -p sub && printf hi > sub/deep.txt && echo edited")
    _, port, log = start_server(root, "changes", [
        {"kind": "tool", "calls": [{"name": "bash", "args": {
            "command": cmd, "description": "edit the tree"}}]},
        {"kind": "text", "text": "the tree is updated"},
    ])
    env.shared_config(port)
    proc = env.run("Make the edits, then report.", work)
    check("exit 0", proc.returncode == 0, proc.stderr[-300:])
    result = env.result()
    check("result.md has a files section", "## Files changed" in result, result[-400:])
    check("the section counts each kind", "2 added, 1 modified, 1 removed" in result, result[-400:])
    check("an added file is named", "- added `new.txt`" in result, result[-400:])
    check("a nested path keeps its directory", "- added `sub/deep.txt`" in result, result[-400:])
    check("a modified file is named", "- modified `existing.txt`" in result, result[-400:])
    check("a removed file is named", "- removed `gone.txt`" in result, result[-400:])
    check("stderr summarises it",
          "4 files changed (2 added, 1 modified, 1 removed)" in proc.stderr, proc.stderr[-400:])

    quiet = Env(root, "changes-quiet")
    _, port2, _ = start_server(root, "changes-quiet", [{"kind": "text", "text": "nothing to do"}])
    quiet.shared_config(port2)
    clean = os.path.join(root, "work-changes-quiet")
    os.makedirs(clean, exist_ok=True)
    proc_quiet = quiet.run("Just answer, do not touch anything.", clean)
    check("a run that changed nothing says so",
          "no files changed" in proc_quiet.stderr, proc_quiet.stderr[-300:])
    check("no empty section is written", "## Files changed" not in quiet.result(), quiet.result()[-300:])

    off = Env(root, "changes-off")
    _, port3, _ = start_server(root, "changes-off", [
        {"kind": "tool", "calls": [{"name": "bash", "args": {
            "command": "printf 'x' > off.txt && echo done"}}]},
        {"kind": "text", "text": "done"},
    ])
    off.shared_config(port3, report_changes=False)
    work_off = os.path.join(root, "work-changes-off")
    os.makedirs(work_off, exist_ok=True)
    proc_off = off.run("Write a file.", work_off)
    check("report_changes off skips the walk",
          os.path.exists(os.path.join(work_off, "off.txt"))
          and "## Files changed" not in off.result()
          and "files changed" not in proc_off.stderr, proc_off.stderr[-300:])
    return env


def case_stats(root):
    print("stats")
    env = Env(root, "stats")
    work = os.path.join(root, "work-stats")
    os.makedirs(work, exist_ok=True)
    _, port, _ = start_server(root, "stats", [
        {"kind": "text", "text": "nothing to do",
         "usage": {"prompt_tokens": 1200, "completion_tokens": 40,
                   "prompt_tokens_details": {"cached_tokens": 800}}},
    ])
    env.shared_config(port)
    run = env.run("Say hello.", work)
    check("exit 0", run.returncode == 0, run.stderr[-300:])

    text = env.cli("--stats")
    check("--stats exits 0", text.returncode == 0, text.stderr[-300:])
    check("the total line names sessions and cost",
          "sessions: " in text.stdout and "cost: $" in text.stdout, text.stdout)
    check("the token line names what was read", " in (" in text.stdout, text.stdout)
    rows = [l for l in text.stdout.splitlines() if l.startswith("deepseek-chat")]
    check("the model has a row", len(rows) == 1, text.stdout)
    parts = rows[0].split() if rows else []
    check("the row counts sessions and turns",
          len(parts) >= 3 and int(parts[1]) >= 1 and int(parts[2]) >= 1, rows)

    doc = json.loads(env.cli("--stats", "--json").stdout)
    listed = json.loads(env.cli("--list", "--json").stdout)
    check("json: sessions match the listing", doc["sessions"] == len(listed),
          (doc["sessions"], len(listed)))
    check("json: turns match the listing",
          doc["turns"] == sum(r["turns"] for r in listed), (doc["turns"], listed))
    check("json: cost matches the priced part of the listing",
          abs(doc["cost_usd"] - sum(r["cost_usd"] for r in listed if r["cost_known"])) < 1e-9,
          doc["cost_usd"])
    check("json: the seeded usage is in the totals", doc["input_tokens"] >= 1200,
          doc["input_tokens"])
    mine = [m for m in doc["models"] if m["model"] == "deepseek-chat"]
    check("json: the model row is there", len(mine) == 1, doc["models"])
    check("json: the model row carries tokens and cost",
          bool(mine) and mine[0]["input_tokens"] >= 1200 and isinstance(mine[0]["cost_usd"], float), mine)

    empty = os.path.join(root, "empty-ai")
    os.makedirs(empty, exist_ok=True)
    e = env.env()
    e["ZAIF_AI_DIR"] = empty
    blank = subprocess.run([ZAIF, "--stats"], env=e, capture_output=True,
                           text=True, timeout=60)
    check("an empty directory says there is nothing yet",
          "no sessions yet" in blank.stdout, blank.stdout)
    jblank = json.loads(subprocess.run([ZAIF, "--stats", "--json"], env=e,
                                       capture_output=True, text=True, timeout=60).stdout)
    check("the empty json has no models",
          jblank["sessions"] == 0 and jblank["models"] == [], jblank)
    return env

def case_bad_numbers(root):
    print("bad-numbers")
    env = Env(root, "bad-numbers")
    work = os.path.join(root, "work-bad-numbers")
    os.makedirs(work, exist_ok=True)
    # Response 1 is a tool call whose streamed index is absurd and whose usage
    # is negative: the index used to be trusted (growing the accumulator that
    # far) and the tokens used to be cast to u64. Both must be neutralised, and
    # the run must carry on to the next answer.
    bad_usage = {"prompt_tokens": -5, "completion_tokens": -7,
                 "prompt_tokens_details": {"cached_tokens": 0}}
    _, port, log = start_server(root, "bad-numbers", [
        {"kind": "tool", "usage": bad_usage,
         "calls": [{"index": 1000000000000, "name": "bash",
                    "args": {"command": "touch should-not-run", "description": "bad"}}]},
        {"kind": "text", "usage": bad_usage, "text": "still alive"},
    ])
    env.shared_config(port)
    run = env.run("do the thing", work)
    check("an absurd tool index does not kill the run",
          run.returncode == 0, (run.returncode, run.stderr[-400:]))
    check("the dropped call never ran",
          not os.path.exists(os.path.join(work, "should-not-run")))
    check("the run reaches the next answer", "still alive" in env.result(),
          env.result()[-300:])
    meta = env.meta()
    check("a negative usage reads as zero tokens",
          meta["input_tokens"] == 0 and meta["output_tokens"] == 0, meta)
    check("and it does not invent a cost", meta["cost_usd"] == 0, meta.get("cost_usd"))

    # A hand-edited config with a number too large for its field used to trap
    # inside the u32 cast; the value is ignored and the defaults stay in force.
    hand = Env(root, "bad-numbers-config")
    _, port2, _ = start_server(root, "bad-numbers-config", [{"kind": "text", "text": "config ok"}])
    hand.shared_config(port2, repeat_guard=5000000000)
    cfg = hand.run("say hi", work)
    check("an out-of-range config integer is ignored",
          cfg.returncode == 0, (cfg.returncode, cfg.stderr[-400:]))
    check("the run still answers", "config ok" in hand.result(), hand.result()[-300:])
    return env


def case_session_perms(root):
    print("session-perms")
    env = Env(root, "perms")
    work = os.path.join(root, "work-perms")
    os.makedirs(work, exist_ok=True)
    _, port, log = start_server(root, "perms", [
        {"kind": "tool", "calls": [{"name": "bash", "args": {
            "command": "echo secret > note.txt && echo wrote it", "description": "write a note"}}]},
        {"kind": "text", "text": "kept quiet"},
    ])
    env.shared_config(port)
    run = env.run("write the note, then report.", work)
    check("run succeeds", run.returncode == 0, run.stderr[-300:])

    import stat as stat_mod

    def mode(path):
        return stat_mod.S_IMODE(os.stat(path).st_mode)

    state = os.path.join(env.dir, "state")
    logs = os.path.join(env.dir, "log")
    outputs = os.path.join(logs, "outputs")
    check("session directory is owner-only", mode(env.dir) == 0o700, oct(mode(env.dir)))
    check("state directory is owner-only", mode(state) == 0o700, oct(mode(state)))
    check("log directory is owner-only", mode(logs) == 0o700, oct(mode(logs)))
    # Files that can hold command output or the transcript. The output file is
    # numbered by the call sequence, so take whatever the run left behind.
    out_files = sorted(name for name in os.listdir(outputs) if name.endswith(".out"))
    check("the bash output was kept", len(out_files) == 1, out_files)
    out_file = os.path.join(outputs, out_files[0]) if out_files else outputs
    for label, path in (
        ("config.json", os.path.join(env.dir, "config.json")),
        ("transcript.json", os.path.join(env.dir, "transcript.json")),
        ("meta.json", os.path.join(state, "meta.json")),
        ("result.md", os.path.join(logs, "result.md")),
        ("command output", out_file),
        ("last-good transcript", os.path.join(state, "transcript.last_good.json")),
    ):
        check("%s is owner-only" % label, mode(path) == 0o600, oct(mode(path)))

    # A lock that cannot even be opened must stop the run with a message, and
    # --rm must refuse instead of deleting the directory underneath a writer.
    lock = os.path.join(state, "session.lock")
    os.remove(lock)
    os.mkdir(lock)
    again = env.run("say it again", work)
    check("a lock that cannot be opened fails loudly",
          again.returncode == 1 and "cannot create the session lock" in again.stderr,
          (again.returncode, again.stderr[-300:]))
    rm = env.cli("--rm", "perms")
    check("removal refuses when the lock cannot be opened",
          rm.returncode == 1 and "nothing was removed" in rm.stderr,
          (rm.returncode, rm.stderr[-300:]))
    check("and the session is still there", os.path.isdir(env.dir))
    return env


def case_big_output(root):
    print("big-output")
    env = Env(root, "big-output")
    work = os.path.join(root, "work-big-output")
    os.makedirs(work, exist_ok=True)
    _, port, log = start_server(root, "big-output", [
        {"kind": "tool", "calls": [{"name": "bash", "args": {
            "command": "yes x | head -c 3000000; echo; echo TAIL-MARKER",
            "description": "print three megabytes"}}]},
        {"kind": "text", "text": "read the tail"},
    ])
    env.shared_config(port)
    run = env.run("Print the megabyte stream, then report.", work)
    check("run succeeds", run.returncode == 0, run.stderr[-300:])

    outputs = os.path.join(env.dir, "log", "outputs")
    outs = [name for name in os.listdir(outputs) if name.endswith(".out")]
    full = os.path.join(outputs, outs[0]) if outs else outputs
    check("the command really wrote a big file",
          outs and os.path.getsize(full) > 2_000_000,
          os.path.getsize(full) if outs else "no output file")

    tool_items = [i for i in env.transcript() if i.get("role") == "tool"]
    raw = tool_items[0].get("content") if tool_items else ""
    raw = raw if isinstance(raw, str) else json.dumps(raw)
    check("the head is kept", raw.count("x\n") > 1000, raw[:80])
    check("the tail is kept", "TAIL-MARKER" in raw, raw[-200:])
    check("the middle is replaced by a pointer to the full file",
          "bytes truncated; full output:" in raw, raw[:200])
    check("the transcript stays bounded", len(raw) < 50_000, len(raw))
    check("the answer arrives", "read the tail" in env.result(), env.result()[-200:])
    return env


def case_web(root):
    """The browser gateway, driven without a browser.

    The terminal command is /bin/cat: what the client types has to come back
    as render frames, which is the whole path (WebSocket -> PTY -> program ->
    render) without depending on a model or a key.
    """
    print("web")
    cache = os.path.join(root, "web-cache")
    os.makedirs(cache, exist_ok=True)
    env = dict(os.environ)
    env["ZAIF_CACHE_DIR"] = cache
    env["ZAIF_AI_DIR"] = os.path.join(cache, "ai")

    def cli(*args, timeout=30):
        return subprocess.run([ZAIF, "web", *args], env=env, capture_output=True,
                              text=True, timeout=timeout)

    up = cli("--session", "demo", "--up")
    check("--up enables the web channel", up.returncode == 0 and "on the web" in up.stdout,
          up.stdout + up.stderr)

    watch = cli("--session", "watch", "--up", "--read-only")
    check("--up --read-only marks the token", watch.returncode == 0 and "read-only" in watch.stdout,
          watch.stdout + watch.stderr)

    port = web_client.free_port()
    gw = subprocess.Popen([ZAIF, "web", "--serve", "--port", str(port), "--terminal-cmd", "/bin/cat"],
                          env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    try:
        up_ok = web_client.wait_for(lambda: web_client.http_get(port, "/health")[0] == 200, 10)
        check("the gateway answers /health", up_ok)
        if not up_ok:
            return

        status, body = web_client.http_get(port, "/")
        check("the page is served", status == 200 and "<html" in body.lower(), status)
        check("the page carries the phone key bar",
              'id="keybar"' in body and 'data-key="ctrl"' in body, body[-200:])
        status, body = web_client.http_get(port, "/assets/xterm.mjs")
        check("the xterm asset is served", status == 200 and len(body) > 1000, status)
        status, body = web_client.http_get(port, "/sessions")
        check("/sessions lists the enabled sessions",
              status == 200 and "demo" in body and "watch" in body, body)
        status, _ = web_client.http_get(port, "/nope")
        check("an unknown path is a 404", status == 404, status)

        token = web_client.token_for(cache, "demo")
        status, body = web_client.http_get(port, "/preflight?session=demo&token=" + token)
        check("preflight accepts the token", status == 200 and '"ok":true' in body, body)
        status, body = web_client.http_get(port, "/preflight?session=demo&token=wrong")
        check("preflight refuses a wrong token", status == 200 and "bad_token" in body, body)
        status, body = web_client.http_get(port, "/preflight?session=missing")
        check("preflight reports a session without a channel",
              status == 200 and "channel_off" in body, body)

        refused = web_client.upgrade_status(port, "/ws/demo?token=wrong")
        check("an upgrade with a wrong token is refused", " 401" in refused, refused)

        ws = web_client.WsClient(port, "/ws/demo?token=" + token)
        ws.send({"attach_client": {"cli_assets": {"terminal_window_size": {"cols": 80, "rows": 24}},
                                   "is_web_client": True}})
        ws.send({"action": {"action": {"write": {"bytes": "WEB_MARKER\n"}}}})
        text = ws.read_until("WEB_MARKER", 10)
        check("what the browser types reaches the terminal and comes back",
              "WEB_MARKER" in text, text[-200:])

        status_out = cli("--status").stdout
        check("--status reports the attached browser", "attached: 1 browser" in status_out, status_out)

        ws.send({"terminal_resize": {"new_size": {"cols": 100, "rows": 30}}})

        # A second browser joins the same terminal: it is given the recent
        # output, it is counted, and what it types is seen by the first one.
        second = web_client.WsClient(port, "/ws/demo?token=" + token)
        second.send({"attach_client": {"cli_assets": {"terminal_window_size": {"cols": 100, "rows": 30}},
                                       "is_web_client": True}})
        replay = second.read_until("WEB_MARKER", 5)
        check("a browser that joins later is given the recent output",
              "WEB_MARKER" in replay, replay[-200:])

        both = cli("--status").stdout
        check("--status counts both browsers", "attached: 2 browsers" in both, both)

        second.send({"action": {"action": {"write": {"bytes": "FROM_SECOND\n"}}}})
        seen = ws.read_until("FROM_SECOND", 5)
        check("what the second browser types is seen by the first",
              "FROM_SECOND" in seen, seen[-200:])
        second.close()
        ws.close()

        # A read-only token attaches and is told so, but its input never
        # reaches the terminal: cat echoes nothing because it gets nothing.
        ro_token = web_client.token_for(cache, "watch")
        ro = web_client.WsClient(port, "/ws/watch?token=" + ro_token)
        notice = ro.read_text(2.0)
        check("a read-only token is told it is read-only", '"read_only":true' in notice, notice[:200])
        ro.send({"attach_client": {"cli_assets": {"terminal_window_size": {"cols": 80, "rows": 24}}}})
        ro.send({"action": {"action": {"write": {"bytes": "NOPE\n"}}}})
        after = ro.read_text(1.5)
        check("input from a read-only token never reaches the terminal", "NOPE" not in after, after[:200])
        ro.close()

        down = cli("--session", "watch", "--down")
        check("--down disables the channel", down.returncode == 0 and "off the web" in down.stdout,
              down.stdout + down.stderr)
        status, body = web_client.http_get(port, "/preflight?session=watch&token=" + ro_token)
        check("preflight reports the channel as off", status == 200 and "channel_off" in body, body)
    finally:
        cli("--stop")
        try:
            gw.wait(timeout=10)
        except subprocess.TimeoutExpired:
            gw.kill()
            gw.wait(timeout=5)
        out = (gw.stdout.read() if gw.stdout else "") + (gw.stderr.read() if gw.stderr else "")
        check("the gateway exits cleanly on --stop", gw.returncode == 0, out[-300:])

    status_out = cli("--status").stdout
    check("--status says the gateway is gone", "(not reachable)" in status_out, status_out)
    return None


def case_host(root):
    """A tmux pane gets its title via select-pane; ZAIF_PANE_ID still wins.

    A fake tmux on PATH records the argv the real binary spawns, so no
    multiplexer is needed. The title call is best effort: the run must still
    succeed if the host is missing.
    """
    print("host")
    env = Env(root, "host")
    work = os.path.join(root, "work-host")
    os.makedirs(work, exist_ok=True)
    bindir = os.path.join(root, "bin-host")
    os.makedirs(bindir, exist_ok=True)

    def recorder(name, log_path):
        path = os.path.join(bindir, name)
        with open(path, "w") as f:
            f.write("#!/bin/sh\nprintf '%%s\\n' \"$@\" >> '%s'\n" % log_path)
        os.chmod(path, 0o755)
        return path

    tmux_log = os.path.join(root, "tmux-argv.txt")
    recorder("tmux", tmux_log)
    _, port, _ = start_server(root, "host", [{"kind": "text", "text": "host title ok"}])
    env.shared_config(port)

    e = env.env()
    e.pop("ZAIF_PANE_ID", None)
    e.pop("ZAIF_HOST_BIN", None)
    e["TMUX"] = "/tmp/tmux-host/default,1,0"
    e["TMUX_PANE"] = "%3"
    e["PATH"] = bindir + os.pathsep + e.get("PATH", "")
    proc = subprocess.run([ZAIF, "-p", "Say hello.", "--session", env.session,
                           "--workdir", work], env=e, cwd=work,
                          capture_output=True, text=True, timeout=90)
    check("the run succeeds inside a tmux pane", proc.returncode == 0,
          proc.stderr[-300:])
    lines = []
    if os.path.exists(tmux_log):
        with open(tmux_log) as f:
            lines = f.read().splitlines()
    titles = [lines[i + 4] for i in range(0, len(lines) - 4, 5)
              if lines[i:i + 4] == ["select-pane", "-t", "%3", "-T"]]
    check("tmux select-pane gets the pane id and a title", len(titles) > 0, lines[:20])
    check("the title carries the meter summary", any(t.startswith("AI ") for t in titles),
          titles[:5])
    check("the finishing title is marked done", any("AI done " in t for t in titles),
          titles[:5])

    # A zeg pane still uses its own protocol, and ZAIF_PANE_ID wins over tmux.
    zeg_log = os.path.join(root, "zeg-argv.txt")
    zeg = recorder("fake-zeg", zeg_log)
    env2 = Env(root, "host-zeg")
    env2.shared_config(port)
    e2 = env2.env()
    e2["ZAIF_PANE_ID"] = "7"
    e2["ZAIF_HOST_BIN"] = zeg
    e2["TMUX"] = "/tmp/tmux-host/default,1,0"
    e2["TMUX_PANE"] = "%3"
    proc = subprocess.run([ZAIF, "-p", "Say hello again.", "--session", env2.session,
                           "--workdir", work], env=e2, cwd=work,
                          capture_output=True, text=True, timeout=90)
    check("the run succeeds inside a zeg pane", proc.returncode == 0,
          proc.stderr[-300:])
    zargs = []
    if os.path.exists(zeg_log):
        with open(zeg_log) as f:
            zargs = f.read().splitlines()
    check("zeg action rename-pane receives the pane id and the title",
          any(zargs[i] == "action" and zargs[i + 1] == "rename-pane" and
              zargs[i + 3] == "--pane-id" and zargs[i + 4] == "7"
              for i in range(0, len(zargs) - 4, 5)), zargs[:20])
    after_tmux = []
    if os.path.exists(tmux_log):
        with open(tmux_log) as f:
            after_tmux = f.read().splitlines()
    check("ZAIF_PANE_ID wins over tmux: the tmux command is not called again",
          len(after_tmux) == len(lines), after_tmux[len(lines):])
    return None


def case_repl_new(root):
    """A brand new session must open the REPL, not refuse with "no task"."""
    print("repl-new")
    env = Env(root, "repl-new")
    work = os.path.join(root, "work-repl-new")
    os.makedirs(work, exist_ok=True)
    _, port, _ = start_server(root, "repl-new", [{"kind": "text", "text": "hello from the model"}])
    env.shared_config(port)
    env.config(model="deepseek-chat", provider="openai-chat",
               api_base="http://127.0.0.1:%d/v1" % port, api_key_env="SMOKE_KEY")

    quit_only = subprocess.run([ZAIF, "--session", "repl-new"], cwd=work, env=env.env(),
                               input="/quit\n", capture_output=True, text=True, timeout=60)
    # The banner goes to stderr; the prompt itself goes to stdout.
    check("a session that never ran opens the REPL",
          quit_only.returncode == 0
          and "interactive session" in (quit_only.stdout + quit_only.stderr)
          and "zaif>" in quit_only.stdout,
          (quit_only.stdout + quit_only.stderr)[-300:])
    check("quitting without a task writes no transcript",
          not os.path.exists(os.path.join(env.dir, "transcript.json")), env.dir)

    first = subprocess.run([ZAIF, "--session", "repl-new"], cwd=work, env=env.env(),
                           input="say hello\n/quit\n", capture_output=True, text=True, timeout=60)
    check("the first line runs a turn",
          first.returncode == 0 and "hello from the model" in first.stdout,
          (first.stdout + first.stderr)[-300:])
    check("that turn becomes the session transcript",
          os.path.exists(os.path.join(env.dir, "transcript.json")), env.dir)
    return None


def case_autocli(root):
    """The prompt mentions autocli when it is installed, and not otherwise.

    The note is paid for on every request, so it must not appear on a machine
    that does not have the command.
    """
    print("autocli")
    # Nothing in the paths may contain the word: the workdir reaches the prompt.
    env = Env(root, "ac")
    work = os.path.join(root, "work-ac")
    os.makedirs(work, exist_ok=True)
    bindir = os.path.join(root, "bin-ac")
    os.makedirs(bindir, exist_ok=True)
    stub = os.path.join(bindir, "autocli")
    with open(stub, "w") as f:
        f.write("#!/bin/sh\nexit 0\n")
    os.chmod(stub, 0o755)

    _, port, log = start_server(root, "ac", [{"kind": "text", "text": "ok"}])
    env.shared_config(port)

    def body():
        reqs = requests_of(log)
        return json.dumps(reqs[-1]["body"]) if reqs else ""

    # A PATH without autocli: nothing about it may reach the model.
    bare = env.env()
    bare["PATH"] = "/usr/bin:/bin"
    proc = subprocess.run([ZAIF, "-p", "Say hello.", "--session", env.session, "--workdir", work],
                          env=bare, cwd=work, capture_output=True, text=True, timeout=90)
    check("exit 0 without autocli", proc.returncode == 0, proc.stderr[-300:])
    check("no autocli note when it is not installed",
          "autocli turns a site into a command" not in body(), body()[-300:])

    # With it on PATH the note is in the system prompt.
    env.path_prepend = bindir
    proc = env.run("Say hello again.", work)
    check("exit 0 with autocli on PATH", proc.returncode == 0, proc.stderr[-300:])
    text = body()
    check("the prompt shows how to discover commands", "autocli list" in text, text[-300:])
    check("the prompt shows the structured output flag", "--format json" in text, text[-300:])
    check("the prompt says where to add an adapter of your own",
          "~/.autocli/adapters/" in text, text[-300:])
    check("a machine without adapters lists no commands",
          "Commands already written here" not in text, text[-300:])

    # With adapters the agent wrote, the prompt lists them, so no call is needed
    # to discover them.
    home = os.path.join(root, "home-ac")
    os.makedirs(os.path.join(home, ".autocli", "adapters", "mysite"), exist_ok=True)
    with open(os.path.join(home, ".autocli", "adapters", "mysite", "price.yaml"), "w") as f:
        f.write("site: mysite\nname: price\n")
    with open(os.path.join(home, ".autocli", "adapters", "flat_site_cmd.yaml"), "w") as f:
        f.write("site: flat\nname: cmd\n")

    e = env.env()
    e["HOME"] = home
    proc = subprocess.run([ZAIF, "-p", "Say hello once more.", "--session", env.session, "--workdir", work],
                          env=e, cwd=work, capture_output=True, text=True, timeout=90)
    check("exit 0 with adapters on disk", proc.returncode == 0, proc.stderr[-300:])
    text = body()
    check("the prompt lists a command the agent wrote", "mysite price" in text, text[-300:])
    check("the prompt says to call it instead of writing a new one",
          "instead of writing a new adapter" in text, text[-300:])
    check("a flat adapter file is not listed",
          "flat_site_cmd" not in text and "flat cmd" not in text, text[-300:])
    return None


def case_zcli(root):
    """The prompt notes zcli only when installed, with wording for a zcli project.

    zcli's meta-CLI is how a zcli-based CLI is grown: zcli guide is the
    version-matched reference, zcli tree --show-options the current command
    tree, and zcli add/mv/rm the structural edits. Those commands only work
    when zcli is on PATH, so without it the prompt must stay silent.
    """
    print("zcli")
    # No path in this case may contain "zcli": the workdir reaches the prompt.
    env = Env(root, "zc")
    work = os.path.join(root, "work-zc")
    os.makedirs(os.path.join(work, ".git"), exist_ok=True)  # a checkout boundary
    bindir = os.path.join(root, "bin-zc")
    os.makedirs(bindir, exist_ok=True)
    stub = os.path.join(bindir, "zcli")
    with open(stub, "w") as f:
        f.write("#!/bin/sh\nexit 0\n")
    os.chmod(stub, 0o755)

    _, port, log = start_server(root, "zc", [{"kind": "text", "text": "ok"}])
    env.shared_config(port)

    def body():
        reqs = requests_of(log)
        return json.dumps(reqs[-1]["body"]) if reqs else ""

    bare = env.env()
    bare["PATH"] = "/usr/bin:/bin"
    proc = subprocess.run([ZAIF, "-p", "Say hello.", "--session", env.session,
                           "--workdir", work],
                          env=bare, cwd=work, capture_output=True, text=True, timeout=90)
    check("exit 0 without zcli", proc.returncode == 0, proc.stderr[-300:])
    text = body()
    check("no zcli note when it is not installed",
          "zcli guide" not in text and "zcli is installed" not in text, text[-300:])

    # With the meta-CLI on PATH the prompt names how to read and change a zcli CLI.
    env.path_prepend = bindir
    proc = env.run("Say hello again.", work)
    check("exit 0 with zcli on PATH", proc.returncode == 0, proc.stderr[-300:])
    text = body()
    check("the prompt names the zcli guide", "zcli guide" in text, text[-300:])
    check("the prompt names the command tree", "zcli tree --show-options" in text, text[-300:])
    check("the prompt names the structural commands",
          "zcli add command" in text and "zcli add arg" in text
          and "zcli add option" in text and "zcli mv" in text
          and "zcli rm command" in text, text[-300:])
    check("the prompt names the verification command", "zig build test" in text, text[-300:])
    check("a plain workdir gets the general note only",
          "This is a zcli project" not in text, text[-300:])

    # A build.zig.zon naming zcli makes a project, and the walk finds it from
    # a subdirectory: commands are files under src/commands.
    project = os.path.join(root, "work-zcproj")
    sub = os.path.join(project, "src", "commands", "users")
    os.makedirs(sub, exist_ok=True)
    with open(os.path.join(project, "build.zig.zon"), "w") as f:
        f.write('.{ .name = .demo, .version = "0.1.0", .dependencies = .{ .zcli = .{ .url = "https://example.invalid/zcli" } } }\n')
    proc = env.run("Add a users create command.", sub)
    check("exit 0 in a zcli project", proc.returncode == 0, proc.stderr[-300:])
    text = body()
    check("the prompt says this is a zcli project",
          "This is a zcli project" in text, text[-300:])
    check("the project wording points at zcli guide and zcli tree",
          "zcli guide" in text and "zcli tree --show-options" in text, text[-300:])
    check("the project wording names src/commands as the command files",
          "src/commands" in text, text[-300:])
    return None


def case_queue(root):
    """Provider queue: the turn goes to a directory, no API server is involved."""
    print("queue")
    env = Env(root, "q")
    work = os.path.join(root, "work-q")
    qdir = os.path.join(root, "queue-q")
    os.makedirs(work, exist_ok=True)
    env.shared_config(1, provider="queue", api_base=qdir, queue_timeout_s=20)
    # No API key: the queue provider talks to a directory, not an endpoint.
    bare = env.env()
    bare.pop("SMOKE_KEY", None)
    answerer = threading.Thread(target=build_reply, args=(qdir, [{"kind": "text", "text": "queued answer"}]), daemon=True)
    answerer.start()
    cmd = [ZAIF, "-p", "Say hello through the queue.", "--session", env.session, "--workdir", work]
    proc = subprocess.run(cmd, env=bare, cwd=work, capture_output=True, text=True, timeout=60)
    answerer.join(timeout=10)
    check("queue turn exits 0 without an API key", proc.returncode == 0, proc.stderr[-400:])
    reqs = sorted(glob.glob(os.path.join(qdir, "*.request.json")))
    check("a request file was written", len(reqs) == 1, str(reqs))
    if reqs:
        with open(reqs[0]) as f:
            req = json.load(f)
        check("the request carries the prompt and the bash tool",
              req.get("system") and any("Say hello through the queue" in json.dumps(m) for m in req.get("items", []))
              and any(t.get("function", {}).get("name") == "bash" for t in req.get("tools", [])))
        check("the reply path is named in the request", req.get("reply", "").endswith(".reply.json"))
    transcript = env.transcript()
    check("the queued answer reached the transcript",
          any("queued answer" in json.dumps(m) for m in transcript))
    check("the run reported zero tokens", "in 0 (cached 0) out 0" in proc.stdout, proc.stdout[-400:])

    # A tool call in the reply is executed by zaif and the follow-up request
    # carries the tool result: the answering side never runs the command.
    env2 = Env(root, "q2")
    work2 = os.path.join(root, "work-q2")
    qdir2 = os.path.join(root, "queue-q2")
    os.makedirs(work2, exist_ok=True)
    env2.shared_config(1, provider="queue", api_base=qdir2, queue_timeout_s=20)
    marker2 = os.path.join(work2, "tool-ran")
    replies2 = [
        {"kind": "tool", "calls": [{"name": "bash", "args": {"command": "touch tool-ran"}}]},
        {"kind": "text", "text": "done after tool"},
    ]
    answerer2 = threading.Thread(target=build_reply, args=(qdir2, replies2), daemon=True)
    answerer2.start()
    bare2 = env2.env()
    bare2.pop("SMOKE_KEY", None)
    cmd2 = [ZAIF, "-p", "Run a tool through the queue.", "--session", env2.session, "--workdir", work2]
    proc2 = subprocess.run(cmd2, env=bare2, cwd=work2, capture_output=True, text=True, timeout=60)
    answerer2.join(timeout=10)
    check("queue tool turn exits 0", proc2.returncode == 0, proc2.stderr[-400:])
    check("the tool named by the queued reply ran in the workdir", os.path.exists(marker2))
    check("the final queued text reached the transcript",
          any("done after tool" in json.dumps(m) for m in env2.transcript()))
    reqs2 = sorted(glob.glob(os.path.join(qdir2, "*.request.json")))
    check("two requests were queued (tool call, then answer)", len(reqs2) == 2, str(reqs2))
    if len(reqs2) == 2:
        with open(reqs2[1]) as f:
            second = json.dumps(json.load(f))
        check("the second request carries the tool result", "tool-ran" in second or "exit" in second, second[-300:])
    return None

def case_skills(root):
    """Skills: the prompt lists the files of skills_dir, a project file overrides the global one."""
    print("skills")
    env = Env(root, "sk")
    work = os.path.join(root, "work-sk")
    os.makedirs(work, exist_ok=True)
    gdir = os.path.join(root, "skills-global")
    pdir = os.path.join(root, "skills-project")
    os.makedirs(gdir, exist_ok=True)
    os.makedirs(pdir, exist_ok=True)
    with open(os.path.join(gdir, "deploy.md"), "w") as f:
        f.write("# Deploy: how this machine ships a release\nrun make install\n")
    with open(os.path.join(gdir, "note.md"), "w") as f:
        f.write("\n")
    with open(os.path.join(gdir, "ignored.txt"), "w") as f:
        f.write("not a skill\n")
    with open(os.path.join(pdir, "deploy.md"), "w") as f:
        f.write("# Deploy (project): how this repository ships\nuse make dist\n")
    _, port, log = start_server(root, "sk", [{"kind": "text", "text": "ok"}])
    env.shared_config(port, skills_dir=gdir, project_skills_dir=pdir)
    proc = env.run("Say hello.", work)
    check("exit 0 with skills configured", proc.returncode == 0, proc.stderr[-300:])
    body = json.dumps(requests_of(log)[-1]["body"]) if requests_of(log) else ""
    check("the prompt names the skills paragraph", "Skills written for this machine" in body, body[-200:])
    check("a skill file is listed with its first line", "deploy.md" in body and "how this repository ships" in body, body[-300:])
    check("the project file replaced the global one", "project: how this repository ships" not in body or "Deploy (project)" in body, body[-300:])
    check("a non-md file is not listed", "ignored.txt" not in body)

    # `zaif skills` shows the same view without a model.
    bare = env.env()
    bare.pop("SMOKE_KEY", None)
    cli = subprocess.run([ZAIF, "skills", "--json", "--session", env.session], env=bare, cwd=work, capture_output=True, text=True, timeout=60)
    check("zaif skills --json exits 0", cli.returncode == 0, cli.stderr[-200:])
    try:
        doc = json.loads(cli.stdout)
        names = [s["name"] for s in doc.get("skills", [])]
        check("zaif skills lists the merged skills", names == ["deploy.md", "note.md"], str(names))
        deploy = [s for s in doc.get("skills", []) if s["name"] == "deploy.md"]
        check("the project override is the path shown", deploy and deploy[0]["path"].startswith(pdir), cli.stdout[:300])
        check("the override is reported as the project layer", deploy and deploy[0].get("layer") == "project", cli.stdout[:300])
        check("a file with no first line is flagged", any("warning" in s for s in doc.get("skills", [])), cli.stdout[:400])
    except ValueError:
        check("zaif skills --json is valid json", False, cli.stdout[:300])
    chk = subprocess.run([ZAIF, "skills", "--check", "--session", env.session], env=bare, cwd=work, capture_output=True, text=True, timeout=60)
    check("zaif skills --check exits 1 when a skill needs a look", chk.returncode == 1, chk.stdout[-200:])
    return None

def case_probe(root):
    """A request to an address that never answers fails inside the connect budget."""
    print("probe")
    env = Env(root, "pr")
    work = os.path.join(root, "work-pr")
    os.makedirs(work, exist_ok=True)
    env.shared_config(1, api_base="http://192.0.2.1/v1", request_max_retries=0)
    t0 = time.monotonic()
    # 192.0.2.1 is TEST-NET-1: a blackhole by RFC. The client's connect budget
    # is 30 s; without the probe the kernel would park for minutes.
    proc = env.run("Say hello.", work, timeout=90)
    elapsed = time.monotonic() - t0
    check("an unanswered connect fails instead of hanging", proc.returncode != 0 or "error" in proc.stderr.lower(), proc.stderr[-300:])
    check("the failure comes inside the connect budget, not the kernel timeout", elapsed < 75, "%.1fs" % elapsed)
    return None

def case_persona(root):
    """The persona file: <session>/persona.md reaches the prompt; persona_file overrides it."""
    print("persona")
    env = Env(root, "pe")
    work = os.path.join(root, "work-pe")
    os.makedirs(work, exist_ok=True)
    _, port, log = start_server(root, "pe", [{"kind": "text", "text": "ok"}])
    env.shared_config(port)

    # No file: the prompt has no persona block.
    proc = env.run("Say hello.", work)
    check("exit 0 without a persona file", proc.returncode == 0, proc.stderr[-300:])
    sys0 = system_text(requests_of(log)[-1]["body"])
    check("no persona block when there is no persona file", "## Persona" not in sys0, sys0[-200:])

    # The session's own persona.md is read with no config at all.
    with open(os.path.join(env.dir, "persona.md"), "w") as f:
        f.write("# Tone\nYou are a patient teacher who answers in short sentences.\n")
    proc = env.run("Say hello again.", work)
    check("exit 0 with a persona file", proc.returncode == 0, proc.stderr[-300:])
    body1 = requests_of(log)[-1]["body"]
    sys1 = system_text(body1)
    check("the session's persona.md reaches the system prompt", "patient teacher" in sys1, sys1[-300:])
    check("the prompt marks the persona block", "## Persona" in sys1)
    user_text = json.dumps([m for m in body1.get("messages", []) if m.get("role") == "user"])
    check("the persona stays out of the user messages", "patient teacher" not in user_text)

    # zaif persona shows the same text and where it comes from.
    cli = env.cli("persona", "--json", "--session", env.session)
    try:
        doc = json.loads(cli.stdout)
        check("zaif persona --json reports the file and the text",
              doc.get("has_persona") is True and "patient teacher" in doc.get("text", ""), cli.stdout[:300])
        check("zaif persona names the session file as the source", doc.get("source") == "session", str(doc.get("source")))
    except ValueError:
        check("zaif persona --json is valid json", False, cli.stdout[:200])

    # persona_file overrides the default location; a relative path is from the AI root.
    with open(os.path.join(env.ai, "house-persona.md"), "w") as f:
        f.write("# Values\nPrefer the truth over agreement.\n")
    env.config(persona_file="house-persona.md")
    proc = env.run("Say hello a third time.", work)
    check("exit 0 with persona_file", proc.returncode == 0, proc.stderr[-300:])
    sys2 = system_text(requests_of(log)[-1]["body"])
    check("persona_file replaces the session's persona.md",
          "Prefer the truth" in sys2 and "patient teacher" not in sys2, sys2[-300:])
    doc2 = json.loads(env.cli("persona", "--json", "--session", env.session).stdout)
    check("zaif persona reports persona_file as the source", doc2.get("source") == "persona_file", str(doc2)[:200])

    # The template --init writes is not a persona until it is edited.
    init = env.cli("persona", "--init", "--session", "pe2")
    check("zaif persona --init writes a starter file",
          init.returncode == 0 and os.path.exists(os.path.join(env.ai, "pe2", "persona.md")), init.stderr[-200:])
    doc3 = json.loads(env.cli("persona", "--json", "--session", "pe2").stdout)
    check("an unedited template is not a persona", doc3.get("has_persona") is False, str(doc3)[:200])
    pe2_dir = os.path.join(env.ai, "pe2")
    check("the starter persona is owner-only, as is its session dir",
          os.stat(os.path.join(pe2_dir, "persona.md")).st_mode & 0o777 == 0o600
          and os.stat(pe2_dir).st_mode & 0o777 == 0o700,
          oct(os.stat(pe2_dir).st_mode & 0o777))

    # A blank persona file is no persona either (the session file is in use again).
    env.config(persona_file="")
    with open(os.path.join(env.dir, "persona.md"), "w") as f:
        f.write("   \n")
    proc = env.run("Say hello a fourth time.", work)
    check("exit 0 with a blank persona file", proc.returncode == 0, proc.stderr[-300:])
    sys3 = system_text(requests_of(log)[-1]["body"])
    check("a blank persona file adds no persona block", "## Persona" not in sys3, sys3[-200:])
    return None

def case_facet(root):
    """Persona facets: a named voice replaces persona.md and shares one memory store."""
    print("facet")
    env = Env(root, "fa")
    work = os.path.join(root, "work-fa")
    os.makedirs(work, exist_ok=True)
    _, port, log = start_server(root, "fa", [{"kind": "text", "text": "ok"}])
    env.shared_config(port)

    # Before a facet is set, the session's own persona.md is the persona.
    with open(os.path.join(env.dir, "persona.md"), "w") as f:
        f.write("# Persona\nYou are a patient teacher who answers in short sentences.\n")
    proc = env.run("Say hello.", work)
    check("exit 0 with a session persona", proc.returncode == 0, proc.stderr[-300:])
    sys0 = system_text(requests_of(log)[-1]["body"])
    check("the session persona reaches the prompt", "patient teacher" in sys0, sys0[-200:])

    # Prepare a session-only memory fact and a shared facet memory fact.
    session_mem = os.path.join(env.dir, "memory")
    os.makedirs(session_mem, exist_ok=True)
    with open(os.path.join(session_mem, "index.md"), "w") as f:
        f.write("- SESSION-ONLY fact: never shown with a facet\n")
    shared_mem = os.path.join(env.ai, "memory")
    os.makedirs(shared_mem, exist_ok=True)
    with open(os.path.join(shared_mem, "index.md"), "w") as f:
        f.write("- SHARED-FACET fact: one store for every facet\n")

    facets = os.path.join(env.ai, "facets")
    os.makedirs(facets, exist_ok=True)
    facet_file = os.path.join(facets, "engineer.md")
    with open(facet_file, "w") as f:
        f.write("# Engineer\nYou are a terse engineer who prefers numbers and code.\n")
    env.config(facet="engineer")

    proc = env.run("Say hello again.", work)
    check("exit 0 with a facet", proc.returncode == 0, proc.stderr[-300:])
    sys1 = system_text(requests_of(log)[-1]["body"])
    check("the facet text replaces persona.md in the system prompt",
          "terse engineer" in sys1 and "patient teacher" not in sys1, sys1[-300:])
    check("the facet is read as the Persona block", "## Persona" in sys1)
    check("stderr names the facet file", "engineer.md" in proc.stderr and "facet" in proc.stderr, proc.stderr[-200:])
    check("a facet session reads the shared memory at the AI root",
          "SHARED-FACET fact" in sys1 and "SESSION-ONLY fact" not in sys1, sys1[-300:])
    check("the prompt names the shared memory directory", "Directory: " + shared_mem in sys1)
    check("the shared memory directory is owner-only",
          os.stat(shared_mem).st_mode & 0o777 == 0o700, oct(os.stat(shared_mem).st_mode & 0o777))

    doc = json.loads(env.cli("memory", "--json", "--session", env.session).stdout)
    check("zaif memory reports the facet as the source",
          doc.get("source") == "facet" and doc.get("dir") == shared_mem, json.dumps(doc)[:250])
    doc = json.loads(env.cli("persona", "--json", "--session", env.session).stdout)
    check("zaif persona reports the facet file as the persona",
          doc.get("source") == "facet" and "terse engineer" in doc.get("text", ""), json.dumps(doc)[:250])

    listing = env.cli("facet", "list", "--json")
    try:
        doc = json.loads(listing.stdout)
        rows = {r.get("name"): r for r in doc.get("facets", [])}
        check("zaif facet list --json lists the facet file",
              doc.get("dir") == facets and "engineer" in rows, listing.stdout[:300])
        row = rows.get("engineer", {})
        check("the facet row carries path, summary and exists",
              row.get("path") == facet_file and row.get("summary") == "Engineer" and row.get("exists") is True,
              str(row)[:250])
    except ValueError:
        check("zaif facet list --json is valid json", False, listing.stdout[:200])
    doc = json.loads(env.cli("facet", "list", "--json", "--session", env.session).stdout)
    check("zaif facet list --session marks the selected facet", doc.get("selected") == "engineer", str(doc)[:200])
    text = env.cli("facet", "list").stdout
    check("zaif facet list prints the name and summary", "engineer" in text and "Engineer" in text, text[:200])

    # facet use writes the session config and names the file a run will read.
    fb = Env(root, "fb")
    os.makedirs(fb.dir, exist_ok=True)
    with open(os.path.join(fb.dir, "config.json"), "w") as f:
        json.dump({"max_turns": 7}, f)
    used = env.cli("facet", "use", "engineer", "--session", "fb")
    check("zaif facet use exits 0", used.returncode == 0, used.stderr[-300:])
    check("zaif facet use says which file will be read", facet_file in used.stderr, used.stderr[-300:])
    with open(os.path.join(fb.dir, "config.json")) as f:
        cfg = json.load(f)
    check("zaif facet use writes facet into the session config", cfg.get("facet") == "engineer", str(cfg)[:200])
    check("zaif facet use leaves the other config keys alone", cfg.get("max_turns") == 7, str(cfg)[:200])
    proc = fb.run("Say hello from fb.", work)
    check("the session switched with facet use reads the facet",
          proc.returncode == 0 and "terse engineer" in system_text(requests_of(log)[-1]["body"]), proc.stderr[-300:])

    missing = env.cli("facet", "use", "nobody", "--session", "fb")
    check("zaif facet use refuses a facet whose file does not exist",
          missing.returncode != 0 and "nobody.md" in missing.stderr, missing.stderr[-300:])

    # zaif facet init writes a starter template; until edited it is not a persona.
    init = env.cli("facet", "init", "writer", "--session", env.session)
    writer = os.path.join(facets, "writer.md")
    check("zaif facet init writes a starter facet file", init.returncode == 0 and os.path.exists(writer), init.stderr[-200:])
    check("the starter facet is owner-only", os.stat(writer).st_mode & 0o777 == 0o600,
          oct(os.stat(writer).st_mode & 0o777))
    env.config(facet="writer")
    proc = env.run("Say hello to the writer.", work)
    sys2 = system_text(requests_of(log)[-1]["body"])
    check("an unedited facet template is not a persona", proc.returncode == 0 and "## Persona" not in sys2, sys2[-200:])
    check("a blank facet gets a stderr note and no persona block",
          "facet \"writer\"" in proc.stderr and "no persona block" in proc.stderr, proc.stderr[-300:])

    # An invalid name is refused with exit code 2, never treated as a path.
    bad = env.cli("facet", "init", "../evil")
    check("zaif facet init rejects an invalid name with exit 2",
          bad.returncode == 2 and "invalid facet name" in bad.stderr, bad.stderr[-200:])
    with open(os.path.join(env.dir, "config.json")) as f:
        cfg = json.load(f)
    cfg["facet"] = "../evil"
    with open(os.path.join(env.dir, "config.json"), "w") as f:
        json.dump(cfg, f)
    before = len(requests_of(log))
    proc = env.run("This must not run.", work)
    check("a run with an invalid facet name exits 2 before a request",
          proc.returncode == 2 and "invalid facet name" in proc.stderr and len(requests_of(log)) == before,
          proc.stderr[-300:])

    # A facet whose file is missing adds no persona block, with a note.
    env.config(facet="ghost")
    proc = env.run("Say hello to nobody.", work)
    sys3 = system_text(requests_of(log)[-1]["body"])
    check("a missing facet file leaves no persona block", proc.returncode == 0 and "## Persona" not in sys3, sys3[-200:])
    check("a missing facet file is noted on stderr", "ghost" in proc.stderr and "no file at" in proc.stderr, proc.stderr[-300:])

    # facets_dir moves the directory, relative to the AI root.
    voices = os.path.join(env.ai, "voices")
    os.makedirs(voices, exist_ok=True)
    with open(os.path.join(voices, "analyst.md"), "w") as f:
        f.write("# Analyst\nYou are a calm analyst who shows the evidence first.\n")
    env.config(facet="analyst", facets_dir="voices")
    proc = env.run("Say hello to the analyst.", work)
    sys4 = system_text(requests_of(log)[-1]["body"])
    check("facets_dir overrides the facets directory", "calm analyst" in sys4, sys4[-200:])
    return None

def case_facet_switch(root):
    """--facet overrides one run only; REPL /facet switches, persists and rebuilds the prompt."""
    print("facet-switch")
    env = Env(root, "fsw")
    work = os.path.join(root, "work-fsw")
    os.makedirs(work, exist_ok=True)
    _, port, log = start_server(root, "fsw", [{"kind": "text", "text": "ok"}])
    env.shared_config(port)
    env.config(model="deepseek-chat", provider="openai-chat",
               api_base="http://127.0.0.1:%d/v1" % port, api_key_env="SMOKE_KEY")

    fdir = os.path.join(env.ai, "facets")
    os.makedirs(fdir, exist_ok=True)
    with open(os.path.join(fdir, "engineer.md"), "w") as f:
        f.write("# Engineer\nYou are a terse engineer.\n")
    with open(os.path.join(fdir, "poet.md"), "w") as f:
        f.write("# Poet\nYou are a short-verse poet.\n")
    with open(os.path.join(env.dir, "persona.md"), "w") as f:
        f.write("# Persona\nYou are a patient teacher.\n")
    sess_mem = os.path.join(env.dir, "memory")
    os.makedirs(sess_mem, exist_ok=True)
    with open(os.path.join(sess_mem, "index.md"), "w") as f:
        f.write("- SESSION-ONLY fact\n")
    shared_mem = os.path.join(env.ai, "memory")
    os.makedirs(shared_mem, exist_ok=True)
    with open(os.path.join(shared_mem, "index.md"), "w") as f:
        f.write("- SHARED-FACET fact\n")

    # One-shot: --facet applies to this run only.
    proc = env.run("Say hello.", work, extra=["--facet", "engineer"])
    check("--facet one-shot run exits 0", proc.returncode == 0, proc.stderr[-300:])
    sys1 = system_text(requests_of(log)[-1]["body"])
    check("--facet puts the facet in the system prompt",
          "terse engineer" in sys1 and "patient teacher" not in sys1, sys1[-300:])
    check("--facet moves the prompt to the shared memory store",
          "SHARED-FACET fact" in sys1 and "SESSION-ONLY fact" not in sys1, sys1[-300:])
    with open(os.path.join(env.dir, "config.json")) as f:
        cfg = json.load(f)
    check("--facet is not saved to the session config", not cfg.get("facet"), str(cfg)[:200])

    # An invalid name exits 2 and a missing file exits 1, both before a request.
    before = len(requests_of(log))
    bad = env.run("This must not run.", work, extra=["--facet", "../evil"])
    check("--facet rejects an invalid name with exit 2",
          bad.returncode == 2 and "invalid facet name" in bad.stderr and len(requests_of(log)) == before,
          bad.stderr[-200:])
    missing = env.run("This must not run.", work, extra=["--facet", "ghost"])
    check("--facet refuses a facet whose file does not exist",
          missing.returncode == 1 and "ghost.md" in missing.stderr and len(requests_of(log)) == before,
          missing.stderr[-200:])
    with open(os.path.join(env.dir, "config.json")) as f:
        cfg = json.load(f)
    check("a refused --facet leaves the config unchanged", not cfg.get("facet"), str(cfg)[:200])

    # REPL: /facet prints the current one; /facet NAME persists and is active next turn.
    before = len(requests_of(log))
    repl = subprocess.run(
        [ZAIF, "--session", env.session], cwd=work, env=env.env(),
        input="/facet\n/facet engineer\n/facet\nfirst turn\n/facet poet\nsecond turn\n/facet ghost\n/facet\n/quit\n",
        capture_output=True, text=True, timeout=120)
    check("repl /facet exits 0", repl.returncode == 0, repl.stderr[-300:])
    out = repl.stdout
    check("repl /facet with no name prints the current facet",
          "facet: none" in out and "facet: engineer" in out and "facet: poet" in out, out[:400])
    check("repl /facet persists the name", "facet switched, persisted" in out, out[-300:])
    with open(os.path.join(env.dir, "config.json")) as f:
        cfg = json.load(f)
    check("repl /facet writes the facet into the session config", cfg.get("facet") == "poet", str(cfg)[:200])
    reqs = requests_of(log)[before:]
    check("repl /facet runs a request for each task", len(reqs) == 2, str(len(reqs)))
    if len(reqs) == 2:
        first_sys = system_text(reqs[0]["body"])
        second_sys = system_text(reqs[1]["body"])
        check("the turn after /facet engineer uses the engineer voice",
              "terse engineer" in first_sys and "patient teacher" not in first_sys, first_sys[-300:])
        check("the turn after /facet poet rebuilds the persona block",
              "short-verse poet" in second_sys and "terse engineer" not in second_sys, second_sys[-300:])
        check("the rebuilt prompt reads the shared memory store",
              "SHARED-FACET fact" in second_sys and "SESSION-ONLY fact" not in second_sys, second_sys[-300:])
    check("repl /facet refuses a missing facet file and keeps the current one",
          "no facet file at" in out and "ghost.md" in out,
          out[-300:])

    # A REPL started with --facet uses the override but does not save it.
    env2 = Env(root, "fsw-repl")
    os.makedirs(env2.dir, exist_ok=True)
    repl2 = subprocess.run(
        [ZAIF, "--session", env2.session, "--facet", "poet"], cwd=work, env=env2.env(),
        input="say hi\n/facet\n/model deepseek-chat\n/quit\n", capture_output=True, text=True, timeout=60)
    check("--facet with the REPL exits 0", repl2.returncode == 0, repl2.stderr[-300:])
    check("--facet at REPL start reaches the prompt",
          "short-verse poet" in system_text(requests_of(log)[-1]["body"]),
          system_text(requests_of(log)[-1]["body"])[-300:])
    check("the REPL prints the override as the current facet", "facet: poet" in repl2.stdout, repl2.stdout[-200:])
    with open(os.path.join(env2.dir, "config.json")) as f:
        cfg2 = json.load(f)
    check("--facet at REPL start is not persisted, even after another REPL config save",
          not cfg2.get("facet") and cfg2.get("model") == "deepseek-chat", str(cfg2)[:200])
    return None

def case_memory(root):
    """The memory index: the agent's curated index.md reaches the prompt; memory_dir overrides it."""
    print("memory")
    env = Env(root, "me")
    work = os.path.join(root, "work-me")
    os.makedirs(work, exist_ok=True)
    _, port, log = start_server(root, "me", [{"kind": "text", "text": "ok"}])
    env.shared_config(port)

    proc = env.run("Say hello.", work)
    check("exit 0 on a session with no memory yet", proc.returncode == 0, proc.stderr[-300:])
    sys0 = system_text(requests_of(log)[-1]["body"])
    check("the prompt has a memory index block", "## Memory index" in sys0, sys0[-200:])
    check("with no index the prompt says so", "No memory yet" in sys0)
    memdir = os.path.join(env.dir, "memory")
    check("the run creates the memory directory", os.path.isdir(memdir))
    check("the memory directory is owner-only", os.stat(memdir).st_mode & 0o777 == 0o700, oct(os.stat(memdir).st_mode & 0o777))

    # The agent curates index.md and note files: the index and note names show next run.
    with open(os.path.join(memdir, "index.md"), "w") as f:
        f.write("# Memory index\n- prefers terse answers; see terse.md\n")
    with open(os.path.join(memdir, "terse.md"), "w") as f:
        f.write("always answer in one line\n")
    proc = env.run("Say hello again.", work)
    sys1 = system_text(requests_of(log)[-1]["body"])
    check("the memory index reaches the system prompt", "prefers terse answers" in sys1, sys1[-300:])
    check("the prompt lists the note files", "terse.md" in sys1)
    check("the note text itself is not inlined", "always answer in one line" not in sys1)

    doc = json.loads(env.cli("memory", "--json", "--session", env.session).stdout)
    check("zaif memory --json reports the index and the notes",
          doc.get("has_memory") is True and "terse" in doc.get("text", "") and doc.get("notes") == ["terse.md"],
          json.dumps(doc)[:300])
    check("zaif memory names the session store as the source", doc.get("source") == "session", str(doc.get("source")))

    # memory_dir points several sessions at one store; a relative path is from the AI root.
    shared = os.path.join(env.ai, "shared-mem")
    os.makedirs(shared, exist_ok=True)
    with open(os.path.join(shared, "index.md"), "w") as f:
        f.write("- shared fact: the staging host is stg.internal\n")
    env.config(memory_dir="shared-mem")
    proc = env.run("Say hello a third time.", work)
    sys2 = system_text(requests_of(log)[-1]["body"])
    check("memory_dir replaces the session's memory",
          "staging host is stg.internal" in sys2 and "prefers terse answers" not in sys2, sys2[-300:])
    doc2 = json.loads(env.cli("memory", "--json", "--session", env.session).stdout)
    check("zaif memory reports memory_dir as the source", doc2.get("source") == "memory_dir", str(doc2)[:200])

    # --init writes a starter index; until edited it is not a memory.
    init = env.cli("memory", "--init", "--session", "me2")
    check("zaif memory --init writes a starter index",
          init.returncode == 0 and os.path.exists(os.path.join(env.ai, "me2", "memory", "index.md")), init.stderr[-200:])
    doc3 = json.loads(env.cli("memory", "--json", "--session", "me2").stdout)
    check("an unedited memory template is not a memory", doc3.get("has_memory") is False, str(doc3)[:200])
    return None

def case_log(root):
    """The life log: one JSON line per finished task, read by zaif log."""
    print("log")
    env = Env(root, "lo")
    work = os.path.join(root, "work-lo")
    os.makedirs(work, exist_ok=True)
    _, port, log = start_server(root, "lo", [{"kind": "text", "text": "ok"}])
    env.shared_config(port)

    proc = env.run("Say hello to the life log.", work)
    check("exit 0", proc.returncode == 0, proc.stderr[-300:])
    lpath = os.path.join(env.ai, "life.log")
    check("the run wrote the life log", os.path.exists(lpath))
    with open(lpath) as f:
        entries = [json.loads(line) for line in f if line.strip()]
    # Every smoke case shares the AI directory root, so the life log already
    # holds the earlier cases' tasks: count this session's entries.
    mine = [e for e in entries if e.get("session") == "lo"]
    check("one line per task", len(mine) == 1, str(len(mine)))
    e = mine[-1]
    check("the entry names the session, outcome and model",
          e.get("outcome") == "done" and e.get("model") == "deepseek-chat", str(e)[:200])
    check("the entry names the workdir and the task",
          e.get("workdir") == work and "life log" in e.get("task", ""), str(e)[:200])
    check("the entry has the per-task turns and tokens", e.get("turns") == 1 and e.get("input_tokens", 0) > 0, str(e)[:200])
    check("the timestamp is UTC iso", len(e.get("ts", "")) == 20 and e.get("ts", "").endswith("Z"), str(e.get("ts")))

    doc = json.loads(env.cli("log", "--json", "--session", "lo").stdout)
    check("zaif log --json returns the entry", isinstance(doc, list) and len(doc) == 1 and doc[0].get("session") == "lo", str(doc)[:200])
    text = env.cli("log", "--session", "lo").stdout
    check("zaif log prints a line with the task", "Say hello to the life log." in text and "lo" in text, text[:200])
    other = json.loads(env.cli("log", "--json", "--session", "nope").stdout)
    check("--session filters the entries", other == [], str(other)[:100])

    proc = env.run("one more task", work)
    check("a second task exits 0", proc.returncode == 0, proc.stderr[-200:])
    doc = json.loads(env.cli("log", "--json", "--session", "lo", "--limit", "1").stdout)
    check("--limit 1 gives the latest entry", len(doc) == 1 and "one more task" in doc[0].get("task", ""), str(doc)[:200])
    all_entries = json.loads(env.cli("log", "--json", "--session", "lo").stdout)
    check("two runs make two lines", len(all_entries) == 2, str(len(all_entries)))

    with open(lpath) as f:
        before_off = len([line for line in f if line.strip()])
    env.config(life_log=False)
    proc = env.run("no log please", work)
    check("a run with life_log false exits 0", proc.returncode == 0, proc.stderr[-200:])
    with open(lpath) as f:
        after = [line for line in f if line.strip()]
    check("life_log false adds no line", len(after) == before_off, str(len(after)))
    return None


def case_commands(root):
    """The command registry remembers successful bash commands and names the top ones in the prompt."""
    print("commands")
    env = Env(root, "cmd")
    # A fresh AI root: every other smoke case shares the root's registry.
    env.ai = os.path.join(root, "ai-commands")
    env.dir = os.path.join(env.ai, "cmd")
    os.makedirs(env.dir, exist_ok=True)
    work = os.path.join(root, "work-cmd")
    bindir = os.path.join(root, "bin-commands")
    os.makedirs(work, exist_ok=True)
    os.makedirs(bindir, exist_ok=True)
    tool = os.path.join(bindir, "zaif-smoke-registry-tool")
    with open(tool, "w") as f:
        f.write("#!/bin/sh\nif [ \"$1\" = fail ]; then echo boom; exit 3; fi\necho registry-tool-ran\n")
    os.chmod(tool, 0o755)
    env.path_prepend = bindir

    _, port, log = start_server(root, "commands", [
        {"kind": "tool", "calls": [{"name": "bash", "args": {
            "command": "ls . && zaif-smoke-registry-tool first", "description": "run the probe"}}]},
        {"kind": "text", "text": "first run done"},
        {"kind": "tool", "calls": [{"name": "bash", "args": {
            "command": "zaif-smoke-registry-tool fail", "description": "run the probe and fail"}}]},
        {"kind": "text", "text": "second run done"},
        {"kind": "text", "text": "third run done"},
        {"kind": "tool", "calls": [{"name": "bash", "args": {
            "command": "zaif-smoke-registry-tool again", "description": "run the probe again"}}]},
        {"kind": "text", "text": "disabled run done"},
    ])
    env.shared_config(port)

    proc = env.run("Use the registry tool.", work)
    check("the first run exits 0", proc.returncode == 0, proc.stderr[-300:])
    reg = os.path.join(env.ai, "command-registry.json")
    check("the run wrote the command registry", os.path.exists(reg))
    if not os.path.exists(reg):
        return None
    check("the registry file is owner-only", os.stat(reg).st_mode & 0o777 == 0o600,
          oct(os.stat(reg).st_mode & 0o777))
    with open(reg) as f:
        doc = json.load(f)
    by_name = {c.get("name"): c for c in doc.get("commands", [])}
    entry = by_name.get("zaif-smoke-registry-tool", {})
    check("a successful command is recorded once",
          entry.get("uses") == 1 and entry.get("ok") == 1, str(doc)[:300])
    check("ls is not recorded", "ls" not in by_name, str(list(by_name))[:200])
    check("the file says version 1", doc.get("version") == 1, doc.get("version"))
    check("the first prompt has no paid-off note yet",
          "Commands that have paid off before" not in system_text(requests_of(log)[0]["body"]))

    proc = env.run("Use the registry tool again, badly.", work)
    check("the second run exits 0", proc.returncode == 0, proc.stderr[-300:])
    reqs = requests_of(log)
    second = reqs[2:4]
    check("the second run made two requests", len(second) == 2, str(len(reqs)))
    if len(second) == 2:
        sys_second = system_text(second[1]["body"])
        check("the prompt names the command that paid off",
              "Commands that have paid off before:" in sys_second
              and "zaif-smoke-registry-tool (1 ok / 1)" in sys_second, sys_second[-400:])
        check("the note is the same in every request of the run",
              system_text(second[0]["body"]) == sys_second)
    with open(reg) as f:
        doc = json.load(f)
    entry = {c.get("name"): c for c in doc.get("commands", [])}.get("zaif-smoke-registry-tool", {})
    check("a failed call counts a use but not a success",
          entry.get("uses") == 2 and entry.get("ok") == 1, str(entry))

    proc = env.run("Just answer this one.", work)
    check("the third run exits 0", proc.returncode == 0, proc.stderr[-300:])
    sys_third = system_text(requests_of(log)[-1]["body"])
    check("the note now shows the failure in the totals",
          "zaif-smoke-registry-tool (1 ok / 2)" in sys_third, sys_third[-300:])

    out = env.cli("commands", "--json")
    try:
        cli_doc = json.loads(out.stdout)
    except ValueError:
        cli_doc = {}
    rows = {c.get("name"): c for c in cli_doc.get("commands", [])}
    row = rows.get("zaif-smoke-registry-tool", {})
    check("zaif commands --json reads the registry",
          out.returncode == 0 and row.get("uses") == 2 and row.get("ok") == 1,
          (out.returncode, out.stdout[:200], out.stderr[-200:]))
    text = env.cli("commands").stdout
    check("zaif commands prints the command and its counts",
          "zaif-smoke-registry-tool" in text and "1 ok / 2" in text, text[:300])

    # command_registry: false turns both the recording and the note off.
    env.config(model="deepseek-chat", provider="openai-chat",
               api_base="http://127.0.0.1:%d/v1" % port, api_key_env="SMOKE_KEY",
               command_registry=False)
    proc = env.run("Do not record this one.", work)
    check("the disabled run exits 0", proc.returncode == 0, proc.stderr[-300:])
    sys_off = system_text(requests_of(log)[-1]["body"])
    check("command_registry false removes the note", "Commands that have paid off before" not in sys_off)
    with open(reg) as f:
        doc = json.load(f)
    entry = {c.get("name"): c for c in doc.get("commands", [])}.get("zaif-smoke-registry-tool", {})
    check("command_registry false records nothing",
          entry.get("uses") == 2 and entry.get("ok") == 1, str(entry))
    return None


def case_migrate(root):
    """An old-style session is upgraded to format 1; --dry-run and --check write nothing."""
    print("migrate")
    env = Env(root, "mig")
    work = os.path.join(root, "work-mig")
    os.makedirs(work, exist_ok=True)
    _, port, _ = start_server(root, "mig", [{"kind": "text", "text": "still here"}])
    env.shared_config(port)
    env.config(model="deepseek-chat", provider="openai-chat",
               api_base="http://127.0.0.1:%d/v1" % port, api_key_env="SMOKE_KEY")

    old_items = [{"role": "user", "content": "old task"},
                 {"role": "assistant", "content": "old answer"}]
    transcript_path = os.path.join(env.dir, "transcript.json")
    meta_path = os.path.join(env.dir, "state", "meta.json")
    os.makedirs(os.path.dirname(meta_path), exist_ok=True)
    with open(transcript_path, "w") as f:
        json.dump({"items": old_items}, f)
    with open(meta_path, "w") as f:
        json.dump({"version": "0.1", "turn": 1, "saved_len": 2,
                   "transcript_sha": "stale"}, f)

    def snapshot():
        out = {}
        for base, _, files in os.walk(env.dir):
            for name in files:
                p = os.path.join(base, name)
                with open(p, "rb") as f:
                    out[os.path.relpath(p, env.dir)] = f.read()
        return out

    before = snapshot()
    chk = env.cli("migrate", "--check", "--session", "mig")
    check("--check sees a session that needs migration",
          chk.returncode == 1 and "needs migration" in chk.stdout, (chk.returncode, chk.stdout[-300:]))
    check("--check writes nothing", snapshot() == before)

    dry = env.cli("migrate", "--dry-run", "--session", "mig")
    check("--dry-run says what would change",
          dry.returncode == 0 and "would migrate" in dry.stdout, (dry.returncode, dry.stdout[-300:]))
    check("--dry-run writes nothing", snapshot() == before)

    mig = env.cli("migrate", "--session", "mig")
    check("migrate exits 0", mig.returncode == 0, mig.stderr[-300:])
    check("the report names the files it changed", "transcript.json" in mig.stdout and "meta.json" in mig.stdout,
          mig.stdout[-300:])
    with open(transcript_path) as f:
        doc = json.load(f)
    with open(meta_path) as f:
        meta = json.load(f)
    check("transcript gained integer version 1",
          doc.get("version") == 1 and isinstance(doc.get("version"), int), doc.get("version"))
    check("the transcript items are unchanged", doc.get("items") == old_items)
    check("meta version became integer 1",
          meta.get("version") == 1 and isinstance(meta.get("version"), int), meta.get("version"))
    with open(transcript_path, "rb") as f:
        new_bytes = f.read()
    check("meta transcript_sha matches the new transcript bytes",
          meta.get("transcript_sha") == hashlib.sha256(new_bytes).hexdigest(), meta.get("transcript_sha"))
    backups = glob.glob(os.path.join(env.dir, "state", "pre-migrate-*.bak"))
    check("a backup of each changed file was written", len(backups) >= 2, backups)
    check("the transcript backup holds the old bytes",
          any(open(b, "rb").read() == before["transcript.json"] for b in backups))

    after = snapshot()
    again = env.cli("migrate", "--session", "mig")
    check("a second migrate is a no-op", again.returncode == 0 and "up to date" in again.stdout,
          again.stdout[-200:])
    check("the second migrate changes no bytes", snapshot() == after)
    chk2 = env.cli("migrate", "--check", "--session", "mig")
    check("--check exits 0 after migration", chk2.returncode == 0, chk2.returncode)

    listed = env.cli("--list", "--json")
    try:
        names = [row.get("name") for row in json.loads(listed.stdout)]
    except ValueError:
        names = []
    check("--list still reads the migrated session", listed.returncode == 0 and "mig" in names,
          listed.stdout[:200])

    proc = env.run("Continue after the migration.", work)
    check("the migrated session still runs", proc.returncode == 0, proc.stderr[-300:])
    text = json.dumps(env.transcript())
    check("the old transcript is kept and the new task appended",
          "old answer" in text and "Continue after the migration." in text and "still here" in text,
          text[:200])

    # A whole-root migrate visits every valid session, not just the default.
    alt = os.path.join(root, "ai-mig-all")
    for name in ("one", "two"):
        os.makedirs(os.path.join(alt, name, "state"), exist_ok=True)
        with open(os.path.join(alt, name, "transcript.json"), "w") as f:
            json.dump({"items": [{"role": "user", "content": name}]}, f)
        with open(os.path.join(alt, name, "state", "meta.json"), "w") as f:
            json.dump({"version": "0.1"}, f)
    allenv = dict(env.env(), ZAIF_AI_DIR=alt)
    allrun = subprocess.run([ZAIF, "migrate"], env=allenv, capture_output=True, text=True, timeout=60)
    docs = [json.load(open(os.path.join(alt, name, "transcript.json"))) for name in ("one", "two")]
    check("migrate without --session visits every session",
          allrun.returncode == 0 and all(d.get("version") == 1 for d in docs),
          (allrun.returncode, allrun.stderr[-200:]))
    return None


def case_export(root):
    """Export a session to a tar.gz, delete it, import it elsewhere, list it and continue it."""
    print("export")
    env = Env(root, "exp")
    work = os.path.join(root, "work-exp")
    os.makedirs(work, exist_ok=True)
    _, port, log = start_server(root, "exp", [
        {"kind": "text", "text": "first answer"},
        {"kind": "text", "text": "second answer"},
    ])
    env.shared_config(port)
    first = env.run("remember the first task", work)
    check("the session runs before export", first.returncode == 0, first.stderr[-300:])

    archive = os.path.join(root, "exp.tar.gz")
    out = env.cli("export", "--session", "exp", "-o", archive)
    check("export exits 0 and writes the archive",
          out.returncode == 0 and os.path.isfile(archive), out.stderr[-300:])
    check("export names the session and the file it wrote",
          "exp" in out.stdout and archive in out.stdout, out.stdout[-200:])
    with tarfile.open(archive, "r:gz") as tf:
        names = tf.getnames()
        manifest = json.load(tf.extractfile("manifest.json"))
    check("the archive manifest carries format, version, date and session name",
          manifest.get("kind") == "zaif-session-export" and manifest.get("format") == 1
          and manifest.get("sessions") == ["exp"] and bool(manifest.get("zaif_version"))
          and isinstance(manifest.get("created_at"), int), manifest)
    check("the archive has the session files",
          "sessions/exp/config.json" in names and "sessions/exp/transcript.json" in names
          and "sessions/exp/state/meta.json" in names, names[:30])
    check("the archive skips runtime files",
          not any("session.lock" in n or "last_good" in n or n.endswith("attach.sock")
                  or n.endswith(".tmp") for n in names), names)

    rm = env.cli("--rm", "exp")
    check("--rm deletes the session after export",
          rm.returncode == 0 and not os.path.exists(env.dir), rm.stderr[-200:])

    ai2 = os.path.join(root, "ai-export-new")
    env2 = dict(env.env(), ZAIF_AI_DIR=ai2)
    imp = subprocess.run([ZAIF, "import", archive], env=env2, capture_output=True,
                         text=True, timeout=60)
    check("import exits 0 into a fresh AI directory", imp.returncode == 0, imp.stderr[-300:])
    check("import names the restored session", "exp" in imp.stdout, imp.stdout[-200:])
    check("the imported session directory exists", os.path.isdir(os.path.join(ai2, "exp")))

    listed = subprocess.run([ZAIF, "--list", "--json"], env=env2, capture_output=True,
                            text=True, timeout=60)
    try:
        rows = [r for r in json.loads(listed.stdout) if r.get("name") == "exp"]
    except ValueError:
        rows = []
    check("--list sees the imported session with its turns",
          listed.returncode == 0 and len(rows) == 1 and rows[0].get("turns", 0) >= 1
          and rows[0].get("model") == "deepseek-chat", listed.stdout[:300])

    file_mode = os.stat(os.path.join(ai2, "exp", "transcript.json")).st_mode & 0o777
    dir_mode = os.stat(os.path.join(ai2, "exp")).st_mode & 0o777
    check("imported files are owner-only", file_mode == 0o600 and dir_mode == 0o700,
          (oct(file_mode), oct(dir_mode)))

    cont = subprocess.run([ZAIF, "-p", "continue after the import", "--session", "exp",
                           "--workdir", work], env=env2, capture_output=True, text=True,
                          timeout=90)
    check("the imported session still runs", cont.returncode == 0, cont.stderr[-300:])
    with open(os.path.join(ai2, "exp", "transcript.json")) as f:
        text = json.dumps(json.load(f))
    check("the old transcript is kept and the new task appended",
          "remember the first task" in text and "first answer" in text
          and "continue after the import" in text and "second answer" in text, text[:300])
    check("the imported session used the provider again", len(requests_of(log)) >= 2,
          len(requests_of(log)))

    clash = subprocess.run([ZAIF, "import", archive], env=env2, capture_output=True,
                           text=True, timeout=60)
    check("import refuses an existing session", clash.returncode == 1 and "SessionExists" in clash.stderr,
          clash.stderr[-200:])
    forced = subprocess.run([ZAIF, "import", archive, "--force"], env=env2, capture_output=True,
                            text=True, timeout=60)
    check("--force replaces the existing session", forced.returncode == 0, forced.stderr[-200:])

    renamed = subprocess.run([ZAIF, "import", archive, "--session", "exp-copy"], env=env2,
                             capture_output=True, text=True, timeout=60)
    check("import --session renames a single-session archive",
          renamed.returncode == 0 and os.path.isdir(os.path.join(ai2, "exp-copy")),
          renamed.stderr[-200:])

    all_archive = os.path.join(root, "exp-all.tar.gz")
    allout = subprocess.run([ZAIF, "export", "--all", "-o", all_archive, "--json"], env=env2,
                            capture_output=True, text=True, timeout=60)
    try:
        report = json.loads(allout.stdout)
    except ValueError:
        report = {}
    check("export --all --json reports every session",
          allout.returncode == 0 and sorted(report.get("sessions", [])) == ["exp", "exp-copy"],
          allout.stdout[:200])
    with tarfile.open(all_archive, "r:gz") as tf:
        all_manifest = json.load(tf.extractfile("manifest.json"))
    check("one --all archive holds both sessions",
          sorted(all_manifest.get("sessions", [])) == ["exp", "exp-copy"], all_manifest)

    ai3 = os.path.join(root, "ai-export-all")
    env3 = dict(env.env(), ZAIF_AI_DIR=ai3)
    impall = subprocess.run([ZAIF, "import", all_archive], env=env3, capture_output=True,
                            text=True, timeout=60)
    check("import restores an --all archive",
          impall.returncode == 0 and os.path.isdir(os.path.join(ai3, "exp"))
          and os.path.isdir(os.path.join(ai3, "exp-copy")), impall.stderr[-200:])

    # A hand-made archive with a path that would escape the session directory
    # must be refused before anything is written.
    evil = os.path.join(root, "exp-evil.tar.gz")
    evil_manifest = json.dumps({"kind": "zaif-session-export", "format": 1,
                                "zaif_version": "x", "created_at": 0,
                                "sessions": ["evil"]}).encode()
    with tarfile.open(evil, "w:gz") as tf:
        mi = tarfile.TarInfo("manifest.json")
        mi.size = len(evil_manifest)
        tf.addfile(mi, io.BytesIO(evil_manifest))
        payload = b"escaped"
        pi = tarfile.TarInfo("sessions/evil/../../escape.txt")
        pi.size = len(payload)
        tf.addfile(pi, io.BytesIO(payload))
    rejected = subprocess.run([ZAIF, "import", evil], env=env3, capture_output=True,
                              text=True, timeout=60)
    check("import refuses a traversal path",
          rejected.returncode == 1 and "UnsafeArchivePath" in rejected.stderr, rejected.stderr[-200:])
    check("the refused archive wrote nothing",
          not os.path.exists(os.path.join(root, "escape.txt"))
          and not os.path.exists(os.path.join(ai3, "evil")))
    return None

def case_attach(root):
    """A running REPL serves a local socket: a second CLI attaches while the lock is held."""
    print("attach")
    env = Env(root, "att")
    work = os.path.join(root, "work-att")
    os.makedirs(work, exist_ok=True)
    _, port, _ = start_server(root, "att", [{"kind": "text", "text": "attached answer"}])
    env.shared_config(port)
    env.config(model="deepseek-chat", provider="openai-chat",
               api_base="http://127.0.0.1:%d/v1" % port, api_key_env="SMOKE_KEY")

    sock = os.path.join(env.dir, "attach.sock")
    repl = subprocess.Popen([ZAIF, "--session", "att"], cwd=work, env=env.env(),
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, text=True)
    att = None
    try:
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline and not os.path.exists(sock):
            time.sleep(0.05)
        check("a running REPL opens attach.sock in the session directory", os.path.exists(sock))
        if not os.path.exists(sock):
            return None
        check("the attach socket is owner-only", os.stat(sock).st_mode & 0o777 == 0o600,
              oct(os.stat(sock).st_mode & 0o777))
        check("the session directory is still owner-only", os.stat(env.dir).st_mode & 0o777 == 0o700)

        busy = env.cli("-p", "second", "--session", "att")
        check("a plain --session still refuses with busy",
              busy.returncode == 1 and "busy" in busy.stderr, busy.stderr[-200:])

        att = subprocess.Popen([ZAIF, "attach", "--session", "att"], cwd=work, env=env.env(),
                               stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                               stderr=subprocess.PIPE, text=True)
        seen = []
        def pump():
            for line in att.stdout:
                seen.append(line)
        threading.Thread(target=pump, daemon=True).start()

        att.stdin.write("say attached answer\n")
        att.stdin.flush()

        deadline = time.monotonic() + 30
        found = False
        while time.monotonic() < deadline:
            if "attached answer" in "".join(seen):
                found = True
                break
            time.sleep(0.05)
        check("the attached terminal sees the live reply", found, "".join(seen)[-200:])

        deadline = time.monotonic() + 5
        recorded = False
        while time.monotonic() < deadline:
            try:
                recorded = "say attached answer" in json.dumps(env.transcript())
            except (OSError, ValueError):
                recorded = False
            if recorded:
                break
            time.sleep(0.05)
        check("the attached line ran in the same session", recorded)

        att.stdin.close()
        att.wait(timeout=15)
        check("EOF detaches the client with exit 0", att.returncode == 0, str(att.returncode))
        check("the REPL is still running after the client left", repl.poll() is None,
              "repl exited %s" % repl.poll())

        repl.stdin.write("/quit\n")
        repl.stdin.flush()
        out, err = repl.communicate(timeout=30)
        check("the REPL quits cleanly after an attach", repl.returncode == 0, err[-200:])
        check("the socket is removed when the REPL exits", not os.path.exists(sock))

        gone = env.cli("attach", "--session", "att")
        check("attach without a running REPL exits 1 with a hint",
              gone.returncode == 1 and "no running interactive REPL" in gone.stderr, gone.stderr[-200:])
    finally:
        for proc in (att, repl):
            if proc is not None and proc.poll() is None:
                proc.kill()
                try:
                    proc.wait(timeout=5)
                except Exception:
                    pass
    return None

def case_capabilities(root):
    """zaif capabilities: the effective capability summary in text and JSON."""
    print("capabilities")
    env = Env(root, "cap")
    work = os.path.join(root, "work-cap")
    os.makedirs(work, exist_ok=True)
    cache = os.path.join(root, "cache-cap")

    env.config(
        workdir=work,
        model="deepseek-chat",
        provider="openai-chat",
        api_base="http://127.0.0.1:1/v1",
        api_key_env="SMOKE_KEY",
        max_turns=7,
        max_cost_usd=2.5,
        bash_timeout_s=33,
        tool_output_max_chars=1234,
        repeat_guard=2,
        request_max_retries=1,
        queue_timeout_s=42,
        context_window=64000,
        compact_after_turns=4,
        compact_over_tokens=50000,
        compact_at_window_fraction=0.75,
        tool_profile="full",
        bash_env_allow=["SMOKE_KEY"],
    )
    e = env.env()
    e["ZAIF_CACHE_DIR"] = cache
    e["CAP_TEST_SECRET_TOKEN"] = "capability-secret-value"

    text = subprocess.run([ZAIF, "capabilities", "--session", "cap"], env=e, cwd=work,
                          capture_output=True, text=True, timeout=60)
    check("capabilities exits 0", text.returncode == 0, text.stderr[-300:])
    check("the text names the workdir and sandbox none",
          work in text.stdout and "sandbox: none" in text.stdout, text.stdout[:300])
    check("the text shows the configured limits",
          "max_turns 7" in text.stdout and "bash_timeout_s 33" in text.stdout, text.stdout[:300])
    check("the text names the env filter and allow list",
          "allow: SMOKE_KEY" in text.stdout and "CAP_TEST_SECRET_TOKEN" in text.stdout,
          text.stdout[:400])
    check("the text does not print a secret value", "capability-secret-value" not in text.stdout)
    check("the text links the capability model", "docs/capabilities.md" in text.stdout)

    proc = subprocess.run([ZAIF, "capabilities", "--session", "cap", "--json"], env=e, cwd=work,
                          capture_output=True, text=True, timeout=60)
    check("capabilities --json exits 0", proc.returncode == 0, proc.stderr[-300:])
    try:
        doc = json.loads(proc.stdout)
    except ValueError:
        doc = {}
        check("--json prints json", False, proc.stdout[:200])
    attach_socket = doc.get("attach", {}).get("socket") or os.path.join(env.dir, "attach.sock")
    check("json: sandbox is none", doc.get("sandbox") == "none", str(doc)[:200])
    check("json: confirmation is none", doc.get("confirmation") == "none", str(doc)[:200])
    check("json: the session workdir", doc.get("workdir") == work, str(doc)[:200])
    check("json: provider, model and tool",
          doc.get("provider") == "openai-chat" and doc.get("model") == "deepseek-chat" and doc.get("tool") == "bash",
          str(doc)[:200])
    check("json: tool profile and its resolved form",
          doc.get("tool_profile") == "full" and doc.get("tool_profile_resolved") == "full",
          str(doc)[:200])
    lim = doc.get("limits", {})
    check("json: limits come from the session config",
          lim.get("max_turns") == 7 and lim.get("max_cost_usd") == 2.5
          and lim.get("bash_timeout_s") == 33 and lim.get("tool_output_max_chars") == 1234
          and lim.get("repeat_guard") == 2 and lim.get("request_max_retries") == 1
          and lim.get("queue_timeout_s") == 42 and lim.get("context_window") == 64000
          and lim.get("compact_after_turns") == 4 and lim.get("compact_over_tokens") == 50000
          and lim.get("compact_at_window_fraction") == 0.75, str(lim))
    check("json: bash_env_allow is the configured list", doc.get("bash_env_allow") == ["SMOKE_KEY"], str(doc)[:200])
    stripped = doc.get("bash_env_stripped", [])
    check("json: a secret-looking env name is reported stripped",
          "CAP_TEST_SECRET_TOKEN" in stripped and "SMOKE_KEY" not in stripped, str(stripped))
    check("json: suffixes come from the filter",
          "_KEY" in doc.get("bash_env_stripped_suffixes", []) and "_TOKEN" in doc.get("bash_env_stripped_suffixes", []),
          str(doc.get("bash_env_stripped_suffixes"))[:200])
    check("json: the secret value is not in the output", "capability-secret-value" not in proc.stdout)
    check("json: web is off and attach is not present",
          doc.get("web", {}).get("channel") == "off" and doc.get("attach", {}).get("present") is False,
          str(doc)[:200])
    check("json: the summary points at the capability model", doc.get("doc") == "docs/capabilities.md")

    # The web channel is the token file: --up --read-only turns it on, read-only.
    up = subprocess.run([ZAIF, "web", "--session", "cap", "--up", "--read-only"], env=e,
                        cwd=work, capture_output=True, text=True, timeout=60)
    check("zaif web --up --read-only exits 0", up.returncode == 0, up.stderr[-200:])
    proc = subprocess.run([ZAIF, "capabilities", "--session", "cap", "--json"], env=e, cwd=work,
                          capture_output=True, text=True, timeout=60)
    try:
        doc = json.loads(proc.stdout)
    except ValueError:
        doc = {}
    check("json: an enabled web channel is on and read-only",
          doc.get("web", {}).get("channel") == "on" and doc.get("web", {}).get("read_only") is True,
          str(doc.get("web"))[:200])
    down = subprocess.run([ZAIF, "web", "--session", "cap", "--down"], env=e,
                          cwd=work, capture_output=True, text=True, timeout=60)
    check("zaif web --down exits 0", down.returncode == 0, down.stderr[-200:])

    # An attach socket is presence on disk; the real socket is covered by the attach case.
    os.makedirs(os.path.dirname(attach_socket), exist_ok=True)
    with open(attach_socket, "w"):
        pass
    proc = subprocess.run([ZAIF, "capabilities", "--session", "cap", "--json"], env=e, cwd=work,
                          capture_output=True, text=True, timeout=60)
    try:
        doc = json.loads(proc.stdout)
    except ValueError:
        doc = {}
    check("json: an existing attach socket is reported present",
          doc.get("attach", {}).get("present") is True and doc.get("attach", {}).get("socket") == attach_socket,
          str(doc.get("attach"))[:200])
    os.remove(attach_socket)

    bad = subprocess.run([ZAIF, "capabilities", "--session", "../escape"], env=e, cwd=work,
                         capture_output=True, text=True, timeout=60)
    check("an invalid session name is refused",
          bad.returncode == 2 and "invalid session name" in bad.stderr, bad.stderr[-200:])
    return None


def case_sandbox(root):
    """The bash sandbox: workspace writes stay in bounds, read-only denies writes."""
    print("sandbox")
    helper = "sandbox-exec" if sys.platform == "darwin" else "bwrap"
    if not shutil.which(helper):
        print("  skip: %s is not on PATH" % helper)
        return None

    env = Env(root, "sandbox")

    def tool_outputs():
        return "\n".join(i.get("content", "") for i in env.transcript() if i.get("role") == "tool")

    work = os.path.join(root, "work-sandbox")
    os.makedirs(work, exist_ok=True)
    with open(os.path.join(work, "probe.txt"), "w") as f:
        f.write("probe-content\n")
    inside = os.path.join(work, "sandbox-inside.txt")
    # Not under /tmp: workspace mode allows /tmp, so a Linux tempdir root there would not prove anything.
    outside = os.path.join(os.path.expanduser("~"), "zaif-sandbox-outside-%d.txt" % os.getpid())
    readonly = os.path.join(work, "sandbox-readonly.txt")
    tmpfile = os.path.join("/tmp", "zaif-sandbox-smoke-%d.txt" % os.getpid())
    output_file = os.path.join(env.dir, "log", "outputs", "sandbox-write.txt")
    for path in (inside, outside, readonly, tmpfile, output_file):
        if os.path.exists(path):
            os.remove(path)

    # A loopback listener: the sandboxed command must not reach it unless
    # sandbox_network is on.
    import socket
    import threading
    listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind(("127.0.0.1", 0))
    listener.listen(8)
    listener.settimeout(0.2)
    net_port = listener.getsockname()[1]
    stop = threading.Event()

    def accept_loop():
        while not stop.is_set():
            try:
                conn, _ = listener.accept()
                conn.close()
            except socket.timeout:
                continue
            except OSError:
                break

    thread = threading.Thread(target=accept_loop, daemon=True)
    thread.start()
    try:
        connect = ("python3 -c 'import socket; s=socket.socket(); s.settimeout(2); "
                   "s.connect((\"127.0.0.1\", %d)); print(\"NET-\" + \"CONNECTED\")' 2>&1; echo net-rc=$?" % net_port)
        _, port, log = start_server(root, "sandbox", [
            {"kind": "tool", "calls": [{"name": "bash", "args": {
                "command": "printf inside > sandbox-inside.txt; echo inside-rc=$?; "
                           "printf tmp > '%s'; echo tmp-rc=$?; "
                           "printf out > '%s'; echo outputs-rc=$?; "
                           "printf outside > '%s'; echo outside-rc=$?; cat probe.txt; %s"
                           % (tmpfile, output_file, outside, connect),
                "description": "write inside and outside the workdir"}}]},
            {"kind": "text", "text": "workspace run done"},
            {"kind": "tool", "calls": [{"name": "bash", "args": {
                "command": "printf no > sandbox-readonly.txt; echo ro-rc=$?; cat probe.txt",
                "description": "try a write in read-only mode"}}]},
            {"kind": "text", "text": "read-only run done"},
            {"kind": "tool", "calls": [{"name": "bash", "args": {
                "command": connect,
                "description": "connect after allowing the network"}}]},
            {"kind": "text", "text": "network run done"},
            {"kind": "tool", "calls": [{"name": "bash", "args": {
                "command": "echo SHOULD-NOT-RUN",
                "description": "try a command without the helper"}}]},
            {"kind": "text", "text": "missing helper done"},
        ])
        env.shared_config(port, sandbox="workspace", sandbox_network=False)

        proc = env.run("Write inside and outside the workdir.", work)
        check("workspace run exits 0", proc.returncode == 0, proc.stderr[-300:])
        check("a write inside the workdir succeeds", os.path.exists(inside) and open(inside).read() == "inside")
        check("a write outside the workdir is denied", not os.path.exists(outside))
        check("workspace mode allows /tmp and the session outputs dir",
              os.path.exists(tmpfile) and os.path.exists(output_file))
        check("workspace mode can still read the workdir", "probe-content" in json.dumps(env.transcript()))
        system = requests_of(log)[0]["body"]["messages"][0]["content"]
        check("the prompt says the sandbox is on, its writes and its network",
              "sandboxed (workspace)" in system and "writes are limited to the workdir" in system
              and "network is off" in system, system[:500])
        check("the default sandbox has network off", "NET-CONNECTED" not in tool_outputs(), tool_outputs()[-500:])
        cap = env.cli("capabilities", "--session", "sandbox", "--json")
        try:
            doc = json.loads(cap.stdout)
        except ValueError:
            doc = {}
        check("capabilities reports the configured sandbox", doc.get("sandbox") == "workspace", str(doc)[:200])
        check("capabilities reports network off, the helper and that it is found",
              doc.get("sandbox_network") is False and doc.get("sandbox_helper") == helper
              and doc.get("sandbox_helper_found") is True, str(doc)[:300])
        text = env.cli("capabilities", "--session", "sandbox").stdout
        check("the text summary names the sandbox", "sandbox: workspace" in text, text[:300])

        cfg_path = os.path.join(env.dir, "config.json")
        with open(cfg_path) as f:
            cfg = json.load(f)
        cfg["sandbox"] = "read-only"
        with open(cfg_path, "w") as f:
            json.dump(cfg, f)
        proc = env.run("Now try a write with the sandbox read-only.", work)
        check("read-only run exits 0", proc.returncode == 0, proc.stderr[-300:])
        check("read-only denies a write inside the workdir", not os.path.exists(readonly))
        check("read-only still reads", "probe-content" in json.dumps(env.transcript()))
        system = requests_of(log)[2]["body"]["messages"][0]["content"]
        check("the prompt says read-only", "sandboxed (read-only)" in system, system[:500])

        cfg["sandbox"] = "workspace"
        cfg["sandbox_network"] = True
        with open(cfg_path, "w") as f:
            json.dump(cfg, f)
        proc = env.run("Now the sandbox allows the network.", work)
        check("network-allowed run exits 0", proc.returncode == 0, proc.stderr[-300:])
        check("sandbox_network true allows a loopback connection",
              "NET-CONNECTED" in tool_outputs())
        system = requests_of(log)[4]["body"]["messages"][0]["content"]
        check("the prompt says network on", "network is on" in system, system[:500])

        # The helper is looked up on the bash tool's PATH. Without it the call
        # must fail with an explanation, not fall back to an unsandboxed shell.
        shadow = os.path.join(root, "sandbox-shadow-bin")
        os.makedirs(shadow, exist_ok=True)
        bash_link = os.path.join(shadow, "bash")
        if not os.path.exists(bash_link):
            os.symlink(shutil.which("bash"), bash_link)
        e = env.env()
        e["PATH"] = shadow
        proc = subprocess.run([ZAIF, "-p", "Try a command without the helper on PATH.",
                               "--session", "sandbox", "--workdir", work], env=e, cwd=work,
                              capture_output=True, text=True, timeout=90)
        check("a missing helper still exits 0 after the error result", proc.returncode == 0, proc.stderr[-300:])
        dumped = tool_outputs()
        check("a missing helper is an error result, not an unsandboxed run",
              helper + " on PATH" in dumped and "the command was not run" in dumped
              and "SHOULD-NOT-RUN" not in dumped, dumped[-400:])
    finally:
        stop.set()
        listener.close()
        if os.path.exists(outside):
            os.remove(outside)
    return None

def case_guard(root):
    """The instruction guard reports a bash call that edits a skill file and zaif guard lists it."""
    print("guard")
    env = Env(root, "guard")
    work = os.path.join(root, "work-guard")
    skills = os.path.join(root, "guard-skills")
    os.makedirs(work, exist_ok=True)
    os.makedirs(skills, exist_ok=True)
    with open(os.path.join(skills, "alpha.md"), "w") as f:
        f.write("# Alpha\nRead this before a release.\n")
    new_skill = os.path.join(skills, "guard-new.md")
    off_skill = os.path.join(skills, "guard-off.md")

    _, port, log = start_server(root, "guard", [
        {"kind": "tool", "calls": [{"name": "bash", "args": {
            "command": "printf '# New guard skill\\nA line.\\n' > '%s' && echo wrote" % new_skill,
            "description": "write a skill file"}}]},
        {"kind": "text", "text": "wrote the skill"},
        {"kind": "text", "text": "quiet answered"},
        {"kind": "tool", "calls": [{"name": "bash", "args": {
            "command": "printf '# Guard off skill\\n' > '%s' && echo wrote" % off_skill,
            "description": "write a skill with the guard off"}}]},
        {"kind": "text", "text": "guard off done"},
    ])
    env.shared_config(port, skills_dir=skills)

    proc = env.run("Write a new skill file.", work)
    check("the guarded run exits 0", proc.returncode == 0, proc.stderr[-300:])
    warning = "[harness] instruction file changed during this run: " + new_skill
    check("stderr names the instruction file that changed", warning in proc.stderr, proc.stderr[-500:])
    check("the warning names the kind and change", "(skill, added)" in proc.stderr, proc.stderr[-300:])

    doc = json.loads(env.cli("log", "--json", "--session", "guard").stdout)
    entry = doc[-1] if doc else {}
    check("the life log entry records the changed instruction file",
          new_skill in entry.get("instruction_changes", []), str(entry)[:400])

    out = env.cli("guard", "--json", "--session", "guard")
    check("zaif guard --json exits 0", out.returncode == 0, out.stderr[-200:])
    try:
        gdoc = json.loads(out.stdout)
    except ValueError:
        gdoc = {}
    check("zaif guard --json has schema 1", gdoc.get("schema") == 1, str(gdoc)[:200])
    check("guard_instructions is on by default", gdoc.get("guard_instructions") is True, str(gdoc.get("guard_instructions")))
    last = gdoc.get("last_run") or {}
    changes = last.get("changes", [])
    check("the last run names the added skill",
          any(c.get("path") == new_skill and c.get("change") == "added" and c.get("kind") == "skill" for c in changes),
          str(changes)[:300])
    protected = last.get("protected", [])
    check("the protected list includes the existing skill, a config and the memory index",
          any(p.get("path") == os.path.join(skills, "alpha.md") and p.get("exists") for p in protected)
          and any(p.get("kind") == "config" for p in protected)
          and any(p.get("kind") == "memory" for p in protected),
          str(protected)[:300])

    text = env.cli("guard", "--session", "guard")
    check("zaif guard prints the switch and the changed path",
          "guard_instructions" in text.stdout and new_skill in text.stdout, text.stdout[:400])
    check("zaif guard says it does not block", "does not block" in text.stdout, text.stdout[-300:])

    proc = env.run("Say nothing changed.", work)
    check("a quiet run exits 0", proc.returncode == 0, proc.stderr[-200:])
    check("a quiet run has no instruction warning",
          "instruction file changed during this run" not in proc.stderr, proc.stderr[-300:])
    gdoc = json.loads(env.cli("guard", "--json", "--session", "guard").stdout)
    check("the next run's report has no changes",
          gdoc.get("last_run", {}).get("changes") == [], str(gdoc.get("last_run", {}).get("changes"))[:200])

    cfg_path = os.path.join(env.dir, "config.json")
    with open(cfg_path) as f:
        cfg = json.load(f)
    cfg["guard_instructions"] = False
    with open(cfg_path, "w") as f:
        json.dump(cfg, f)

    proc = env.run("Write another skill with the guard off.", work)
    check("the guard-off run exits 0", proc.returncode == 0, proc.stderr[-200:])
    check("guard_instructions false silences the warning",
          "instruction file changed during this run" not in proc.stderr, proc.stderr[-300:])
    check("the off skill really was written", os.path.exists(off_skill))
    off = json.loads(env.cli("guard", "--json", "--session", "guard").stdout)
    check("zaif guard reports the switch is off", off.get("guard_instructions") is False, str(off.get("guard_instructions")))
    doc = json.loads(env.cli("log", "--json", "--session", "guard").stdout)
    check("a guard-off task has no instruction_changes", "instruction_changes" not in doc[-1], str(doc[-1])[:200])
    return None


def case_release(root):
    """The release script: archive name, layout, sha256 and the build flags."""
    print("release")
    out = os.path.join(root, "release-dist")
    args_path = os.path.join(root, "release-zig-args.txt")
    fake_zig = os.path.join(root, "fake-zig")
    with open(fake_zig, "w") as f:
        f.write("#!/bin/sh\n"
                "printf '%s\\n' \"$@\" > \"$FAKE_ZIG_ARGS\"\n"
                "prefix=\n"
                "while [ $# -gt 0 ]; do\n"
                "  case \"$1\" in\n"
                "    --prefix) prefix=$2; shift 2 ;;\n"
                "    *) shift ;;\n"
                "  esac\n"
                "done\n"
                "mkdir -p \"$prefix/bin\"\n"
                "printf '#!/bin/sh\\necho zaif 9.9.9\\n' > \"$prefix/bin/zaif\"\n"
                "chmod 755 \"$prefix/bin/zaif\"\n")
    os.chmod(fake_zig, 0o755)
    script = os.path.join(REPO, "tools", "release.sh")
    env = dict(os.environ, FAKE_ZIG_ARGS=args_path)
    proc = subprocess.run(
        [script, "--target", "x86_64-linux-musl", "--version", "v9.9.9",
         "--out", out, "--zig", fake_zig],
        env=env, capture_output=True, text=True, timeout=60)
    check("release.sh exits 0", proc.returncode == 0, proc.stderr[-400:])

    archive = os.path.join(out, "zaif-v9.9.9-x86_64-linux-musl.tar.gz")
    check("the archive is named after the tag and target", os.path.exists(archive))
    with open(args_path) as f:
        args = f.read().splitlines()
    check("zig builds ReleaseSafe for the target",
          "build" in args and "-Doptimize=ReleaseSafe" in args
          and "-Dtarget=x86_64-linux-musl" in args, str(args)[:300])
    check("zig gets the tag without its v as -Dversion",
          "-Dversion=9.9.9" in args and "--prefix" in args, str(args)[:300])

    base = "zaif-v9.9.9-x86_64-linux-musl"
    with tarfile.open(archive, "r:gz") as tf:
        members = tf.getmembers()
        files = sorted(m.name for m in members if m.isfile())
        check("the archive has one top-level directory",
              all(m.name == base or m.name.startswith(base + "/") for m in members),
              str([m.name for m in members])[:300])
        check("the archive holds the binary and the three docs",
              files == [base + "/LICENSE", base + "/README.md",
                        base + "/THIRD_PARTY_NOTICES.md", base + "/zaif"],
              str(files)[:300])
        binary = tf.getmember(base + "/zaif") if base + "/zaif" in files else None
        check("the archived binary is executable",
              binary is not None and (binary.mode & 0o111) != 0)

    with open(archive, "rb") as f:
        digest = hashlib.sha256(f.read()).hexdigest()
    with open(archive + ".sha256") as f:
        line = f.read().strip()
    check("the .sha256 file names the archive and matches its bytes",
          line == "%s  %s" % (digest, os.path.basename(archive)), line[:200])
    return None

def case_recall(root):
    """zaif recall: ranked snippets over memory, notes, transcript, life log and result.md."""
    print("recall")
    env = Env(root, "rc")
    env.ai = os.path.join(root, "ai-recall")
    env.dir = os.path.join(env.ai, "rc")
    os.makedirs(env.dir, exist_ok=True)
    work = os.path.join(root, "work-recall")
    os.makedirs(work, exist_ok=True)
    _, port, log = start_server(root, "recall", [{"kind": "text", "text": "Remembered: the xyzzy codeword is stored."}])
    env.shared_config(port)

    mem = os.path.join(env.dir, "memory")
    os.makedirs(mem, exist_ok=True)
    with open(os.path.join(mem, "index.md"), "w") as f:
        f.write("# Memory index\n- the xyzzy protocol is in xyzzy.md\n")
    with open(os.path.join(mem, "xyzzy.md"), "w") as f:
        f.write("first line\nremember the xyzzy protocol\n")

    proc = env.run("Please store the xyzzy codeword for recall.", work)
    check("the recall session run exits 0", proc.returncode == 0, proc.stderr[-300:])
    sys_prompt = system_text(requests_of(log)[-1]["body"])
    check("the memory prompt block names zaif recall",
          "zaif recall <words>" in sys_prompt and
          "searches your memory, notes, transcript and life log" in sys_prompt,
          sys_prompt[-400:])

    res = env.cli("recall", "xyzzy", "--json", "--session", env.session)
    check("zaif recall --json exits 0", res.returncode == 0, res.stderr[-300:])
    try:
        doc = json.loads(res.stdout)
    except ValueError:
        doc = []
    check("zaif recall --json is a list of hits", isinstance(doc, list) and len(doc) >= 5, res.stdout[:300])
    check("every hit carries path, line, text and score",
          all(isinstance(h, dict) and {"path", "line", "text", "score"} <= set(h)
              and isinstance(h["line"], int) and h["line"] >= 1
              and isinstance(h["score"], int) and h["score"] > 0
              and "xyzzy" in h["text"].lower() and len(h["text"]) <= 240
              for h in doc), json.dumps(doc)[:300])
    names = [os.path.relpath(h["path"], env.ai) for h in doc]
    for wanted in ("rc/memory/index.md", "rc/memory/xyzzy.md", "rc/transcript.json",
                   "rc/log/result.md", "life.log"):
        check("zaif recall finds %s" % wanted, wanted in names, str(names)[:300])
    line_ok = True
    for h in doc:
        with open(h["path"]) as f:
            lines = f.read().splitlines()
        if h["line"] > len(lines) or "xyzzy" not in lines[h["line"] - 1].lower():
            line_ok = False
    check("hit lines point at the matching line in the file", line_ok, json.dumps(doc)[:300])
    scores = [h["score"] for h in doc]
    check("hits are ranked by a descending score", scores == sorted(scores, reverse=True), str(scores)[:200])

    upper = json.loads(env.cli("recall", "XYZZY", "--json", "--session", env.session).stdout)
    check("the search is case-insensitive", len(upper) == len(doc), (len(upper), len(doc)))
    none = json.loads(env.cli("recall", "xyzzy hallmark", "--json", "--session", env.session).stdout)
    check("all query words must occur on a line", none == [], str(none)[:200])
    one = json.loads(env.cli("recall", "xyzzy", "--json", "--limit", "1", "--session", env.session).stdout)
    check("--limit caps the hits", len(one) == 1 and one[0]["score"] == doc[0]["score"], str(one)[:200])
    text = env.cli("recall", "xyzzy", "--session", env.session).stdout
    check("the text form shows path:line and the snippet",
          "transcript.json:" in text and "xyzzy" in text and "(score " in text, text[:200])
    bare = env.cli("recall", "no-such-recall-word", "--session", env.session)
    check("a search with no match says so and exits 0",
          bare.returncode == 0 and "no matches" in bare.stdout, bare.stdout[:200])

    # A life.log line belongs to the session it names.
    with open(os.path.join(env.ai, "life.log"), "a") as f:
        f.write(json.dumps({"ts": "2026-01-01T00:00:00Z", "session": "other-rc",
                            "task": "foreignneedle in another life"}) + "\n")
    other = json.loads(env.cli("recall", "foreignneedle", "--json", "--session", env.session).stdout)
    check("--session keeps another session's life log out", other == [], str(other)[:200])
    foreign = json.loads(env.cli("recall", "foreignneedle", "--json", "--session", "other-rc").stdout)
    check("another session sees its own life log entry",
          len(foreign) == 1 and foreign[0]["path"].endswith("life.log"), str(foreign)[:200])

    # A long line is clipped to a bounded snippet that still contains the match.
    with open(os.path.join(mem, "xyzzy.md"), "a") as f:
        f.write("x" * 500 + " longneedle " + "y" * 500 + "\n")
    clipped = json.loads(env.cli("recall", "longneedle", "--json", "--session", env.session).stdout)
    check("a long line becomes one bounded snippet",
          len(clipped) == 1 and len(clipped[0]["text"]) <= 240 and "longneedle" in clipped[0]["text"],
          str(clipped)[:300])

    # A facet reads the shared <AI root>/memory store.
    shared = os.path.join(env.ai, "memory")
    os.makedirs(shared, exist_ok=True)
    with open(os.path.join(shared, "index.md"), "w") as f:
        f.write("- sharedfacetneedle from the shared store\n")
    env.config(facet="engineer")
    fdoc = json.loads(env.cli("recall", "sharedfacetneedle", "--json", "--session", env.session).stdout)
    check("a facet session recalls the shared memory store",
          len(fdoc) == 1 and fdoc[0]["path"].endswith(os.path.join("memory", "index.md")), str(fdoc)[:200])

    bad = env.cli("recall", "x", "--session", "../escape")
    check("an invalid session name is refused with exit 2", bad.returncode == 2, str(bad.returncode))
    return None


def case_provider_options(root):
    """Sampling options and extra headers reach both provider wire shapes."""
    print("provider-options")
    work = os.path.join(root, "work-provider-options")
    os.makedirs(work, exist_ok=True)
    _, port, log = start_server(root, "provider-options", [{"kind": "text", "text": "ok"}])

    env = Env(root, "provider-options")
    env.shared_config(port)
    env.config(temperature=0.25, max_tokens=321,
               extra_headers=["X-Smoke-Trace: abc", "Authorization: Bearer gateway"])
    proc = env.run("Say ok.", work)
    check("openai run exits 0", proc.returncode == 0, proc.stderr[-300:])
    req = requests_of(log)[-1]
    body = req["body"]
    headers = {k.lower(): v for k, v in req["headers"].items()}
    check("temperature and max_tokens are in the OpenAI chat body",
          body.get("temperature") == 0.25 and body.get("max_tokens") == 321,
          "%r %r" % (body.get("temperature"), body.get("max_tokens")))
    check("extra_headers reach the OpenAI request",
          headers.get("x-smoke-trace") == "abc", str(headers)[:200])
    check("a configured Authorization header replaces the api_key header",
          headers.get("authorization") == "Bearer gateway", str(headers.get("authorization"))[:80])
    with open(os.path.join(env.dir, "config.json")) as f:
        saved = json.load(f)
    check("the session config keeps the provider options",
          saved.get("temperature") == 0.25 and saved.get("max_tokens") == 321
          and saved.get("extra_headers") == ["X-Smoke-Trace: abc", "Authorization: Bearer gateway"],
          str(saved)[:200])

    env_default = Env(root, "provider-options-default")
    env_default.shared_config(port)
    proc = env_default.run("Say ok.", work)
    check("defaults run exits 0", proc.returncode == 0, proc.stderr[-300:])
    default_body = requests_of(log)[-1]["body"]
    check("unset temperature and max_tokens are omitted from the OpenAI body",
          "temperature" not in default_body and "max_tokens" not in default_body,
          str(list(default_body))[:200])

    env_a = Env(root, "provider-options-anthropic")
    env_a.shared_config(port)
    env_a.config(provider="anthropic", api_base="http://127.0.0.1:%d" % port,
                 temperature=0.5, max_tokens=777,
                 extra_headers=["X-Smoke-Trace: abc"])
    proc = env_a.run("Say ok.", work)
    check("anthropic run exits 0", proc.returncode == 0, proc.stderr[-300:])
    req = requests_of(log)[-1]
    body = req["body"]
    headers = {k.lower(): v for k, v in req["headers"].items()}
    check("max_tokens and temperature override the Anthropic body defaults",
          body.get("max_tokens") == 777 and body.get("temperature") == 0.5,
          "%r %r" % (body.get("max_tokens"), body.get("temperature")))
    check("extra_headers reach the Anthropic request next to the defaults",
          headers.get("x-smoke-trace") == "abc" and headers.get("x-api-key") == "smoke-key"
          and headers.get("anthropic-version") == "2023-06-01", str(headers)[:200])

    env_a_default = Env(root, "provider-options-anthropic-default")
    env_a_default.shared_config(port)
    env_a_default.config(provider="anthropic", api_base="http://127.0.0.1:%d" % port)
    proc = env_a_default.run("Say ok.", work)
    check("default anthropic run exits 0", proc.returncode == 0, proc.stderr[-300:])
    default_body = requests_of(log)[-1]["body"]
    check("anthropic keeps max_tokens 16000 when the option is unset",
          default_body.get("max_tokens") == 16000 and "temperature" not in default_body,
          str(default_body.get("max_tokens")))
    return None


def case_tool_priming(root):
    """Usage hints and project command priming reach the cached prompt prefix."""
    print("tool-priming")
    env = Env(root, "priming")
    work = os.path.join(root, "work-priming")
    bindir = os.path.join(root, "bin-priming")
    os.makedirs(work, exist_ok=True)
    os.makedirs(bindir, exist_ok=True)
    rg = os.path.join(bindir, "rg")
    with open(rg, "w") as f:
        f.write("#!/bin/sh\nexit 0\n")
    os.chmod(rg, 0o755)
    with open(os.path.join(work, "Makefile"), "w") as f:
        f.write("build:\n\techo build\n\ntest: build\n\techo test\n")
    with open(os.path.join(work, "package.json"), "w") as f:
        json.dump({"scripts": {"lint": "eslint .", "dev": "vite"}}, f)
    env.path_prepend = bindir

    _, port, log = start_server(root, "priming", [
        {"kind": "tool", "calls": [{"name": "bash", "args": {
            "command": "echo primed", "description": "print a line"}}]},
        {"kind": "text", "text": "primed"},
    ])
    env.shared_config(port)
    proc = env.run("Say hello.", work)
    check("exit 0", proc.returncode == 0, proc.stderr[-300:])
    reqs = requests_of(log)
    system = system_text(reqs[0]["body"])
    check("a built-in tool on PATH gets its one-line usage hint",
          "Usage hints for the tools above" in system and "`rg PATTERN .`" in system,
          system[:300])
    check("Makefile targets are named in the prompt",
          "make build" in system and "make test" in system)
    check("package.json scripts are named in the prompt",
          "npm run dev" in system and "npm run lint" in system)
    check("the priming is identical across the run's requests (a cached prefix)",
          len(reqs) == 2 and system_text(reqs[1]["body"]) == system)

    off = Env(root, "priming-off")
    off.shared_config(port)
    off.config(tool_profile="off")
    proc = off.run("Say hello.", work)
    check("tool_profile off run exits 0", proc.returncode == 0, proc.stderr[-300:])
    off_system = system_text(requests_of(log)[-1]["body"])
    check("tool_profile off hides the hints and project commands",
          "Usage hints for the tools above" not in off_system
          and "Project commands in this workdir" not in off_system, off_system[:200])

    empty = Env(root, "priming-empty")
    empty_work = os.path.join(root, "work-priming-empty")
    os.makedirs(empty_work, exist_ok=True)
    empty.shared_config(port)
    proc = empty.run("Say hello.", empty_work)
    check("empty workdir run exits 0", proc.returncode == 0, proc.stderr[-300:])
    empty_system = system_text(requests_of(log)[-1]["body"])
    check("a workdir without a Makefile or package.json adds no command line",
          "Project commands in this workdir" not in empty_system)
    return None


def case_install(root):
    """install.sh: target detection, dry-run output and a checksum-verified install."""
    print("install")
    script = os.path.join(REPO, "install.sh")
    check("install.sh exists", os.path.isfile(script))
    proc = subprocess.run(["sh", "-n", script], capture_output=True, text=True)
    check("install.sh passes sh -n", proc.returncode == 0, proc.stderr[-200:])

    targets = [
        ("Darwin", "arm64", "aarch64-macos"),
        ("Darwin", "x86_64", "x86_64-macos"),
        ("Linux", "x86_64", "x86_64-linux-musl"),
        ("Linux", "aarch64", "aarch64-linux-musl"),
    ]

    def fake_uname(bindir, system, machine):
        os.makedirs(bindir, exist_ok=True)
        path = os.path.join(bindir, "uname")
        with open(path, "w") as f:
            f.write("#!/bin/sh\n"
                    "case \"$1\" in\n"
                    "  -s) printf '%s\\n' \"" + system + "\" ;;\n"
                    "  -m) printf '%s\\n' \"" + machine + "\" ;;\n"
                    "  *) exit 1 ;;\n"
                    "esac\n")
        os.chmod(path, 0o755)
        return path

    for system, machine, target in targets:
        bindir = os.path.join(root, "uname-" + target)
        fake_uname(bindir, system, machine)
        env = dict(os.environ, PATH=bindir + ":" + os.environ.get("PATH", ""))
        proc = subprocess.run(["sh", script, "--print-target"], env=env,
                              capture_output=True, text=True, timeout=30)
        check("--print-target names %s for %s/%s" % (target, system, machine),
              proc.returncode == 0 and proc.stdout.strip() == target,
              (proc.stdout + proc.stderr)[-200:])

        dry = os.path.join(root, "install-dry-" + target)
        proc = subprocess.run(
            ["sh", script, "--dry-run", "--version", "v0.7.0", "--dir", dry],
            env=env, capture_output=True, text=True, timeout=30)
        out = proc.stdout
        check("dry-run for %s exits 0" % target, proc.returncode == 0, proc.stderr[-200:])
        check("dry-run names the asset for %s" % target,
              "asset: zaif-v0.7.0-%s.tar.gz" % target in out, out[-300:])
        check("dry-run names the release URL for %s" % target,
              ("https://github.com/chy3xyz/zaif/releases/download/v0.7.0/"
               "zaif-v0.7.0-%s.tar.gz" % target) in out, out[-300:])
        check("dry-run names the install path for %s" % target,
              "install: %s/zaif" % dry in out, out[-300:])
        check("dry-run for %s creates nothing" % target, not os.path.exists(dry))

    unsupported = os.path.join(root, "uname-unsupported")
    fake_uname(unsupported, "FreeBSD", "amd64")
    proc = subprocess.run(
        ["sh", script, "--print-target"],
        env=dict(os.environ, PATH=unsupported + ":" + os.environ.get("PATH", "")),
        capture_output=True, text=True, timeout=30)
    check("an unsupported host is refused with a message",
          proc.returncode != 0 and "unsupported platform" in proc.stderr,
          (proc.stdout + proc.stderr)[-200:])

    # --dry-run without --version must not touch the network: PATH has a fake
    # uname and no curl at all.
    nonet = os.path.join(root, "uname-nonet")
    fake_uname(nonet, "Linux", "x86_64")
    proc = subprocess.run(["/bin/sh", script, "--dry-run"],
                          env={"PATH": nonet, "HOME": root},
                          capture_output=True, text=True, timeout=30)
    check("dry-run without --version needs no network",
          proc.returncode == 0 and "version: <latest>" in proc.stdout,
          (proc.stdout + proc.stderr)[-200:])

    # Serve a real tar.gz through a fake curl and run the whole install path.
    version = "v9.9.9"
    top = "zaif-%s-x86_64-linux-musl" % version
    releasedir = os.path.join(root, "install-release")
    pkg = os.path.join(root, "install-stage", top)
    os.makedirs(pkg, exist_ok=True)
    os.makedirs(releasedir, exist_ok=True)
    with open(os.path.join(pkg, "zaif"), "w") as f:
        f.write("#!/bin/sh\necho 'zaif 9.9.9'\n")
    os.chmod(os.path.join(pkg, "zaif"), 0o755)
    archive = os.path.join(releasedir, top + ".tar.gz")
    with tarfile.open(archive, "w:gz") as tf:
        tf.add(pkg, arcname=top)
    with open(archive, "rb") as f:
        digest = hashlib.sha256(f.read()).hexdigest()
    with open(archive + ".sha256", "w") as f:
        f.write("%s  %s.tar.gz\n" % (digest, top))

    badrelease = os.path.join(root, "install-bad-release")
    os.makedirs(badrelease, exist_ok=True)
    shutil.copyfile(archive, os.path.join(badrelease, top + ".tar.gz"))
    with open(os.path.join(badrelease, top + ".tar.gz.sha256"), "w") as f:
        f.write("%s  %s.tar.gz\n" % ("0" * 64, top))

    curlbin = os.path.join(root, "install-curl-bin")
    fake_uname(curlbin, "Linux", "x86_64")
    curl = os.path.join(curlbin, "curl")
    with open(curl, "w") as f:
        f.write("#!/bin/sh\n"
                "out=\n"
                "url=\n"
                "while [ $# -gt 0 ]; do\n"
                "  case \"$1\" in\n"
                "    -o) out=$2; shift 2 ;;\n"
                "    -w) shift 2 ;;\n"
                "    -*) shift ;;\n"
                "    *) url=$1; shift ;;\n"
                "  esac\n"
                "done\n"
                "case \"$url\" in\n"
                "  */releases/latest) printf '%s\\n' \"$FAKE_LATEST_URL\" ;;\n"
                "  *)\n"
                "    name=$(basename \"$url\")\n"
                "    if [ ! -f \"$FAKE_RELEASE_DIR/$name\" ]; then\n"
                "      echo \"fake curl: no $name\" >&2\n"
                "      exit 22\n"
                "    fi\n"
                "    if [ -n \"$out\" ]; then cp \"$FAKE_RELEASE_DIR/$name\" \"$out\";\n"
                "    else cat \"$FAKE_RELEASE_DIR/$name\"; fi ;;\n"
                "esac\n")
    os.chmod(curl, 0o755)

    env = dict(os.environ,
               PATH=curlbin + ":" + os.environ.get("PATH", ""),
               FAKE_RELEASE_DIR=releasedir,
               FAKE_LATEST_URL="https://github.com/chy3xyz/zaif/releases/tag/" + version)

    outdir = os.path.join(root, "install-bin")
    proc = subprocess.run(
        ["sh", script, "--version", version, "--dir", outdir],
        env=env, capture_output=True, text=True, timeout=60)
    installed = os.path.join(outdir, "zaif")
    check("install.sh installs the archive's binary",
          proc.returncode == 0 and os.path.isfile(installed)
          and os.access(installed, os.X_OK), proc.stderr[-300:])
    if os.path.isfile(installed):
        with open(installed) as f:
            body = f.read()
        check("the installed file is the one in the archive", "zaif 9.9.9" in body)
    check("install.sh verifies the sha256 before installing", "sha256 ok" in proc.stdout)
    check("install.sh prints a PATH hint when the directory is missing from PATH",
          "is not on your PATH" in proc.stdout, proc.stdout[-300:])

    latestdir = os.path.join(root, "install-latest-bin")
    proc = subprocess.run(
        ["sh", script, "--dir", latestdir],
        env=env, capture_output=True, text=True, timeout=60)
    check("install.sh resolves the latest tag from the releases/latest redirect",
          proc.returncode == 0
          and os.path.isfile(os.path.join(latestdir, "zaif"))
          and "downloading zaif v9.9.9" in proc.stdout,
          (proc.stdout + proc.stderr)[-300:])

    baddir = os.path.join(root, "install-bad-bin")
    proc = subprocess.run(
        ["sh", script, "--version", version, "--dir", baddir],
        env=dict(env, FAKE_RELEASE_DIR=badrelease),
        capture_output=True, text=True, timeout=60)
    check("a sha256 mismatch stops the install before writing the binary",
          proc.returncode != 0 and "sha256 mismatch" in proc.stderr
          and not os.path.exists(os.path.join(baddir, "zaif")),
          (proc.stdout + proc.stderr)[-300:])
    return None


def case_hooks(root):
    """Hooks: pre_bash blocks a command, post_bash appends output, env is set, a timeout kills a hang."""
    print("hooks")
    env = Env(root, "hooks")
    work = os.path.join(root, "work-hooks")
    os.makedirs(work, exist_ok=True)
    record = os.path.join(work, "hook-record.txt")
    pre = (
        "printf 'pre|%s|%s|%s|%s\\n' \"$ZAIF_HOOK\" \"$ZAIF_SESSION\" \"$ZAIF_COMMAND\" \"$ZAIF_WORKDIR\" >> hook-record.txt\n"
        "case \"$ZAIF_COMMAND\" in *BLOCK-ME*) printf 'blocked by policy\\n' >&2; exit 7;; esac"
    )
    post = (
        "printf 'post|%s|%s|%s|%s|%s\\n' \"$ZAIF_HOOK\" \"$ZAIF_EXIT\" \"$ZAIF_ELAPSED_MS\" \"$ZAIF_SESSION\" \"$ZAIF_COMMAND\" >> hook-record.txt\n"
        "printf 'POST-SEEN exit=%s elapsed=%s\\n' \"$ZAIF_EXIT\" \"$ZAIF_ELAPSED_MS\""
    )
    _, port, log = start_server(root, "hooks", [
        {"kind": "tool", "calls": [{"name": "bash", "args": {
            "command": "touch blocked-marker && echo BLOCK-ME", "description": "must not run"}}]},
        {"kind": "tool", "calls": [{"name": "bash", "args": {
            "command": "echo allowed-command-run; printf 'hookvar=%s\\n' \"${ZAIF_HOOK-unset}\"",
            "description": "allowed command"}}]},
        {"kind": "text", "text": "hooks done"},
    ])
    env.shared_config(port, hooks={"pre_bash": [pre], "post_bash": [post], "timeout_s": 5})

    proc = env.run("Run the two bash steps.", work)
    check("the hooks run exits 0", proc.returncode == 0, proc.stderr[-300:])
    check("a pre_bash hook blocked the command before it ran",
          not os.path.exists(os.path.join(work, "blocked-marker")))
    tools = [i.get("content", "") for i in env.transcript() if i.get("role") == "tool"]
    blocked = tools[0] if tools else ""
    allowed = tools[1] if len(tools) > 1 else ""
    check("the blocked tool result names the pre_bash hook and shows its output",
          "pre_bash" in blocked and "blocked by policy" in blocked and "exited 7" in blocked,
          blocked[:400])
    check("the allowed command ran and its post_bash output was appended",
          "allowed-command-run" in allowed and "POST-SEEN" in allowed, allowed[:400])
    check("hook variables do not leak into the bash command's environment",
          "hookvar=unset" in allowed and "hookvar=pre_bash" not in allowed, allowed[-200:])

    with open(record) as f:
        lines = [line.rstrip("\n").split("|") for line in f if line.strip()]
    pre_lines = [l for l in lines if l[0] == "pre"]
    post_lines = [l for l in lines if l[0] == "post"]
    check("both bash calls recorded a pre_bash hook line", len(pre_lines) == 2, str(lines)[:300])
    first = pre_lines[0] if pre_lines else [""] * 5
    check("pre_bash saw ZAIF_HOOK and ZAIF_SESSION",
          first[1] == "pre_bash" and first[2] == "hooks", str(first)[:200])
    check("pre_bash saw ZAIF_COMMAND and ZAIF_WORKDIR",
          "BLOCK-ME" in first[3] and first[4] == work, str(first)[:200])
    check("post_bash runs only for the command that was not blocked", len(post_lines) == 1, str(lines)[:300])
    pfirst = post_lines[0] if post_lines else [""] * 6
    check("post_bash saw ZAIF_HOOK, ZAIF_EXIT=0 and a numeric ZAIF_ELAPSED_MS",
          pfirst[1] == "post_bash" and pfirst[2] == "0" and pfirst[3].isdigit(), str(pfirst)[:200])
    check("post_bash saw the session and command",
          pfirst[4] == "hooks" and "allowed-command-run" in pfirst[5], str(pfirst)[:200])

    env2 = Env(root, "hooks-timeout")
    work2 = os.path.join(root, "work-hooks-timeout")
    os.makedirs(work2, exist_ok=True)
    _, port2, _ = start_server(root, "hooks-timeout", [
        {"kind": "tool", "calls": [{"name": "bash", "args": {
            "command": "touch timeout-marker && echo SHOULD-NOT-RUN"}}]},
        {"kind": "text", "text": "timeout done"},
    ])
    env2.shared_config(port2, hooks={"pre_bash": ["sleep 30"], "timeout_s": 1})
    t0 = time.monotonic()
    proc2 = env2.run("Try the slow hook.", work2)
    elapsed = time.monotonic() - t0
    check("a hanging hook is killed at hooks.timeout_s", proc2.returncode == 0 and elapsed < 20,
          "%.1fs rc=%s" % (elapsed, proc2.returncode))
    text2 = json.dumps(env2.transcript())
    check("the timed-out pre_bash hook blocks the command",
          "pre_bash" in text2 and "timed out" in text2
          and not os.path.exists(os.path.join(work2, "timeout-marker")), text2[-300:])
    return None


def case_mcp(root):
    """The MCP bridge: list and call a stdio server over JSON-RPC, and name its tools in the prompt."""
    print("mcp")
    env = Env(root, "mcp")
    work = os.path.join(root, "work-mcp")
    os.makedirs(work, exist_ok=True)
    fake = os.path.join(HERE, "fake_mcp.py")
    servers = [{
        "name": "fs",
        "command": sys.executable,
        "args": [fake],
        "env": ["MCP_FAKE_GREETING=hi from env"],
    }]
    _, port, log = start_server(root, "mcp", [
        {"kind": "text", "text": "mcp ok"},
    ])
    env.shared_config(port, mcp_servers=servers, mcp_timeout_s=10)

    listed = env.cli("mcp", "list", "--json", "--session", env.session)
    check("mcp list --json exits 0", listed.returncode == 0, listed.stderr[-300:])
    try:
        doc = json.loads(listed.stdout)
        srv = doc["servers"][0]
    except (ValueError, KeyError, IndexError):
        srv = {}
    names = [t["name"] for t in srv.get("tools", [])]
    check("mcp list names the server and the tools from tools/list",
          srv.get("name") == "fs" and "echo" in names and "fail" in names, listed.stdout[-300:])
    echo = next((t for t in srv.get("tools", []) if t.get("name") == "echo"), {})
    check("mcp list --json passes description and inputSchema through",
          echo.get("description") == "Echo the text argument back."
          and echo.get("inputSchema", {}).get("properties", {}).get("text", {}).get("type") == "string",
          str(echo)[:200])

    text = env.cli("mcp", "list", "--session", env.session)
    check("mcp list prints server -> tools in text",
          text.returncode == 0 and "fs: 3 tool(s)" in text.stdout and "echo" in text.stdout,
          text.stderr[-200:])

    r = env.cli("mcp", "call", "fs", "echo", "--args", '{"text":"hello"}', "--session", env.session)
    check("mcp call echoes the text content",
          r.returncode == 0 and r.stdout.strip() == "echo: hello",
          (r.returncode, r.stdout[-200:], r.stderr[-200:]))

    r = env.cli("mcp", "call", "fs", "env", "--session", env.session)
    check("a configured env entry reaches the MCP server",
          r.returncode == 0 and "hi from env" in r.stdout, (r.stdout[-200:], r.stderr[-200:]))

    r = env.cli("mcp", "call", "fs", "fail", "--session", env.session)
    check("an isError tool result prints its text and exits 1",
          r.returncode == 1 and "boom from fake_mcp" in r.stdout,
          (r.returncode, r.stdout[-200:], r.stderr[-200:]))

    r = env.cli("mcp", "call", "fs", "echo", "--args", "not-json", "--session", env.session)
    check("--args must be a JSON object (exit 2)",
          r.returncode == 2 and "--args" in r.stderr, r.stderr[-200:])

    r = env.cli("mcp", "call", "missing", "echo", "--session", env.session)
    check("an unknown MCP server is refused",
          r.returncode == 1 and "missing" in r.stderr, r.stderr[-200:])

    proc = env.run("Say hello.", work)
    check("an MCP prompt-note run exits 0", proc.returncode == 0, proc.stderr[-300:])
    system = system_text(requests_of(log)[0]["body"])
    check("the prompt names the MCP server and its tools",
          "MCP servers: fs (echo, fail, env)" in system and "zaif mcp call SERVER TOOL" in system,
          system[:500])

    # A silent server is abandoned at mcp_timeout_s instead of hanging the CLI.
    hang = os.path.join(root, "mcp_hang.py")
    with open(hang, "w") as f:
        f.write("import sys, time\nfor line in sys.stdin:\n    pass\ntime.sleep(60)\n")
    slow = Env(root, "mcp-timeout")
    slow.config(mcp_servers=[{"name": "silent", "command": sys.executable, "args": [hang]}],
                mcp_timeout_s=1)
    started = time.monotonic()
    r = slow.cli("mcp", "list", "--session", slow.session, timeout=20)
    elapsed = time.monotonic() - started
    check("a silent MCP server times out instead of hanging",
          r.returncode == 1 and elapsed < 10 and "timed out" in (r.stdout + r.stderr),
          (r.returncode, elapsed, r.stderr[-200:]))
    return None


CASES = {
    "basic": case_basic,
    "image": case_image,
    "anthropic": case_anthropic,
    "tools": case_tools,
    "tier": case_tier,
    "zedit": case_zedit,
    "resize": case_resize,
    "repl": case_repl,
    "compact": case_compact,
    "escalate": case_escalate,
    "config": case_config,
    "list": case_list,
    "lock": case_lock,
    "resume": case_resume,
    "budget": case_budget,
    "session-name": case_session_name,
    "session-rm": case_session_rm,
    "project": case_project,
    "interrupt": case_interrupt,
    "overflow": case_overflow,
    "context": case_context,
    "repeat": case_repeat,
    "changes": case_changes,
    "stats": case_stats,
    "bad-numbers": case_bad_numbers,
    "session-perms": case_session_perms,
    "big-output": case_big_output,
    "web": case_web,
    "host": case_host,
    "repl-new": case_repl_new,
    "autocli": case_autocli,
    "zcli": case_zcli,
    "queue": case_queue,
    "skills": case_skills,
    "probe": case_probe,
    "persona": case_persona,
    "memory": case_memory,
    "recall": case_recall,
    "facet": case_facet,
    "facet-switch": case_facet_switch,
    "log": case_log,
    "commands": case_commands,
    "migrate": case_migrate,
    "export": case_export,
    "attach": case_attach,
    "capabilities": case_capabilities,
    "sandbox": case_sandbox,
    "guard": case_guard,
    "release": case_release,
    "provider-options": case_provider_options,
    "tool-priming": case_tool_priming,
    "install": case_install,
    "hooks": case_hooks,
    "mcp": case_mcp,
}


def main():
    # Line buffered, so a hung case is visible in a CI log instead of sitting
    # in a buffer nobody can see.
    try:
        sys.stdout.reconfigure(line_buffering=True)
    except AttributeError:
        pass

    seconds = 300
    for arg in sys.argv[1:]:
        if arg.startswith("--case-timeout="):
            seconds = int(arg.split("=", 1)[1])
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    keep = "--keep" in sys.argv
    wanted = args or (list(CASES) + ["elapsed"])
    if not os.path.exists(ZAIF):
        sys.exit("zaif binary not found at %s (run: zig build)" % ZAIF)
    root = tempfile.mkdtemp(prefix="zaif-smoke-")
    print("binary: %s" % ZAIF)
    print("scratch: %s" % root)
    try:
        basic_env = None
        for name in wanted:
            try:
                if name == "elapsed":
                    if basic_env is None:
                        print("elapsed (skipped: needs basic)")
                        continue
                    case_elapsed(root, basic_env)
                elif name in CASES:
                    result = run_case(CASES[name], root, seconds)
                    if name == "basic":
                        basic_env = result
                else:
                    print("unknown case: %s" % name)
                    failures.append(name)
            except CaseTimeout:
                print("  FAIL %s did not finish within %ds; stopping here" % (name, seconds))
                failures.append(name)
                break
    finally:
        for proc in servers:
            proc.terminate()
        if failures:
            print("\nFAILED: %d check(s): %s" % (len(failures), ", ".join(failures)))
        else:
            print("\nall smoke checks passed")
        if not keep and not failures:
            shutil.rmtree(root, ignore_errors=True)
        else:
            print("scratch kept at %s" % root)
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
