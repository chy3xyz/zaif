#!/usr/bin/env python3
"""A/B with repeats: does an optional tool change behaviour, or just add jitter?

Runs the live task set N times per arm, with fresh fixtures each time:

  bash    only bash, nothing advertised (today's default)
  zedit   tools/ai-tools/zedit.py on PATH and named through extra_tools

Reports pass rate, turns and tokens as mean and standard deviation, so a
smaller mean that comes with a much larger spread is visible as such.

  AI_MODEL=deepseek-chat AI_API_BASE=https://api.deepseek.com/v1 \
  DEEPSEEK_KEY=... python3 tools/ai-smoke/ab.py --repeats 5
"""
import argparse
import json
import os
import shutil
import statistics
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import live  # noqa: E402

ZEDIT = os.path.join(os.path.dirname(HERE), "ai-tools", "zedit.py")
ROUTER = os.environ.get("ROUTER_MODEL", "deepseek-v4-pro")
HINT = "zedit=exact text replace: zedit replace --file F --old-file A --new-file B"


def install_zedit(root):
    bindir = os.path.join(root, "bin")
    os.makedirs(bindir, exist_ok=True)
    target = os.path.join(bindir, "zedit")
    shutil.copy(ZEDIT, target)
    os.chmod(target, 0o755)
    return bindir


def used_tool(root, session):
    path = os.path.join(root, "ai", session, "transcript.json")
    if not os.path.exists(path):
        return 0
    return open(path).read().count("zedit")


def nudged(root, session):
    path = os.path.join(root, "ai", session, "transcript.json")
    if not os.path.exists(path):
        return 0
    return open(path).read().count("that command failed twice")


def arm_runs(arm, repeats, tasks, root, extra_cfg=None):
    bindir = None if arm == "bash" else install_zedit(root)
    extra = None if arm == "bash" else [HINT]
    parts = arm.split("-")
    profile = "full" if "full" in parts else "minimal"
    escalate = False if "noesc" in parts else None
    rows = []
    for rep in range(repeats):
        for t in tasks:
            sub = os.path.join(root, arm, "rep%02d" % rep)
            os.makedirs(sub, exist_ok=True)
            suffix = "-%s-r%02d" % (arm, rep)
            row = live.run_task(sub, t, path_prepend=bindir, extra_tools=extra,
                                suffix=suffix, tool_profile=profile, escalate=escalate,
                                extra_cfg=extra_cfg)
            if arm == "router" and not row["ok"]:
                first = row
                row = live.run_task(sub, t, path_prepend=bindir, extra_tools=extra,
                                    suffix=suffix + "-esc", tool_profile=profile,
                                    escalate=escalate, extra_cfg=extra_cfg,
                                    work_override=first["work"], model=ROUTER)
                row["turns"] = (first["turns"] or 0) + (row["turns"] or 0)
                row["tokens"] = (first["tokens"] or 0) + (row["tokens"] or 0)
                row["cost"] = round((first["cost"] or 0) + (row["cost"] or 0), 5)
                row["escalated"] = 1
            if not row["turns"]:
                print("  %-6s %-18s rep%d FAILED TO START: %s"
                      % (arm, row["name"], rep, " | ".join(row["stderr"]) or row["detail"]),
                      flush=True)
            row["arm"] = arm
            row["rep"] = rep
            row["used"] = used_tool(sub, t["name"] + suffix)
            row["nudged"] = nudged(sub, t["name"] + suffix)
            rows.append(row)
            print("  %-6s %-18s rep%d %s turns=%s tokens=%s used=%s"
                  % (arm, row["name"], rep, "PASS" if row["ok"] else "FAIL",
                     row["turns"], row["tokens"], row["used"]), flush=True)
    return rows


def stats(rows):
    turns = [r["turns"] or 0 for r in rows]
    tokens = [r["tokens"] or 0 for r in rows]
    cost = sum(r["cost"] or 0 for r in rows)
    passed = sum(1 for r in rows if r["ok"])
    return {"n": len(rows), "pass": passed, "cost": cost,
            "turns_mean": statistics.mean(turns) if turns else 0.0,
            "turns_sd": statistics.stdev(turns) if len(turns) > 1 else 0.0,
            "tok_mean": statistics.mean(tokens) if tokens else 0.0,
            "tok_sd": statistics.stdev(tokens) if len(tokens) > 1 else 0.0,
            "turns": turns, "tokens": tokens}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--repeats", type=int, default=5)
    ap.add_argument("--arms", default="bash,zedit",
                    help="bash, zedit (auto profile), zedit-minimal, zedit-full")
    ap.add_argument("--tasks", default="")
    ap.add_argument("--config", default="",
                    help="JSON merged into every session config, e.g. '{\"tool_output_max_chars\": 8000}'")
    args = ap.parse_args()
    if not os.environ.get(live.KEY_ENV):
        sys.exit("environment variable %s is not set" % live.KEY_ENV)
    tasks = live.tasks
    if args.tasks:
        wanted = args.tasks.split(",")
        tasks = [t for t in live.tasks if t["name"] in wanted]
    root = tempfile.mkdtemp(prefix="zaif-ab-")
    print("binary: %s\nmodel: %s\nrepeats: %d\ntasks: %s\nscratch: %s\n"
          % (live.ZAIF, live.MODEL, args.repeats, ", ".join(t["name"] for t in tasks), root))
    extra_cfg = json.loads(args.config) if args.config else None
    if extra_cfg:
        print("extra config: %s" % json.dumps(extra_cfg))
    results = {}
    for arm in args.arms.split(","):
        print("arm %s" % arm)
        results[arm] = arm_runs(arm, args.repeats, tasks, root, extra_cfg)
    print("")
    print("| arm | pass | turns mean | turns sd | tokens mean | tokens sd | cost |")
    print("| --- | --- | --- | --- | --- | --- | --- |")
    table = {}
    for arm, rows in results.items():
        st = stats(rows)
        table[arm] = st
        print("| %s | %d/%d | %.2f | %.2f | %.0f | %.0f | $%.4f |"
              % (arm, st["pass"], st["n"], st["turns_mean"], st["turns_sd"],
                 st["tok_mean"], st["tok_sd"], st["cost"]))
    for arm, rows in results.items():
        per = {}
        for r in rows:
            per.setdefault(r["name"], [0, 0, 0])
            per[r["name"]][0] += 1
            per[r["name"]][1] += 1 if r["ok"] else 0
            per[r["name"]][2] += 1 if r["used"] else 0
        print("\n%s per task: " % arm)
        for name in sorted(per):
            n, ok, used = per[name]
            fired = sum(1 for r in rows if r["name"] == name and r.get("nudged"))
            esc = sum(1 for r in rows if r["name"] == name and r.get("escalated"))
            extra_note = ", escalated %d/%d" % (esc, n) if arm == "router" else ""
            print("  %-18s pass %d/%d, tool used %d/%d, nudged %d/%d%s"
                  % (name, ok, n, used, n, fired, n, extra_note))
    print("\nscratch kept at %s" % root)
    return 0


if __name__ == "__main__":
    sys.exit(main())
