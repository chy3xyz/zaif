"""Smoke cases for persona, memory and the commands a session remembers.

  persona       the session persona.md reaches the system prompt; persona_file overrides it
  facet         a named persona facet replaces persona.md and shares one memory store
  facet-switch  --facet overrides one run only; REPL /facet switches, persists and rebuilds the prompt
  memory        the memory index and its notes reach the prompt; memory_dir overrides it
  recall        zaif recall: ranked line snippets across memory, notes, transcript, life log and result.md
  log           the life log: one JSON line per finished task and `zaif log`
  commands      the command registry remembers successful bash commands and names them in the prompt
"""

import json
import os
import subprocess

from harness import Env, ZAIF, check, requests_of, start_server, system_text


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
    check("the prompt refers to the memory directory via an env var, keeping the prefix stable",
          "Directory: $ZAIF_MEMORY_DIR" in sys1 and shared_mem not in sys1)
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
              and "zaif-smoke-registry-tool" in sys_second, sys_second[-400:])
        check("the note omits volatile counts so it stays cacheable",
              "1 ok / 1" not in sys_second, sys_second[-400:])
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
    check("the note stays stable after a failed run",
          "zaif-smoke-registry-tool" in sys_third and "1 ok / 2" not in sys_third, sys_third[-300:])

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
