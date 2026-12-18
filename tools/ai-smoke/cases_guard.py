"""Smoke cases for the bash sandbox, the instruction guard and the packaging scripts.

  sandbox  the bash sandbox: workspace writes stay in bounds, read-only denies writes
  guard    the instruction guard: a bash write to a skill is warned about and listed by zaif guard
  release  tools/release.sh builds a named target's archive, layout and sha256
  install  install.sh: target detection for four hosts, dry-run URLs, a checksum-verified install
"""

import hashlib
import json
import os
import shutil
import subprocess
import sys
import tarfile

from harness import Env, REPO, ZAIF, check, requests_of, start_server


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
