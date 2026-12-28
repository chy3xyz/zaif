"""Smoke cases for the turn loop, provider wire shapes and context handling.

  basic      tool call executes, bash output returns to the model, transcript roles,
             result.md + meter line, system prompt names the working directory
  image      a provider rejecting an image is stripped, the turn is retried, the run succeeds
  anthropic  /v1/messages wire shape: x-api-key, anthropic-version, top-level
             system, tool_use answered with tool_result
  tools      extra_tools from the config are advertised only when the command is on PATH
  escalate   the same command failing twice adds one harness nudge; successes and
             unrelated failures stay quiet
  compact    a context threshold elides old tool output, and no threshold never does
  resize     an oversized image is shrunk when a system image tool exists, or reported
             as sent unchanged
  repl       REPL /tools reports the profile and tools; /compact persists a threshold
  zedit      the zedit unit tests pass
  tier       auto keeps the list only, full adds the edit nudge, off hides the list
  budget     --max-cost stops before the next request and a raised limit resumes
  context    /tokens shows and stores the context window; a squeezed window warns
  overflow   a "too long" rejection drops the oldest turns and retries once
  repeat     the loop guard stops a repeated tool output and can be turned off
  interrupt  Ctrl+C kills the running command, keeps the transcript, exits 130
  probe      a request to an unreachable endpoint fails inside the connect budget
  queue      provider queue: no API call, a request file and a reply file answer the turn
"""

import glob
import json
import os
import signal
import subprocess
import sys
import threading
import time

from harness import (
    Env, METER, REPO, ZAIF, check, requests_of, start_server, system_text,
)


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
    env_file = os.path.join(work, "env.txt")
    _, port, log = start_server(root, "basic", [
        {"kind": "tool", "calls": [{"name": "bash", "args": {
            "command": "printf hello > marker.txt && printf '%s|%s' \"$ZAIF_TRANSCRIPT\" \"$ZAIF_MEMORY_DIR\" > env.txt && echo tool-ran",
            "description": "write marker"}}]},
        {"kind": "text", "text": "all done"},
    ])
    env.shared_config(port)
    proc = env.run("Run the bash step, then report.", work)
    check("exit 0", proc.returncode == 0, proc.stderr[-300:])
    check("bash tool really ran", os.path.exists(marker) and open(marker).read() == "hello")
    check("session paths reach bash as env vars",
          os.path.exists(env_file) and "transcript.json" in open(env_file).read()
          and "/memory" in open(env_file).read(),
          open(env_file).read() if os.path.exists(env_file) else "missing")
    check("result.md carries the answer and meter",
          "all done" in env.result() and METER.search(env.result()) is not None)
    items = env.transcript()
    roles = [i.get("role") for i in items]
    check("transcript keeps user/assistant/tool turns",
          roles == ["user", "assistant", "tool", "assistant"], roles)
    meters = METER.findall(proc.stderr)
    check("one meter line per turn on stderr, none in transcript",
          len(meters) == 2 and "[harness] turn " not in json.dumps(items), (len(meters), roles))
    reqs = requests_of(log)
    check("two provider calls (tool turn then answer)", len(reqs) == 2, len(reqs))
    system = reqs[0]["body"]["messages"][0]
    check("system prompt stays free of session paths so its prefix is cacheable",
          system["role"] == "system" and work not in system["content"]
          and "working directory" in system["content"])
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
    sys = body.get("system")
    check("system is a cached text block", isinstance(sys, list) and len(sys) == 1
          and isinstance(sys[0], dict) and sys[0].get("text")
          and sys[0].get("cache_control", {}).get("type") == "ephemeral", sys)
    check("tools carry a cache breakpoint", any(
          t.get("cache_control", {}).get("type") == "ephemeral"
          for t in body.get("tools", [])), body.get("tools"))
    msgs = body.get("messages", [])
    check("transcript prefix carries a cache breakpoint",
          bool(msgs) and "cache_control" in json.dumps(msgs[-1]))
    second = json.dumps(reqs[1]["body"])
    check("tool_use is answered with tool_result", "tool_result" in second and "toolu_0" in second)
    check("cache breakpoint follows the growing transcript", "cache_control" in second)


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
