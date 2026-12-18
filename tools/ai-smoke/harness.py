"""Shared harness for the zaif offline smoke suite.

Env, the fake provider server, request parsing, the check() counter and the
case timeout live here so every case module sees the same process-local state.
run.py owns the CLI and the case registry.
"""

import json
import os
import re
import signal
import subprocess
import sys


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


