"""Smoke cases for sessions: config, locks, state, migration, export and the REPL.

  config        a new session inherits the shared config at the AI dir root
  list          zaif --list shows each session's model and turn count
  lock          a second process on the same session exits 1 with "busy"
  resume        max_turns truncation exits 1 and the next run continues the same transcript
  elapsed       a resumed run reports its own duration, not the age of the session
  session-name  a name that would escape the AI directory is rejected
  session-rm    --list --json shape, then --rm busy, missing, traversal and removal
  project       AGENTS.md reaches the prompt from a subdirectory, and how to skip it
  changes       result.md lists the files a task added, modified and removed
  stats         --stats and --stats --json agree with --list --json
  bad-numbers   absurd tool indexes and negative usage counts are neutralised
  session-perms session files are owner-only; a lock that cannot be opened is not ignored
  big-output    a megabyte-sized command output is trimmed without reading it whole
  migrate       an old-style session gains format version 1, a backup and a matching sha
  export        a session archive round-trips, lists, runs again, refuses collisions and traversal
  repl-new      a session that has never run opens the REPL instead of refusing
"""

import glob
import hashlib
import io
import json
import os
import subprocess
import tarfile
import time

from harness import Env, METER, ZAIF, check, requests_of, start_server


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
