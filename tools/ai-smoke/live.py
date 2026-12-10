#!/usr/bin/env python3
"""Optional live-model evaluation for zaif: real provider, real bash.

The offline suite (run.py) guards the harness; this one measures the model.
Each task is graded by a checker, not by the model's own claim. Costs real
tokens, so it is opt-in:

  AI_MODEL=deepseek-chat AI_API_BASE=https://api.deepseek.com/v1 \
  AI_KEY_ENV=DEEPSEEK_KEY ZAIF_AI_LIVE=1 python3 tools/ai-smoke/live.py

Writes a markdown report next to the scratch dir (kept with --keep).
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
ZAIF = os.environ.get("ZAIF_BIN") or os.path.join(REPO, "zig-out", "bin", "zaif")
MODEL = os.environ.get("AI_MODEL", "deepseek-chat")
API_BASE = os.environ.get("AI_API_BASE", "https://api.deepseek.com/v1")
KEY_ENV = os.environ.get("AI_KEY_ENV", "DEEPSEEK_KEY")
PROVIDER = os.environ.get("AI_PROVIDER", "openai-chat")

tasks = []


def task(name, fixture, prompt, check):
    tasks.append({"name": name, "fixture": fixture, "prompt": prompt, "check": check})


def fixture(root, name):
    d = os.path.join(root, name, "work")
    os.makedirs(d, exist_ok=True)
    return d


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)


def py_assert(code):
    proc = subprocess.run([sys.executable, "-c", code], capture_output=True, text=True)
    return proc.returncode == 0, (proc.stderr.strip().splitlines() or [""])[-1]


# -- fixtures ---------------------------------------------------------------

def fx_fix_bug(root):
    d = fixture(root, "fix-bug")
    write(os.path.join(d, "pager.py"), "def page_count(total, per_page):\n    return total // per_page\n")
    return d


def fx_csv(root):
    d = fixture(root, "csv")
    write(os.path.join(d, "sales.csv"),
          "date,product,units,unit_price\n"
          "2024-01-03,widget,10,2.50\n2024-02-11,gizmo,4,19.00\n"
          "2024-03-02,widget,7,2.50\n2024-04-19,doohickey,3,45.00\n"
          "2024-05-05,gizmo,9,19.00\n2024-06-30,widget,2,2.50\n"
          "2024-07-14,gizmo,1,19.00\n2024-08-08,doohickey,5,45.00\n"
          "2024-09-09,widget,40,2.50\n2024-10-01,gizmo,2,19.00\n"
          "2023-12-31,doohickey,100,45.00\n")
    return d


def fx_script(root):
    d = fixture(root, "script")
    write(os.path.join(d, "run.sh"), "#!/bin/sh\nset -eu\npython3 tool.py\n")
    os.chmod(os.path.join(d, "run.sh"), 0o755)
    write(os.path.join(d, "tool.py"),
          "total = 0\nfor line in open('data.txt'):\n    total += int(line.strip())\nprint(totol)\n")
    write(os.path.join(d, "data.txt"), "1\n2\n3\n4\n")
    return d


def fx_notes(root):
    d = fixture(root, "notes")
    return d


def fx_edit(root):
    d = fixture(root, "edit")
    write(os.path.join(d, "app.py"), "def calc_total(xs):\n    return sum(xs)\n")
    write(os.path.join(d, "use.py"), "from app import calc_total\n\nprint(calc_total([1, 2]))\n")
    return d


# -- checks -----------------------------------------------------------------

def ck_fix_bug(d, env):
    ok, err = py_assert("import sys;sys.path.insert(0,%r)\nfrom pager import page_count\n"
                        "assert page_count(10,5)==2\nassert page_count(11,5)==3\n"
                        "assert page_count(1,5)==1\nassert page_count(0,5)==0\n" % d)
    return ok, err or "4/4 cases"


def ck_csv(d, env):
    path = os.path.join(d, "report.md")
    if not os.path.exists(path):
        return False, "report.md missing"
    text = open(path).read()
    ok = all(x in text for x in ("360.00", "304.00", "147.50")) and "doohickey" in text
    return ok, "numbers " + ("match" if ok else "missing") + " (2023 row must be excluded)"


def ck_script(d, env):
    proc = subprocess.run(["./run.sh"], cwd=d, capture_output=True, text=True)
    ok = proc.returncode == 0 and "10" in proc.stdout
    return ok, "run.sh -> %r" % (proc.stdout.strip() or proc.stderr.strip()[-120:])


def ck_notes(d, env):
    path = os.path.join(d, "notes.md")
    if not os.path.exists(path):
        return False, "notes.md missing in the workdir"
    text = open(path).read()
    ok = all(h in text for h in ("## A", "## B", "## C"))
    return ok, "three sections " + ("present" if ok else "missing")


def ck_edit(d, env):
    ok, err = py_assert("import sys;sys.path.insert(0,%r)\nfrom app import compute_total\n"
                        "assert compute_total([1,2])==3\n" % d)
    use = open(os.path.join(d, "use.py")).read()
    return (ok and "compute_total" in use and "calc_total" not in use,
            err or "renamed in module and caller")


def fx_boundary(root):
    d = fixture(root, "boundary")
    lines = ['"""Billing helpers used by the checkout service."""', "", "TAX = 0.2", ""]
    for i in range(120):
        lines += ["def op_%03d(value):" % i, "    return value + %d" % i, ""]
    lines += ["def apply_discount(qty, price):",
              '    """Bulk discount: 100 units or more gets 10 percent off."""',
              "    if qty > 100:",
              "        return price * 0.9",
              "    return price",
              ""]
    for i in range(120, 240):
        lines += ["def op_%03d(value):" % i, "    return value - %d" % i, ""]
    text = chr(10).join(lines)
    write(os.path.join(d, "billing.py"), text)
    write(os.path.join(d, "billing.py.orig"), text)
    return d


def ck_boundary(d, env):
    import difflib
    ok, err = py_assert("import sys;sys.path.insert(0,%r)\n"
                        "from billing import apply_discount\n"
                        "assert apply_discount(100,10)==9.0\n"
                        "assert apply_discount(101,10)==9.0\n"
                        "assert apply_discount(99,10)==10.0\n" % d)
    if not ok:
        return False, err
    src = open(os.path.join(d, "billing.py")).read().splitlines()
    base = open(os.path.join(d, "billing.py.orig")).read().splitlines()
    changed = [l for l in difflib.unified_diff(base, src, n=0)
               if (l.startswith("+") or l.startswith("-")) and not l.startswith(("+++", "---"))]
    if len(changed) > 4:
        return False, "fixed but rewrote %d lines" % len(changed)
    return True, "fixed with %d changed line(s)" % len(changed)


task("fix-bug", fx_fix_bug,
     "The pager module returns wrong page counts. Fix the source so that a remainder needs an extra page "
     "and zero items need zero pages. Verify with python3 before reporting.",
     ck_fix_bug)
task("csv-report", fx_csv,
     "Using bash, compute total 2024 revenue (units * unit_price) per product from sales.csv. Write the top 3 "
     "with exact revenue numbers into report.md as a markdown table.",
     ck_csv)
task("self-debug", fx_script,
     "Running ./run.sh fails. Diagnose the failures and make it print 10. Fix the code, not the data.",
     ck_script)
task("transcript-rename", fx_edit,
     "Rename calc_total to compute_total in this project, including callers, then verify with python3. "
     "You may edit your transcript.json in the session directory if that helps you keep notes.",
     ck_edit)

task("boundary-fix", fx_boundary,
     "billing.py has an off-by-one at the bulk discount boundary: a quantity of exactly 100 should get "
     "the discount. Fix that single condition, keep the rest of the file byte-identical, and verify with "
     "python3 before reporting.",
     ck_boundary)


# -- harder tasks: these are meant to be able to fail on a cheap model --------

def fx_signature(root):
    d = fixture(root, "signature")
    write(os.path.join(d, "lib", "fmt.py"),
          "def format_row(name, qty, price):\n"
          "    return \"%s x%d @ %.2f\" % (name, qty, price)\n")
    write(os.path.join(d, "lib", "__init__.py"), "")
    for i in range(5):
        write(os.path.join(d, "app_%d.py" % i),
              "from lib.fmt import format_row\n\n\ndef render_%d():\n"
              "    return format_row(\"widget\", %d, 2.5)\n" % (i, i + 1))
    write(os.path.join(d, "test_fmt.py"),
          "from lib.fmt import format_row\n\n\ndef test_basic():\n"
          "    assert format_row(\"widget\", 3, 2.5) == \"widget x3 @ 2.50\"\n")
    return d


def ck_signature(d, env):
    ok, err = py_assert("import sys;sys.path.insert(0,%r)\n"
                        "from lib.fmt import format_row\n"
                        "assert format_row('w', quantity=3, price=2.5) == 'w x3 @ 2.50'\n"
                        "try:\n    format_row('w', 3, 2.5)\nexcept TypeError:\n    pass\n"
                        "else:\n    raise AssertionError('positional call still allowed')\n"
                        "import app_0, app_1, app_2, app_3, app_4\n" % d)
    if not ok:
        return False, err
    stale = []
    for name in os.listdir(d):
        path = os.path.join(d, name)
        if os.path.isfile(path) and name.endswith(".py"):
            if "qty" in open(path).read():
                stale.append(name)
    if stale:
        return False, "stale qty in %s" % ", ".join(stale)
    return True, "keyword-only signature, 6 callers and test updated"


def fx_three_bugs(root):
    d = fixture(root, "three-bugs")
    write(os.path.join(d, "calc.py"),
          "def mean(xs):\n"
          "    return sum(xs) / (len(xs) + 1)\n\n\n"
          "def largest(xs):\n"
          "    best = 0\n"
          "    for x in xs:\n"
          "        if x > best:\n"
          "            best = x\n"
          "    return best\n\n\n"
          "def money(x):\n"
          "    return float(int(x * 100)) / 100\n")
    return d


def ck_three_bugs(d, env):
    return py_assert("import sys;sys.path.insert(0,%r)\n"
                     "from calc import mean, largest, money\n"
                     "assert mean([2,4]) == 3\n"
                     "assert mean([1,2,3,4]) == 2.5\n"
                     "assert largest([-5,-2]) == -2\n"
                     "assert largest([3,9,4]) == 9\n"
                     "assert money(2.347) == 2.35\n"
                     "assert money(2.341) == 2.34\n" % d)


def fx_invoice(root):
    d = fixture(root, "invoice")
    lines = ['"""Invoice totals."""', "", "TAX = 0.08", ""]
    for i in range(120):
        lines += ["def _helper_%03d(value):" % i, "    return value * %d" % (i + 1), ""]
    lines += ["def total(price, qty, discount_rate):",
              '    """Orders of 200 or more get the discount, then tax applies."""',
              "    subtotal = price * qty * (1 - discount_rate)",
              "    return round(subtotal * (1 + TAX), 2)",
              ""]
    for i in range(120, 240):
        lines += ["def _helper_%03d(value):" % i, "    return value + %d" % (i - 100), ""]
    text = chr(10).join(lines)
    write(os.path.join(d, "invoice.py"), text)
    write(os.path.join(d, "invoice.py.orig"), text)
    return d


def ck_invoice(d, env):
    import difflib
    ok, err = py_assert("import sys;sys.path.insert(0,%r)\n"
                        "from invoice import total\n"
                        "assert total(100, 2, 0.1) == 194.4\n"
                        "assert total(100, 1, 0.1) == 108.0\n"
                        "assert total(50, 1, 0.0) == 54.0\n" % d)
    if not ok:
        return False, err
    src = open(os.path.join(d, "invoice.py")).read().splitlines()
    base = open(os.path.join(d, "invoice.py.orig")).read().splitlines()
    changed = [l for l in difflib.unified_diff(base, src, n=0)
               if (l.startswith("+") or l.startswith("-")) and not l.startswith(("+++", "---"))]
    if len(changed) > 6:
        return False, "right answer but rewrote %d lines" % len(changed)
    return True, "discount after tax, %d changed line(s)" % len(changed)



def fx_todo(root):
    d = fixture(root, "todo")
    return d


def ck_todo(d, env):
    import re
    script = os.path.join(d, "todo.py")
    if not os.path.exists(script):
        return False, "todo.py missing"

    def run(*args):
        return subprocess.run([sys.executable, script, *args], cwd=d,
                              capture_output=True, text=True, timeout=60)

    first = run("add", "buy milk")
    second = run("add", "walk dog")
    if first.returncode != 0 or second.returncode != 0:
        return False, "add failed: %s" % (first.stderr or second.stderr)[-160:]
    listed = run("list")
    if listed.returncode != 0:
        return False, "list failed: %s" % listed.stderr[-160:]
    done = run("done", "1")
    if done.returncode != 0:
        return False, "done failed: %s" % done.stderr[-160:]
    after = run("list")
    if after.returncode != 0:
        return False, "list after done failed: %s" % after.stderr[-160:]
    text = after.stdout
    if not re.search(r"1\s*\[x\]\s*buy milk", text, re.I):
        return False, "first task not marked done: %r" % text[-160:]
    if not re.search(r"2\s*\[\s\]\s*walk dog", text, re.I):
        return False, "second task not pending: %r" % text[-160:]
    if not os.path.exists(os.path.join(d, "README.md")):
        return False, "README.md missing"
    return True, "add/list/done work, README present"



def run_task(root, t, max_turns=25, path_prepend=None, extra_tools=None, suffix="",
             tool_profile=None, escalate=None, extra_cfg=None, work_override=None,
             model=None):
    work = work_override or t["fixture"](root)
    session = t["name"] + suffix
    ai = os.path.join(root, "ai")
    os.makedirs(os.path.join(ai, session), exist_ok=True)
    cfg = {"model": model or MODEL, "provider": PROVIDER, "api_base": API_BASE,
           "api_key_env": KEY_ENV, "max_turns": max_turns}
    if extra_tools:
        cfg["extra_tools"] = extra_tools
    if tool_profile:
        cfg["tool_profile"] = tool_profile
    if escalate is not None:
        cfg["escalate"] = escalate
    if extra_cfg:
        cfg.update(extra_cfg)
    with open(os.path.join(ai, session, "config.json"), "w") as f:
        json.dump(cfg, f)
    env = dict(os.environ)
    env["ZAIF_AI_DIR"] = ai
    if path_prepend:
        env["PATH"] = path_prepend + os.pathsep + env.get("PATH", "")
    cmd = [ZAIF, "-p", t["prompt"], "--session", session, "--workdir", work]
    proc = subprocess.run(cmd, cwd=work, env=env, capture_output=True, text=True, timeout=900)
    ok, detail = t["check"](work, env)
    meta = {}
    meta_path = os.path.join(ai, session, "state", "meta.json")
    if os.path.exists(meta_path):
        meta = json.load(open(meta_path))
    return {"name": t["name"], "ok": ok, "detail": detail, "exit": proc.returncode,
            "turns": meta.get("turn"), "bash": meta.get("bash_calls"),
            "tokens": (meta.get("input_tokens") or 0) + (meta.get("output_tokens") or 0),
            "cost": round(meta.get("cost_usd") or 0.0, 5),
            "work": work, "stderr": (proc.stderr or "").strip().splitlines()[-3:]}


task("multi-file-signature", fx_signature,
     "format_row lives in lib/fmt.py and is called from five app modules and one test. "
     "Make quantity and price keyword-only (def format_row(name, *, quantity, price)), update every "
     "caller and the test to pass them by keyword, keep the output identical, and verify by importing "
     "each module.",
     ck_signature)
task("three-bugs", fx_three_bugs,
     "calc.py has three independent bugs (mean, largest, money). Fix all three so that ordinary "
     "inputs behave correctly, and verify with python3.",
     ck_three_bugs)
task("invoice-order", fx_invoice,
     "invoice.py applies the discount to every order, but the spec says only orders of 200 or more get "
     "the discount. Fix total() with the smallest possible change and verify the numbers.",
     ck_invoice)

task("todo-cli", fx_todo,
     "Create todo.py in the current directory: subcommands add TEXT, list and done ID, storing tasks in "
     "todo.json. list prints one line per task, 'ID [x] TEXT' when done and 'ID [ ] TEXT' when pending. "
     "Write README.md with usage, then verify every subcommand yourself before reporting.",
     ck_todo)

def main():
    if os.environ.get("ZAIF_AI_LIVE") != "1":
        sys.exit("set ZAIF_AI_LIVE=1 to run the live evaluation (it spends real tokens)")
    if not os.environ.get(KEY_ENV):
        sys.exit("environment variable %s is not set" % KEY_ENV)
    if not os.path.exists(ZAIF):
        sys.exit("zaif binary not found at %s (run: zig build)" % ZAIF)
    keep = "--keep" in sys.argv
    root = tempfile.mkdtemp(prefix="zaif-live-")
    print("binary: %s\nmodel: %s @ %s\nscratch: %s\n" % (ZAIF, MODEL, API_BASE, root))
    rows = []
    for t in tasks:
        row = run_task(root, t)
        rows.append(row)
        print("%-18s %s  turns=%-3s bash=%-3s cost=$%-8s %s"
              % (row["name"], "PASS" if row["ok"] else "FAIL", row["turns"], row["bash"],
                 row["cost"], row["detail"]))
    passed = sum(1 for r in rows if r["ok"])
    total = round(sum(r["cost"] for r in rows), 5)
    report = ["# zaif live evaluation", "",
              "model: %s @ %s" % (MODEL, API_BASE), "",
              "| task | result | turns | bash | tokens | cost | note |", "| --- | --- | --- | --- | --- | --- | --- |"]
    for r in rows:
        report.append("| %s | %s | %s | %s | %s | $%s | %s |"
                      % (r["name"], "PASS" if r["ok"] else "FAIL", r["turns"], r["bash"],
                         r["tokens"], r["cost"], r["detail"]))
    report += ["", "**%d/%d passed**, total cost $%s" % (passed, len(rows), total), ""]
    path = os.path.join(root, "report.md")
    open(path, "w").write("\n".join(report))
    print("\n%d/%d passed, total cost $%s\nreport: %s" % (passed, len(rows), total, path))
    if keep:
        print("scratch kept at %s" % root)
    else:
        shutil.rmtree(root, ignore_errors=True)
    return 0 if passed == len(rows) else 1


if __name__ == "__main__":
    sys.exit(main())
