"""Smoke cases for the prompt surface and tool integrations.

  provider-options  temperature, max_tokens and extra_headers reach both provider bodies
  tool-priming      built-in usage hints and Makefile/package.json commands reach the prompt
  hooks             pre_bash blocks a command with its output; post_bash appends output
                    and sees ZAIF_EXIT/ZAIF_ELAPSED_MS; a hanging hook is killed
  mcp               the MCP bridge: list/call a stdio server over JSON-RPC and the prompt note
  autocli           the prompt teaches autocli only when it is installed
  zcli              the prompt notes zcli only when installed, with wording for a zcli project
  skills            skills_dir and project_skills_dir reach the prompt; zaif skills lists and checks
"""

import json
import os
import subprocess
import sys
import time

from harness import (
    Env, HERE, ZAIF, check, requests_of, start_server, system_text,
)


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
