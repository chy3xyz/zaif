"""Smoke cases for the browser gateway, host titles, attach and the capability summary.

  web           the browser gateway: page, assets, token gating, a terminal over a WebSocket
  host          tmux select-pane and the ZAIF_HOST_BIN rename-pane protocol get the pane id and the meter title
  attach        a second terminal attaches to a running REPL over its local socket
  capabilities  the effective capability summary: sandbox none, workdir, limits, env filter, web, attach
"""

import json
import os
import subprocess
import threading
import time

import web_client

from harness import Env, ZAIF, check, start_server


def case_web(root):
    """The browser gateway, driven without a browser.

    The terminal command is /bin/cat: what the client types has to come back
    as render frames, which is the whole path (WebSocket -> PTY -> program ->
    render) without depending on a model or a key.
    """
    print("web")
    cache = os.path.join(root, "web-cache")
    os.makedirs(cache, exist_ok=True)
    env = dict(os.environ)
    env["ZAIF_CACHE_DIR"] = cache
    env["ZAIF_AI_DIR"] = os.path.join(cache, "ai")

    def cli(*args, timeout=30):
        return subprocess.run([ZAIF, "web", *args], env=env, capture_output=True,
                              text=True, timeout=timeout)

    up = cli("--session", "demo", "--up")
    check("--up enables the web channel", up.returncode == 0 and "on the web" in up.stdout,
          up.stdout + up.stderr)

    watch = cli("--session", "watch", "--up", "--read-only")
    check("--up --read-only marks the token", watch.returncode == 0 and "read-only" in watch.stdout,
          watch.stdout + watch.stderr)

    port = web_client.free_port()
    gw = subprocess.Popen([ZAIF, "web", "--serve", "--port", str(port), "--terminal-cmd", "/bin/cat"],
                          env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    try:
        up_ok = web_client.wait_for(lambda: web_client.http_get(port, "/health")[0] == 200, 10)
        check("the gateway answers /health", up_ok)
        if not up_ok:
            return

        status, body = web_client.http_get(port, "/")
        check("the page is served", status == 200 and "<html" in body.lower(), status)
        check("the page carries the phone key bar",
              'id="keybar"' in body and 'data-key="ctrl"' in body, body[-200:])
        status, body = web_client.http_get(port, "/assets/xterm.mjs")
        check("the xterm asset is served", status == 200 and len(body) > 1000, status)
        status, body = web_client.http_get(port, "/sessions")
        check("/sessions lists the enabled sessions",
              status == 200 and "demo" in body and "watch" in body, body)
        status, _ = web_client.http_get(port, "/nope")
        check("an unknown path is a 404", status == 404, status)

        token = web_client.token_for(cache, "demo")
        status, body = web_client.http_get(port, "/preflight?session=demo&token=" + token)
        check("preflight accepts the token", status == 200 and '"ok":true' in body, body)
        status, body = web_client.http_get(port, "/preflight?session=demo&token=wrong")
        check("preflight refuses a wrong token", status == 200 and "bad_token" in body, body)
        status, body = web_client.http_get(port, "/preflight?session=missing")
        check("preflight reports a session without a channel",
              status == 200 and "channel_off" in body, body)

        refused = web_client.upgrade_status(port, "/ws/demo?token=wrong")
        check("an upgrade with a wrong token is refused", " 401" in refused, refused)

        ws = web_client.WsClient(port, "/ws/demo?token=" + token)
        ws.send({"attach_client": {"cli_assets": {"terminal_window_size": {"cols": 80, "rows": 24}},
                                   "is_web_client": True}})
        ws.send({"action": {"action": {"write": {"bytes": "WEB_MARKER\n"}}}})
        text = ws.read_until("WEB_MARKER", 10)
        check("what the browser types reaches the terminal and comes back",
              "WEB_MARKER" in text, text[-200:])

        status_out = cli("--status").stdout
        check("--status reports the attached browser", "attached: 1 browser" in status_out, status_out)

        ws.send({"terminal_resize": {"new_size": {"cols": 100, "rows": 30}}})

        # A second browser joins the same terminal: it is given the recent
        # output, it is counted, and what it types is seen by the first one.
        second = web_client.WsClient(port, "/ws/demo?token=" + token)
        second.send({"attach_client": {"cli_assets": {"terminal_window_size": {"cols": 100, "rows": 30}},
                                       "is_web_client": True}})
        replay = second.read_until("WEB_MARKER", 5)
        check("a browser that joins later is given the recent output",
              "WEB_MARKER" in replay, replay[-200:])

        both = cli("--status").stdout
        check("--status counts both browsers", "attached: 2 browsers" in both, both)

        second.send({"action": {"action": {"write": {"bytes": "FROM_SECOND\n"}}}})
        seen = ws.read_until("FROM_SECOND", 5)
        check("what the second browser types is seen by the first",
              "FROM_SECOND" in seen, seen[-200:])
        second.close()
        ws.close()

        # A read-only token attaches and is told so, but its input never
        # reaches the terminal: cat echoes nothing because it gets nothing.
        ro_token = web_client.token_for(cache, "watch")
        ro = web_client.WsClient(port, "/ws/watch?token=" + ro_token)
        notice = ro.read_text(2.0)
        check("a read-only token is told it is read-only", '"read_only":true' in notice, notice[:200])
        ro.send({"attach_client": {"cli_assets": {"terminal_window_size": {"cols": 80, "rows": 24}}}})
        ro.send({"action": {"action": {"write": {"bytes": "NOPE\n"}}}})
        after = ro.read_text(1.5)
        check("input from a read-only token never reaches the terminal", "NOPE" not in after, after[:200])
        ro.close()

        down = cli("--session", "watch", "--down")
        check("--down disables the channel", down.returncode == 0 and "off the web" in down.stdout,
              down.stdout + down.stderr)
        status, body = web_client.http_get(port, "/preflight?session=watch&token=" + ro_token)
        check("preflight reports the channel as off", status == 200 and "channel_off" in body, body)
    finally:
        cli("--stop")
        try:
            gw.wait(timeout=10)
        except subprocess.TimeoutExpired:
            gw.kill()
            gw.wait(timeout=5)
        out = (gw.stdout.read() if gw.stdout else "") + (gw.stderr.read() if gw.stderr else "")
        check("the gateway exits cleanly on --stop", gw.returncode == 0, out[-300:])

    status_out = cli("--status").stdout
    check("--status says the gateway is gone", "(not reachable)" in status_out, status_out)
    return None


def case_host(root):
    """A tmux pane gets its title via select-pane; ZAIF_PANE_ID still wins.

    A fake tmux on PATH records the argv the real binary spawns, so no
    multiplexer is needed. The title call is best effort: the run must still
    succeed if the host is missing.
    """
    print("host")
    env = Env(root, "host")
    work = os.path.join(root, "work-host")
    os.makedirs(work, exist_ok=True)
    bindir = os.path.join(root, "bin-host")
    os.makedirs(bindir, exist_ok=True)

    def recorder(name, log_path):
        path = os.path.join(bindir, name)
        with open(path, "w") as f:
            f.write("#!/bin/sh\nprintf '%%s\\n' \"$@\" >> '%s'\n" % log_path)
        os.chmod(path, 0o755)
        return path

    tmux_log = os.path.join(root, "tmux-argv.txt")
    recorder("tmux", tmux_log)
    _, port, _ = start_server(root, "host", [{"kind": "text", "text": "host title ok"}])
    env.shared_config(port)

    e = env.env()
    e.pop("ZAIF_PANE_ID", None)
    e.pop("ZAIF_HOST_BIN", None)
    e["TMUX"] = "/tmp/tmux-host/default,1,0"
    e["TMUX_PANE"] = "%3"
    e["PATH"] = bindir + os.pathsep + e.get("PATH", "")
    proc = subprocess.run([ZAIF, "-p", "Say hello.", "--session", env.session,
                           "--workdir", work], env=e, cwd=work,
                          capture_output=True, text=True, timeout=90)
    check("the run succeeds inside a tmux pane", proc.returncode == 0,
          proc.stderr[-300:])
    lines = []
    if os.path.exists(tmux_log):
        with open(tmux_log) as f:
            lines = f.read().splitlines()
    titles = [lines[i + 4] for i in range(0, len(lines) - 4, 5)
              if lines[i:i + 4] == ["select-pane", "-t", "%3", "-T"]]
    check("tmux select-pane gets the pane id and a title", len(titles) > 0, lines[:20])
    check("the title carries the meter summary", any(t.startswith("AI ") for t in titles),
          titles[:5])
    check("the finishing title is marked done", any("AI done " in t for t in titles),
          titles[:5])

    # A host pane uses the ZAIF_HOST_BIN rename-pane protocol, and ZAIF_PANE_ID
    # wins over tmux.
    host_log = os.path.join(root, "zaif-argv.txt")
    host_bin = recorder("fake-host", host_log)
    env2 = Env(root, "host-pane")
    env2.shared_config(port)
    e2 = env2.env()
    e2["ZAIF_PANE_ID"] = "7"
    e2["ZAIF_HOST_BIN"] = host_bin
    e2["TMUX"] = "/tmp/tmux-host/default,1,0"
    e2["TMUX_PANE"] = "%3"
    proc = subprocess.run([ZAIF, "-p", "Say hello again.", "--session", env2.session,
                           "--workdir", work], env=e2, cwd=work,
                          capture_output=True, text=True, timeout=90)
    check("the run succeeds inside a host pane", proc.returncode == 0,
          proc.stderr[-300:])
    zargs = []
    if os.path.exists(host_log):
        with open(host_log) as f:
            zargs = f.read().splitlines()
    check("the host binary's action rename-pane receives the pane id and the title",
          any(zargs[i] == "action" and zargs[i + 1] == "rename-pane" and
              zargs[i + 3] == "--pane-id" and zargs[i + 4] == "7"
              for i in range(0, len(zargs) - 4, 5)), zargs[:20])
    after_tmux = []
    if os.path.exists(tmux_log):
        with open(tmux_log) as f:
            after_tmux = f.read().splitlines()
    check("ZAIF_PANE_ID wins over tmux: the tmux command is not called again",
          len(after_tmux) == len(lines), after_tmux[len(lines):])
    return None


def case_attach(root):
    """A running REPL serves a local socket: a second CLI attaches while the lock is held."""
    print("attach")
    env = Env(root, "att")
    work = os.path.join(root, "work-att")
    os.makedirs(work, exist_ok=True)
    _, port, _ = start_server(root, "att", [{"kind": "text", "text": "attached answer"}])
    env.shared_config(port)
    env.config(model="deepseek-chat", provider="openai-chat",
               api_base="http://127.0.0.1:%d/v1" % port, api_key_env="SMOKE_KEY")

    sock = os.path.join(env.dir, "attach.sock")
    repl = subprocess.Popen([ZAIF, "--session", "att"], cwd=work, env=env.env(),
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, text=True)
    att = None
    try:
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline and not os.path.exists(sock):
            time.sleep(0.05)
        check("a running REPL opens attach.sock in the session directory", os.path.exists(sock))
        if not os.path.exists(sock):
            return None
        check("the attach socket is owner-only", os.stat(sock).st_mode & 0o777 == 0o600,
              oct(os.stat(sock).st_mode & 0o777))
        check("the session directory is still owner-only", os.stat(env.dir).st_mode & 0o777 == 0o700)

        busy = env.cli("-p", "second", "--session", "att")
        check("a plain --session still refuses with busy",
              busy.returncode == 1 and "busy" in busy.stderr, busy.stderr[-200:])

        att = subprocess.Popen([ZAIF, "attach", "--session", "att"], cwd=work, env=env.env(),
                               stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                               stderr=subprocess.PIPE, text=True)
        seen = []
        def pump():
            for line in att.stdout:
                seen.append(line)
        threading.Thread(target=pump, daemon=True).start()

        att.stdin.write("say attached answer\n")
        att.stdin.flush()

        deadline = time.monotonic() + 30
        found = False
        while time.monotonic() < deadline:
            if "attached answer" in "".join(seen):
                found = True
                break
            time.sleep(0.05)
        check("the attached terminal sees the live reply", found, "".join(seen)[-200:])

        deadline = time.monotonic() + 5
        recorded = False
        while time.monotonic() < deadline:
            try:
                recorded = "say attached answer" in json.dumps(env.transcript())
            except (OSError, ValueError):
                recorded = False
            if recorded:
                break
            time.sleep(0.05)
        check("the attached line ran in the same session", recorded)

        att.stdin.close()
        att.wait(timeout=15)
        check("EOF detaches the client with exit 0", att.returncode == 0, str(att.returncode))
        check("the REPL is still running after the client left", repl.poll() is None,
              "repl exited %s" % repl.poll())

        repl.stdin.write("/quit\n")
        repl.stdin.flush()
        out, err = repl.communicate(timeout=30)
        check("the REPL quits cleanly after an attach", repl.returncode == 0, err[-200:])
        check("the socket is removed when the REPL exits", not os.path.exists(sock))

        gone = env.cli("attach", "--session", "att")
        check("attach without a running REPL exits 1 with a hint",
              gone.returncode == 1 and "no running interactive REPL" in gone.stderr, gone.stderr[-200:])
    finally:
        for proc in (att, repl):
            if proc is not None and proc.poll() is None:
                proc.kill()
                try:
                    proc.wait(timeout=5)
                except Exception:
                    pass
    return None


def case_capabilities(root):
    """zaif capabilities: the effective capability summary in text and JSON."""
    print("capabilities")
    env = Env(root, "cap")
    work = os.path.join(root, "work-cap")
    os.makedirs(work, exist_ok=True)
    cache = os.path.join(root, "cache-cap")

    env.config(
        workdir=work,
        model="deepseek-chat",
        provider="openai-chat",
        api_base="http://127.0.0.1:1/v1",
        api_key_env="SMOKE_KEY",
        max_turns=7,
        max_cost_usd=2.5,
        bash_timeout_s=33,
        tool_output_max_chars=1234,
        repeat_guard=2,
        request_max_retries=1,
        queue_timeout_s=42,
        context_window=64000,
        compact_after_turns=4,
        compact_over_tokens=50000,
        compact_at_window_fraction=0.75,
        tool_profile="full",
        bash_env_allow=["SMOKE_KEY"],
    )
    e = env.env()
    e["ZAIF_CACHE_DIR"] = cache
    e["CAP_TEST_SECRET_TOKEN"] = "capability-secret-value"

    text = subprocess.run([ZAIF, "capabilities", "--session", "cap"], env=e, cwd=work,
                          capture_output=True, text=True, timeout=60)
    check("capabilities exits 0", text.returncode == 0, text.stderr[-300:])
    check("the text names the workdir and sandbox none",
          work in text.stdout and "sandbox: none" in text.stdout, text.stdout[:300])
    check("the text shows the configured limits",
          "max_turns 7" in text.stdout and "bash_timeout_s 33" in text.stdout, text.stdout[:300])
    check("the text names the env filter and allow list",
          "allow: SMOKE_KEY" in text.stdout and "CAP_TEST_SECRET_TOKEN" in text.stdout,
          text.stdout[:400])
    check("the text does not print a secret value", "capability-secret-value" not in text.stdout)
    check("the text links the capability model", "docs/capabilities.md" in text.stdout)

    proc = subprocess.run([ZAIF, "capabilities", "--session", "cap", "--json"], env=e, cwd=work,
                          capture_output=True, text=True, timeout=60)
    check("capabilities --json exits 0", proc.returncode == 0, proc.stderr[-300:])
    try:
        doc = json.loads(proc.stdout)
    except ValueError:
        doc = {}
        check("--json prints json", False, proc.stdout[:200])
    attach_socket = doc.get("attach", {}).get("socket") or os.path.join(env.dir, "attach.sock")
    check("json: sandbox is none", doc.get("sandbox") == "none", str(doc)[:200])
    check("json: confirmation is none", doc.get("confirmation") == "none", str(doc)[:200])
    check("json: the session workdir", doc.get("workdir") == work, str(doc)[:200])
    check("json: provider, model and tool",
          doc.get("provider") == "openai-chat" and doc.get("model") == "deepseek-chat" and doc.get("tool") == "bash",
          str(doc)[:200])
    check("json: tool profile and its resolved form",
          doc.get("tool_profile") == "full" and doc.get("tool_profile_resolved") == "full",
          str(doc)[:200])
    lim = doc.get("limits", {})
    check("json: limits come from the session config",
          lim.get("max_turns") == 7 and lim.get("max_cost_usd") == 2.5
          and lim.get("bash_timeout_s") == 33 and lim.get("tool_output_max_chars") == 1234
          and lim.get("repeat_guard") == 2 and lim.get("request_max_retries") == 1
          and lim.get("queue_timeout_s") == 42 and lim.get("context_window") == 64000
          and lim.get("compact_after_turns") == 4 and lim.get("compact_over_tokens") == 50000
          and lim.get("compact_at_window_fraction") == 0.75, str(lim))
    check("json: bash_env_allow is the configured list", doc.get("bash_env_allow") == ["SMOKE_KEY"], str(doc)[:200])
    stripped = doc.get("bash_env_stripped", [])
    check("json: a secret-looking env name is reported stripped",
          "CAP_TEST_SECRET_TOKEN" in stripped and "SMOKE_KEY" not in stripped, str(stripped))
    check("json: suffixes come from the filter",
          "_KEY" in doc.get("bash_env_stripped_suffixes", []) and "_TOKEN" in doc.get("bash_env_stripped_suffixes", []),
          str(doc.get("bash_env_stripped_suffixes"))[:200])
    check("json: the secret value is not in the output", "capability-secret-value" not in proc.stdout)
    check("json: web is off and attach is not present",
          doc.get("web", {}).get("channel") == "off" and doc.get("attach", {}).get("present") is False,
          str(doc)[:200])
    check("json: the summary points at the capability model", doc.get("doc") == "docs/capabilities.md")

    # The web channel is the token file: --up --read-only turns it on, read-only.
    up = subprocess.run([ZAIF, "web", "--session", "cap", "--up", "--read-only"], env=e,
                        cwd=work, capture_output=True, text=True, timeout=60)
    check("zaif web --up --read-only exits 0", up.returncode == 0, up.stderr[-200:])
    proc = subprocess.run([ZAIF, "capabilities", "--session", "cap", "--json"], env=e, cwd=work,
                          capture_output=True, text=True, timeout=60)
    try:
        doc = json.loads(proc.stdout)
    except ValueError:
        doc = {}
    check("json: an enabled web channel is on and read-only",
          doc.get("web", {}).get("channel") == "on" and doc.get("web", {}).get("read_only") is True,
          str(doc.get("web"))[:200])
    down = subprocess.run([ZAIF, "web", "--session", "cap", "--down"], env=e,
                          cwd=work, capture_output=True, text=True, timeout=60)
    check("zaif web --down exits 0", down.returncode == 0, down.stderr[-200:])

    # An attach socket is presence on disk; the real socket is covered by the attach case.
    os.makedirs(os.path.dirname(attach_socket), exist_ok=True)
    with open(attach_socket, "w"):
        pass
    proc = subprocess.run([ZAIF, "capabilities", "--session", "cap", "--json"], env=e, cwd=work,
                          capture_output=True, text=True, timeout=60)
    try:
        doc = json.loads(proc.stdout)
    except ValueError:
        doc = {}
    check("json: an existing attach socket is reported present",
          doc.get("attach", {}).get("present") is True and doc.get("attach", {}).get("socket") == attach_socket,
          str(doc.get("attach"))[:200])
    os.remove(attach_socket)

    bad = subprocess.run([ZAIF, "capabilities", "--session", "../escape"], env=e, cwd=work,
                         capture_output=True, text=True, timeout=60)
    check("an invalid session name is refused",
          bad.returncode == 2 and "invalid session name" in bad.stderr, bad.stderr[-200:])
    return None
