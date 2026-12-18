#!/usr/bin/env python3
"""Scenario tests for zaif: short stories that chain the 1.0 features.

tools/ai-smoke/run.py checks one behaviour at a time. A scenario is a small
story: a person starts a session, picks a facet, fills the shared memory,
migrates an old directory, attaches a second terminal, asks what the agent
may do. Each scenario drives the real binary against the scripted fake
provider (tools/ai-smoke/fake_server.py) and checks the state the story
leaves behind.

  first-day      a fresh session runs a task, the life log records it, and
                 the next run continues the same transcript
  facets-memory  two voices share one memory store; switching the facet
                 changes the prompt but keeps what was remembered
  migrate-old    an old (pre-version) session is checked, migrated with a
                 backup, then runs again
  attach         a running REPL accepts a second terminal over its socket
  capabilities   a session's effective limits and authority are reported
  prompt-surface skills and the zcli note reach the prompt only when set up

Usage: python3 tools/scenarios/run.py [--keep] [scenario ...]
"""

import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))


def _load_smoke():
    """Reuse the smoke harness: Env, the fake server, request parsing."""
    path = os.path.join(REPO, "tools", "ai-smoke", "run.py")
    # run.py imports its sibling harness/case modules, which assumes its own
    # directory is on sys.path (true when it runs as a script, not from here).
    if os.path.dirname(path) not in sys.path:
        sys.path.insert(0, os.path.dirname(path))
    spec = importlib.util.spec_from_file_location("zaif_smoke", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


smoke = _load_smoke()
Env = smoke.Env
ZAIF = smoke.ZAIF
start_server = smoke.start_server
requests_of = smoke.requests_of
system_text = smoke.system_text

failures = []


def check(name, cond, detail=""):
    if cond:
        print("  ok   %s" % name)
    else:
        print("  FAIL %s %s" % (name, detail))
        failures.append(name)


def last_system(log):
    reqs = requests_of(log)
    if not reqs:
        return ""
    return system_text(reqs[-1]["body"])


# ------------------------------------------------------------------ scenarios


def scenario_first_day(root):
    """A new session runs a task, the life log records it, the next run resumes."""
    print("\n== first-day: a fresh session, the life log, a second turn")
    env = Env(root, "first")
    work = os.path.join(root, "work-first")
    os.makedirs(work, exist_ok=True)
    _, port, log = start_server(root, "first", [
        {"kind": "text", "text": "Hello from the first day."},
        {"kind": "text", "text": "And tomorrow too."},
    ])
    env.shared_config(port)

    proc = env.run("Say hello.", work)
    check("the first task exits 0", proc.returncode == 0, proc.stderr[-300:])
    with open(os.path.join(env.dir, "transcript.json")) as f:
        tr = json.load(f)
    check("transcript.json is format version 1", tr.get("version") == 1, tr.get("version"))
    check("the exchange is in the transcript",
          any("Say hello." in json.dumps(i) for i in tr.get("items", []))
          and any("Hello from the first day." in json.dumps(i) for i in tr.get("items", [])))
    check("meta.json is format version 1", env.meta().get("version") == 1, env.meta().get("version"))
    check("result.md carries the answer", "Hello from the first day." in env.result())

    with open(os.path.join(env.ai, "life.log")) as f:
        entries = [json.loads(line) for line in f if line.strip()]
    mine = [e for e in entries if e.get("session") == "first"]
    check("the life log recorded the task",
          len(mine) == 1 and mine[0].get("outcome") == "done", str(mine)[:200])
    doc = json.loads(env.cli("log", "--json", "--session", "first").stdout)
    check("zaif log --json shows the task and its workdir",
          doc and doc[-1].get("task") == "Say hello." and doc[-1].get("workdir") == work, str(doc)[:200])
    listed = json.loads(env.cli("--list", "--json").stdout)
    check("zaif --list shows the session", any(s.get("name") == "first" for s in listed))

    proc = env.run("And tomorrow?", work)
    check("the second task exits 0", proc.returncode == 0, proc.stderr[-300:])
    text = json.dumps(env.transcript())
    check("the second run continues the same transcript",
          "Hello from the first day." in text and "And tomorrow too." in text)
    with open(os.path.join(env.ai, "life.log")) as f:
        entries = [json.loads(line) for line in f if line.strip()]
    mine = [e for e in entries if e.get("session") == "first"]
    check("the life log has one line per task", len(mine) == 2, str(len(mine)))


def scenario_facets_memory(root):
    """Two voices over one shared memory store."""
    print("\n== facets-memory: two voices, one shared memory store")
    env = Env(root, "voice")
    work = os.path.join(root, "work-voice")
    os.makedirs(work, exist_ok=True)
    _, port, log = start_server(root, "voice", [{"kind": "text", "text": "ok"}])
    env.shared_config(port)

    fdir = os.path.join(env.ai, "facets")
    os.makedirs(fdir, exist_ok=True)
    with open(os.path.join(fdir, "engineer.md"), "w") as f:
        f.write("# Engineer\nAnswer with precise, terse engineering language.\n")
    with open(os.path.join(fdir, "poet.md"), "w") as f:
        f.write("# Poet\nAnswer in short verse.\n")

    use = env.cli("facet", "use", "engineer", "--session", "voice")
    check("zaif facet use selects the engineer voice", use.returncode == 0, use.stderr[-200:])
    proc = env.run("Who are you?", work)
    check("the run exits 0", proc.returncode == 0, proc.stderr[-300:])
    check("the engineer facet is the persona in the prompt",
          "precise, terse engineering language" in last_system(log))

    mem = os.path.join(env.ai, "memory")
    os.makedirs(mem, exist_ok=True)
    with open(os.path.join(mem, "index.md"), "w") as f:
        f.write("- We ship releases on Fridays.\n")
    proc = env.run("What do we remember?", work)
    check("the shared memory index reaches the prompt",
          "We ship releases on Fridays." in last_system(log))

    use = env.cli("facet", "use", "poet", "--session", "voice")
    check("zaif facet use switches to the poet voice", use.returncode == 0, use.stderr[-200:])
    proc = env.run("And now?", work)
    sys3 = last_system(log)
    check("the poet facet replaces the engineer voice",
          "short verse" in sys3 and "engineering language" not in sys3)
    check("the memory store is the same one after the switch",
          "We ship releases on Fridays." in sys3)

    doc = json.loads(env.cli("facet", "list", "--json", "--session", "voice").stdout)
    names = [f.get("name") for f in doc.get("facets", [])]
    check("zaif facet list names both facets and the selected one",
          {"engineer", "poet"} <= set(names) and doc.get("selected") == "poet", str(doc)[:300])


def scenario_migrate_old(root):
    """An old session is checked, migrated with a backup, then runs again."""
    print("\n== migrate-old: a pre-version session becomes format 1, with a backup")
    env = Env(root, "old")
    work = os.path.join(root, "work-old")
    os.makedirs(work, exist_ok=True)
    _, port, _ = start_server(root, "old", [{"kind": "text", "text": "still here"}])
    env.shared_config(port)

    old_items = [{"role": "user", "content": "old task"},
                 {"role": "assistant", "content": "old answer"}]
    os.makedirs(os.path.join(env.dir, "state"), exist_ok=True)
    with open(os.path.join(env.dir, "transcript.json"), "w") as f:
        json.dump({"items": old_items}, f)
    with open(os.path.join(env.dir, "state", "meta.json"), "w") as f:
        json.dump({"version": "0.1", "turn": 1, "saved_len": 2, "transcript_sha": "stale"}, f)

    chk = env.cli("migrate", "--check", "--session", "old")
    check("zaif migrate --check sees an old session", chk.returncode == 1, str(chk.returncode))
    dry = env.cli("migrate", "--dry-run", "--session", "old")
    check("zaif migrate --dry-run says what would change",
          dry.returncode == 0 and "would migrate" in dry.stdout, dry.stdout[-200:])
    mig = env.cli("migrate", "--session", "old")
    check("zaif migrate exits 0", mig.returncode == 0, mig.stderr[-200:])

    with open(os.path.join(env.dir, "transcript.json")) as f:
        tr = json.load(f)
    with open(os.path.join(env.dir, "state", "meta.json")) as f:
        meta = json.load(f)
    check("the transcript gained integer version 1", tr.get("version") == 1, tr.get("version"))
    check("the transcript items are unchanged", tr.get("items") == old_items)
    check("the meta version became integer 1", meta.get("version") == 1, meta.get("version"))
    import glob
    backups = glob.glob(os.path.join(env.dir, "state", "pre-migrate-*.bak"))
    check("a backup of the old files was written", len(backups) >= 2, str(backups))
    again = env.cli("migrate", "--session", "old")
    check("a second migrate is a no-op", again.returncode == 0 and "up to date" in again.stdout, again.stdout[-200:])

    proc = env.run("Continue after the migration.", work)
    check("the migrated session still runs", proc.returncode == 0, proc.stderr[-300:])
    text = json.dumps(env.transcript())
    check("the old transcript is kept and the new task appended",
          "old answer" in text and "Continue after the migration." in text and "still here" in text)


def scenario_attach(root):
    """A running REPL accepts a second terminal over its socket."""
    print("\n== attach: a second terminal joins the running REPL")
    env = Env(root, "live")
    work = os.path.join(root, "work-live")
    os.makedirs(work, exist_ok=True)
    _, port, _ = start_server(root, "live", [{"kind": "text", "text": "hello from the attached turn"}])
    env.shared_config(port)

    sock = os.path.join(env.dir, "attach.sock")
    repl = subprocess.Popen([ZAIF, "--session", "live"], cwd=work, env=env.env(),
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, text=True)
    att = None
    try:
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline and not os.path.exists(sock):
            time.sleep(0.05)
        check("the running REPL opens attach.sock", os.path.exists(sock), sock)
        if not os.path.exists(sock):
            return
        check("the socket is owner-only", os.stat(sock).st_mode & 0o777 == 0o600,
              oct(os.stat(sock).st_mode & 0o777))

        att = subprocess.Popen([ZAIF, "attach", "--session", "live"], cwd=work, env=env.env(),
                               stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                               stderr=subprocess.PIPE, text=True)
        seen = []
        threading.Thread(target=lambda: [seen.append(line) for line in att.stdout], daemon=True).start()
        att.stdin.write("Say hi from the second terminal\n")
        att.stdin.flush()

        deadline = time.monotonic() + 30
        found = False
        while time.monotonic() < deadline:
            if "hello from the attached turn" in "".join(seen):
                found = True
                break
            time.sleep(0.05)
        check("the attached terminal sees the live reply", found, "".join(seen)[-200:])
        check("the attached line ran in the same session",
              "Say hi from the second terminal" in json.dumps(env.transcript()))

        att.stdin.close()
        att.wait(timeout=15)
        check("closing the attached stdin detaches with exit 0", att.returncode == 0, str(att.returncode))
        check("the REPL is still alive after the client left", repl.poll() is None)

        repl.stdin.write("/quit\n")
        repl.stdin.flush()
        repl.communicate(timeout=30)
        check("the REPL quits cleanly", repl.returncode == 0, str(repl.returncode))
        check("the socket is removed when the REPL exits", not os.path.exists(sock))
    finally:
        for proc in (att, repl):
            if proc is not None and proc.poll() is None:
                proc.kill()
                try:
                    proc.wait(timeout=5)
                except Exception:
                    pass


def scenario_capabilities(root):
    """The effective capability summary of a session."""
    print("\n== capabilities: what the agent may do, from the session's own config")
    env = Env(root, "cap")
    work = os.path.join(root, "work-cap")
    os.makedirs(work, exist_ok=True)
    env.shared_config(1)
    env.config(model="deepseek-chat", provider="openai-chat", api_base="http://127.0.0.1:1/v1",
               api_key_env="SMOKE_KEY", workdir=work, max_turns=7, max_cost_usd=2.5,
               bash_timeout_s=33, tool_output_max_chars=1234, repeat_guard=2,
               request_max_retries=1, queue_timeout_s=42, context_window=64000)
    doc = json.loads(env.cli("capabilities", "--json", "--session", "cap").stdout)
    check("zaif capabilities --json has schema 1", doc.get("schema") == 1, str(doc)[:200])
    check("it names the workdir and the no-sandbox authority",
          doc.get("workdir") == work and doc.get("sandbox") == "none"
          and doc.get("confirmation") == "none" and doc.get("authority") == "invoking user", str(doc)[:300])
    lim = doc.get("limits", {})
    check("it reports the session's limits",
          lim.get("max_turns") == 7 and lim.get("bash_timeout_s") == 33
          and lim.get("max_cost_usd") == 2.5 and lim.get("queue_timeout_s") == 42, str(lim)[:200])
    text = env.cli("capabilities", "--session", "cap").stdout
    check("the text summary says sandbox: none", "sandbox: none" in text, text[:200])


def scenario_prompt_surface(root):
    """Skills and the zcli note reach the prompt only when set up."""
    print("\n== prompt-surface: skills_dir and zcli on PATH reach the system prompt")
    env = Env(root, "surface")
    work = os.path.join(root, "work-surface")
    os.makedirs(work, exist_ok=True)
    _, port, log = start_server(root, "surface", [{"kind": "text", "text": "ok"}])

    sdir = os.path.join(root, "skills-surface")
    os.makedirs(sdir, exist_ok=True)
    with open(os.path.join(sdir, "deploy.md"), "w") as f:
        f.write("# Deploy: run make install\nstep one\n")
    env.shared_config(port, skills_dir=sdir)

    bindir = os.path.join(root, "bin-surface")
    os.makedirs(bindir, exist_ok=True)
    stub = os.path.join(bindir, "zcli")
    with open(stub, "w") as f:
        f.write("#!/bin/sh\nexit 0\n")
    os.chmod(stub, 0o755)
    env.path_prepend = bindir

    proc = env.run("Say hello.", work)
    check("the run exits 0", proc.returncode == 0, proc.stderr[-300:])
    sys = last_system(log)
    check("skills_dir is listed in the prompt", "Skills written for this machine" in sys and "deploy.md" in sys)
    check("an installed zcli gets its note", "zcli is installed" in sys)

    env.path_prepend = None
    proc = env.run("Say hello again.", work)
    sys2 = last_system(log)
    check("without zcli on PATH the note is gone", "zcli is installed" not in sys2)


SCENARIOS = {
    "first-day": scenario_first_day,
    "facets-memory": scenario_facets_memory,
    "migrate-old": scenario_migrate_old,
    "attach": scenario_attach,
    "capabilities": scenario_capabilities,
    "prompt-surface": scenario_prompt_surface,
}


def main():
    try:
        sys.stdout.reconfigure(line_buffering=True)
    except AttributeError:
        pass
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    keep = "--keep" in sys.argv[1:]
    wanted = args or list(SCENARIOS)
    unknown = [w for w in wanted if w not in SCENARIOS]
    if unknown:
        sys.exit("unknown scenario: %s (choices: %s)" % (", ".join(unknown), ", ".join(SCENARIOS)))
    if not os.path.exists(ZAIF):
        sys.exit("zaif binary not found at %s (run: zig build)" % ZAIF)

    root = tempfile.mkdtemp(prefix="zaif-scenario-")
    print("binary: %s" % ZAIF)
    print("scratch: %s" % root)
    try:
        for name in wanted:
            SCENARIOS[name](root)
    finally:
        for proc in smoke.servers:
            proc.terminate()
        if failures:
            print("\nFAILED: %d check(s): %s" % (len(failures), ", ".join(failures)))
        else:
            print("\nall scenario checks passed")
        if keep or failures:
            print("scratch kept at %s" % root)
        else:
            shutil.rmtree(root, ignore_errors=True)
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
