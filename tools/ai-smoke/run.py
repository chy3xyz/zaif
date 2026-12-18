#!/usr/bin/env python3
"""Offline smoke tests for zaif: the real binary against a fake provider.

No network and no API key: every request goes to tools/ai-smoke/fake_server.py,
which replays a scripted conversation. The cases are grouped by topic:

  cases_loop.py      the turn loop, provider wire shapes, context and interrupts
  cases_prompt.py    prompt options, tool priming, hooks, MCP, autocli, zcli, skills
  cases_sessions.py  sessions, state, migration, export and the REPL
  cases_memory.py    persona, facets, memory, recall, life log and commands
  cases_web.py       the browser gateway, host titles, attach and capability summary
  cases_guard.py     the bash sandbox, the instruction guard, release and install

harness.py holds the shared Env, fake server and check helpers. Each case
module's docstring lists its cases; README.md is the table of what they guard.

Usage: python3 tools/ai-smoke/run.py [--keep] [--case-timeout=SECONDS] [case ...]
"""
import os
import shutil
import sys
import tempfile

# Sibling modules are importable when this file runs as a script and when
# tools/scenarios/run.py loads it by path, so make sure the directory is on
# sys.path in both cases.
_HERE = os.path.dirname(os.path.abspath(__file__))
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)

# Env, ZAIF, start_server, requests_of, system_text and servers are also what
# tools/scenarios/run.py imports from this module, so they stay names here.
from harness import (
    CaseTimeout, Env, ZAIF, failures, requests_of, run_case, servers,
    start_server, system_text,
)
from cases_loop import (
    case_anthropic, case_basic, case_budget, case_compact,
    case_context, case_escalate, case_image, case_interrupt,
    case_overflow, case_probe, case_queue, case_repeat,
    case_repl, case_resize, case_tier, case_tools,
    case_zedit,
)
from cases_prompt import (
    case_autocli, case_hooks, case_mcp, case_provider_options,
    case_skills, case_tool_priming, case_zcli,
)
from cases_sessions import (
    case_bad_numbers, case_big_output, case_changes, case_config,
    case_elapsed, case_export, case_list, case_lock,
    case_migrate, case_project, case_repl_new, case_resume,
    case_session_name, case_session_perms, case_session_rm, case_stats,
)
from cases_memory import (
    case_commands, case_facet, case_facet_switch, case_log,
    case_memory, case_persona, case_recall,
)
from cases_web import (
    case_attach, case_capabilities, case_host, case_web,
)
from cases_guard import (
    case_guard, case_install, case_release, case_sandbox,
)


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
