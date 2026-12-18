# The capability model

This is the authoritative description of what a zaif agent can do, with whose
authority, what limits it, and where each limit is enforced. File and
function names are the place to check when this page and the code disagree.
`zaif capabilities [--session NAME] [--json]` prints the effective summary for
one session (see [Checking a session](#checking-a-session-zaif-capabilities)).

The short version: one `bash` tool, running as the invoking user, with no
confirmation prompt. By default it has no sandbox; `sandbox: "workspace"` or
`"read-only"` adds an OS-enforced bound on file writes and (unless
`sandbox_network: true`) network access for the bash child. Everything else
here is about what reaches the model and what keeps a loop bounded.

## Authority: the one bash tool

The model has exactly one tool, `bash`. A tool call carries `command` (it may
also carry `description` and `timeout_s`), and the harness runs

    bash -lc "<command>"

with stdin ignored, stdout and stderr merged, and the current directory set to
the session's `workdir` (`src/agent/task.zig:runTask`, `src/bash_tool.zig:run`). An
unknown tool name is refused with `unknown tool ... (only bash is available)`.
The commands the prompt names (`rg`, `git`, `python3`, ...) are not tools in
their own right; they are commands that the bash tool can call.

With the default `sandbox: "off"` there is no sandbox, no allow-list and no
confirmation prompt. The child is the same OS user as zaif: it can read and
write every file that user can, connect wherever that user can, and start any
process that user can. The workdir is only the starting directory, not a jail:
a command can `cd` elsewhere, use absolute paths, reach the network and start
a process that outlives the call. The timeout kills the process group that was
started for that call; it cannot stop work that left the group (a daemonised
process, for example). `sandbox: "workspace"` or `"read-only"` bounds the
file writes and network access of that child tree — see
[The bash sandbox](#the-bash-sandbox).

Each call's full output is written to `<session>/log/outputs/<N>.out`, owner-only
(0600). The transcript receives the trimmed result described under
[the limits](#limits-and-where-they-are-enforced).

### The bash environment

`src/agent/env.zig:inheritEnviron` copies zaif's environment for the bash child,
dropping variables whose name ends in `_KEY`, `_TOKEN`, `_SECRET`, `_PASSWORD`,
`_PASSWD` or `_CREDENTIALS` (case-insensitive; `config.secret_env_suffixes`,
`config.isSecretEnvName`) unless `bash_env_allow` lists that exact name. It
adds `ZAIF_AI_SESSION=<session directory>`.

This is hygiene, not a boundary. Only names are matched: a secret whose
variable is called something else is inherited. Every file the user can read
(`.env`, `~/.netrc`, a key file, the session's own transcript) is still
readable with bash, and a name in `bash_env_allow` goes back into the
environment deliberately. The provider's API key (`api_key_env`) is held by
the zaif process for its requests and is kept out of the bash environment only
when its name matches the filter. `zaif capabilities` reports the allow list,
the suffixes, and the names present in its own environment that the filter
would drop — never a value.

### Hooks

`hooks` in `config.json` adds user shell commands around each bash tool call
(`src/hooks.zig`, called from `src/agent/task.zig:runTask`). They are your code and
run with the same authority as the bash tool: `bash -lc` in the workdir, the
bash environment plus the hook variables, no sandbox. They are not a boundary
against prompt injection: the model can edit `config.json` with bash, and a
hook only enforces the rule its author wrote.

- `pre_bash` hooks run in order before the command with `ZAIF_HOOK`,
  `ZAIF_COMMAND`, `ZAIF_WORKDIR` and `ZAIF_SESSION`. The first non-zero exit
  (or timeout) blocks the command; the hook's stdout and stderr become the
  tool result, clipped to 2000 characters and named
  `[harness] pre_bash hook ...`. A passing hook is silent.
- `post_bash` hooks run after the command with the same variables plus
  `ZAIF_EXIT` and `ZAIF_ELAPSED_MS`; their output is appended to the tool
  result and clipped to 2000 characters.
- `timeout_s` (default 10, 1..600) kills the hook's process group, like the
  bash timeout. Hook logs go to `<session>/log/hooks/<n>/outputs/`.

Hook variables are added to a copy of the bash environment for the hook only;
the bash command itself does not see them.

## The bash sandbox

`sandbox` in `config.json` is `"off"` (the default), `"workspace"` or
`"read-only"`; `sandbox_network` (default `false`) says whether the sandboxed
command may use the network. It is a boundary around the bash child and its
descendants only: the zaif process, its provider requests, the web gateway and
the attach socket are not sandboxed.

| Value | File writes | Network |
| --- | --- | --- |
| `off` | unrestricted, as before | unrestricted |
| `read-only` | denied (`file-write*` on macOS; a read-only root on Linux) | denied unless `sandbox_network` |
| `workspace` | only under the workdir, `/tmp` and `<session>/log/outputs` | denied unless `sandbox_network` |

- **macOS** runs the shell under `sandbox-exec -p <profile>`
  (`src/sandbox.zig:seatbeltProfile`): `(allow default)` leaves reads and
  process execution open, `(deny file-write*)` plus last-match exceptions
  allows writes only to the granted subtrees and `/dev/null`, and
  `(deny network*)` is added unless `sandbox_network` is set. Seatbelt is
  inherited by every descendant process.
- **Linux** uses `bwrap` when it is on `PATH` (`src/sandbox.zig:bwrapArgv`):
  `--ro-bind / /`, `--dev /dev`, `--proc /proc`, writable `--bind`s for the
  granted paths in workspace mode, `--unshare-net` unless the network is
  allowed, and `--die-with-parent`. bwrap needs unprivileged user namespaces
  (or a setuid install); if it cannot start, its error is the command output.
- **A missing helper is not a fallback.** When `sandbox` is not `off` and the
  helper (`sandbox-exec` or `bwrap`) is not on the bash tool's `PATH`, or the
  mode is not one of the three values, the bash call returns an `[error] ...`
  tool result saying so and the command is not run. It never executes
  unsandboxed.
- **Paths** are resolved before the rule is built (`/tmp` is `/private/tmp` on
  macOS), so a symlink that points out of the workdir does not grant a write
  (a hard link to a file is the same inode and is not stopped). The allowed
  subtrees are the whole workdir, all of `/tmp` and `<session>/log/outputs`; a
  command may still rewrite any file there.
- `sandbox_network: true` removes the denial completely: it is not a
  destination allow-list. `zaif capabilities` reports `sandbox`,
  `sandbox_network`, the helper this OS needs and whether it is on `PATH`.
  When a sandbox is on, the system prompt carries one line saying which mode
  and whether the network is on.

What the sandbox does not cover: reads (every file the user can read is still
readable, including secrets and the transcript), process execution, signals,
resource limits, and writes made on the command's behalf by another process
(AppleEvents/XPC, a daemon, a second terminal). It also does not sandbox zaif
itself. Treat it as a bound on the direct file writes and network access of
the bash process tree, not as a full security sandbox against a malicious
local user or a kernel bug; the OS account, a container or a VM remains the
stronger boundary. `/tmp` and the outputs directory are shared, writable
locations by design.

### The MCP bridge

`mcp_servers` in `config.json` names stdio Model Context Protocol servers:
`{"name":"fs","command":"npx","args":[...],"env":["KEY=value"]}`. They do not
add a second tool. When the list is not empty the prompt carries one bounded
note (at most 8 servers, 12 tools each, 1200 characters) built by spawning
each server and asking `tools/list`; the model then runs
`zaif mcp call SERVER TOOL --args '<JSON>'` through bash, which does the
`initialize` -> `notifications/initialized` -> `tools/call` JSON-RPC 2.0
exchange and prints the text content (exit 1 on `isError`).
`zaif mcp list [--json] [--session NAME]` is the same for `tools/list`.

A server is the same OS user as bash and has the same authority: a child
process, spawned for the command and killed after it, with stdin and stdout
as pipes (stderr is discarded). Its environment is the bash-filtered
environment (secret-looking names are dropped unless `bash_env_allow` lists
them) plus the server's own `env` entries. Every request is bounded by
`mcp_timeout_s` (default 30) and the server's process group is killed when it
expires; a message over 4 MiB is refused and a `tools/list` is capped at 512 tools.
Server and tool names and descriptions are text from the server: they go
through the same prompt-note bounds and are no more trusted than any other
command output. This is a bridge, not a sandbox.

## What enters the prompt, and how far to trust it

| Source | What is added | Trust |
| --- | --- | --- |
| Fixed system prompt | the compiled text in `src/prompt.md` via `src/prompt.zig:renderPrompt`: the one-tool rule, the workdir, the transcript path, the meter note | trusted code; still only text to the model |
| Task | your `-p` prompt or REPL line, and the later user messages in the transcript | the person at the keyboard: the highest-trust input, but still text the model can misread |
| Persona / facet | the `## Persona` block: the session's `persona.md` or `persona_file`, or a named facet file | a file in your session/AI directory, as trusted as your account |
| `instruction` | one prompt line from the session config | configuration text; same trust as the config |
| Hooks | `pre_bash` / `post_bash` shell commands from `config.json`; a blocking hook's output, or appended post output, enters a tool result | your own config and code, the same authority as bash: not a boundary, and the model can edit the config |
| Project instructions | `AGENTS.md` (`project_file`) found from the workdir up to the checkout root, clipped at `project_max_chars`, under `## Project instructions` | repository-controlled: untrusted until you read it; it can ask for anything bash can do. `--no-project` skips it for one run; `project_file: ""` disables the lookup |
| Transcript | `transcript.json` and the items sent as the conversation; it includes every command output and reply, and the model can edit the file | untrusted text; stores command output, including anything secret a command printed; one command's output can prompt-inject the next turn |
| Memory index | the `## Memory index` block from `memory/index.md` (clipped at `memory_max_chars`) plus note file names | agent-curated, so it holds anything the agent wrote; treat it like the transcript |
| Skills | one line per `*.md` file (path and first line) from `skills_dir` and the opt-in `project_skills_dir`; the body is read with bash when the model chooses | global skills are your files; project skills are repository-controlled and off unless you enable them: trust them like `AGENTS.md` |
| `autocli` / `zcli` notes | a paragraph added when the command is on `PATH`; the zcli note uses project wording inside a zcli project | derived from the installed tool and project files; text |
| MCP servers | one bounded paragraph naming the configured servers and their `tools/list` tool names (at most 8 servers, 12 names each, 1200 chars) | server-provided text from `mcp_servers`; untrusted, clipped and control characters replaced |
| Command registry | one line naming the top commands that succeeded before, from `<AI root>/command-registry.json` (command name and ok/use counts) | derived from the agent's own bash history; names are validated to command-name characters, counts are heuristic |
| Tool list / profile | names of detected commands and `extra_tools` on `PATH`, one-line usage hints for the built-ins, and what `tool_profile` chooses to say | config and PATH text |
| Project commands | up to 12 `make <target>` and `npm run <script>` names read from the workdir's Makefile and package.json | repository-controlled text (names only); trust it like `AGENTS.md` |
| Images | image parts from paths mentioned in the prompt and `-i` attachments | content sent to the model |

**None of the prompt text, project files or tool descriptions is a security
boundary.** They steer a probabilistic model. The model can ignore them, and a
fetched file, a README, an issue or a command output can tell it to do
something else. The fixed prompt tells the model that its rules win over
persona and project text; that is guidance the model may disregard. Likewise
the transcript is memory, not evidence: everything it prints is untrusted
text. The only boundaries are the OS account (or the container or VM you chose)
and, when enabled, the bash sandbox described above.

All of this leaves the machine: the request body (system prompt, transcript,
tool schema) is posted to the configured `api_base`. Point it at a host you
trust. The API key is sent to that provider for authentication and is not
written to the transcript or the prompt. Session files and command output
files are owner-only (`0600` in `0700` directories), so other accounts cannot
read them; backups and copies made with your account carry the same content.

## The web gateway (zaif web)

`zaif web --serve` runs a browser terminal gateway. It is another keyboard for
the same authority, not a constrained tool.

- **Where it listens.** Loopback by default: `--ip 127.0.0.1`, port 2010
  (`src/web/gateway.zig` `Options`, `src/main.zig`). Binding any other address
  only prints a warning (`src/web/cli.zig:runServe`); it does not stop you. The
  gateway speaks plain HTTP and does not terminate TLS. Put HTTPS/WSS in front
  of it ([docs/web.md](web.md), `packaging/`); without that the token and the
  terminal traffic are readable to anyone who can watch the path.
- **Who gets in.** A per-session token: `zaif web --session NAME --up` writes
  a 64-hex token to `<cache>/zaif/web/tokens/<session>.json` (0600 in a 0700
  directory, written atomically; `src/web/store.zig:writeSessionToken`);
  `--down` removes it. The page URL carries the token in the fragment; the
  page then sends it as the `token` query parameter to `/preflight` and
  `/ws/<session>`. The gateway looks the session's token up in `Gateway.check`
  and compares it in constant time (`src/web/auth.zig:tokenAccepted`). It never
  logs the token. Without a token the channel is off. Anyone holding the token
  can attach: tokens are per session, not per person.
- **Read-only** is the token's `read_only` flag (`--up --read-only`). A
  read-only browser receives a `{"read_only":true}` notice and can still see
  the terminal output; the gateway drops input frames before they reach the
  terminal (`src/web/gateway.zig:serveBrowser`, `protocol.isInput`). It is not
  a sandbox: it still exposes everything the terminal prints.
- **Origin.** On the WebSocket upgrade the `Origin` header, when present, must
  name the same host as the `Host` header (`src/web/auth.zig:originAllowed`,
  called from `Gateway.serveUpgrade`). A missing Origin is allowed, for
  non-browser clients. The page, its assets and `/sessions` are not secrets.
- **Connection limits.** A connection that has not finished its request
  headers within 10 seconds is dropped (`src/web/listener.zig` header
  deadline); `--max-connections N` caps simultaneously open browser terminals
  (`Gateway.check` refuses further preflights and upgrades with
  `too_many_connections`). These are denial-of-service guards, not
  authentication.
- **What it runs.** The default terminal command is `zaif --session NAME`
  (`--terminal-cmd` runs something else instead). It is a PTY as your user,
  shared by every browser on the session: one terminal per session, output
  broadcast to all of them, input shared, window size the smallest attached
  page. The program inside has the same bash authority as your shell.
  Read-only only means that this browser cannot type.

What the gateway does not protect against: a leaked token (the page URL in
terminal scrollback or browser history; the `/ws/...?token=...` query string in
a proxy access log), a local process or account that can reach the loopback
port and has the token, a program that prints a secret to the terminal (every
attached browser sees it, read-only included), and the browser itself. Keep
the loopback bind, prefer read-only tokens for watch-only pages, and put TLS
and access control in the reverse proxy.

## The attach socket

Every interactive REPL (`zaif` without `-p`) creates a Unix-domain socket for
its session while it runs: `<session dir>/attach.sock` (`attach.socket_name`).
When that path would exceed the OS limit it is
`<AI root>/attach/<16 hex>.sock` (`src/attach.zig:socketPath`). The socket is
0600 in the 0700 session directory, is removed when the REPL exits, and is
created only by a REPL: a one-shot `-p` run has none (`src/agent/repl.zig:runRepl`
calls `attach.Server.start`).

`zaif attach --session NAME` connects to it. An attached client sees the REPL's
stdout and stderr, and every line typed there joins the same input queue as
the REPL's own stdin: it runs as the next task in the same session. Ctrl+C asks
the running task to stop; Ctrl+D detaches. There is no token and no password:
the boundary is filesystem permission (the socket is owned by your user), so
any process running as you can attach — the same trust level as your terminal.
Attaching does not take the session lock: a second `zaif --session NAME` still
says the session is busy. It is not a network listener.

## Limits and where they are enforced

These are the settings in `config.json` (defaults in `src/config.zig`). The
enforcement column names the function that reads the value.

| Knob | Default | What it limits, and where it is enforced |
| --- | --- | --- |
| `max_turns` | `1000` | The task loop runs `while (ag.meta.turn < cfg.max_turns)` (`src/agent/task.zig:runTask`); at the limit it writes `max_turns reached` to `result.md` and exits 1. The transcript is intact, so the next task continues. |
| `max_cost_usd` | `0` (no limit) | Checked at the top of the loop, before the next request, against the session total and only when the price is known: `src/agent/task.zig:runTask`; prices in `src/meter.zig:costFor`. `--max-cost` and `/budget` change it. An unknown model reports cost `n/a`, so the budget never fires. |
| `bash_timeout_s` | `120` | Default per-command timeout. `runTask` passes it to `bash_tool.run`, whose watchdog SIGKILLs the child's process group. The tool call's own `timeout_s` (1..86400) overrides it for that call. |
| `hooks.timeout_s` | `10` | Per-hook timeout, clamped to 1..600 when the config is read (`src/config.zig:applyHooksObject`). `src/hooks.zig:runHook` passes it to `bash_tool.run`, whose watchdog kills the hook's process group; a timed-out `pre_bash` hook blocks the command. |
| `tool_output_max_chars` | `40000` | How much of the merged output goes back into the transcript: head and tail with a `...truncated...` note naming the full file (`src/bash_tool.zig:readBodyTrimmed`, `truncateMiddle`). The full output in `<session>/log/outputs/<N>.out` stays readable. |
| hook output | `2000` chars | `src/hooks.zig:bound` clips a blocking `pre_bash` hook's output and the appended `post_bash` output at a UTF-8 boundary, with a note saying how much was shown. |
| `sandbox` | `off` | `off`, `read-only` or `workspace`: the OS file-write and network boundary around the bash child (`src/sandbox.zig`, wired in `src/bash_tool.zig:run`). See [The bash sandbox](#the-bash-sandbox). |
| `sandbox_network` | `false` | Allow the sandboxed bash child to use the network at all; ignored when the sandbox is off. |
| `repeat_guard` | `5` | Stops a task after the same tool call with the same output in a row (`src/agent/task.zig:runTask`; `stableOutput` ignores the elapsed-time suffix). 0 turns both the note and the stop off. |
| `request_max_retries` | `4` | Retries for one request on 408/409/429/5xx and connection errors, sleeping 1 s, 2 s, 3 s... (`src/agent/task.zig:runTask`, `shouldRetryRequest`). A retry is not attempted once reply text has streamed. |
| `queue_timeout_s` | `900` | How long the `queue` provider waits for `<id>.reply.json` before returning a connection error (`src/queue.zig:call`). |
| `mcp_timeout_s` | `30` | Deadline for each MCP JSON-RPC request and handshake wait (`src/mcp.zig:Client.readLine`); on expiry the server's process group is killed. Config accepts 1..3600. |
| `context_window` | `0` | The assumed model window for the 85 % headroom warning and the `compact_at_window_fraction` trigger (`src/agent/compact.zig:contextWindow`; 0 guesses from the model name with `src/context.zig:windowFor`; an unknown model stays quiet). It is an estimate, never a hard block: a real "too long" refusal goes to `shrinkForContextOverflow`. |
| `compact_after_turns` | `3` | How many recent assistant turns stay intact when compaction runs (`src/agent/task.zig:runTask` calls `compactItems` with this number). |
| `compact_over_tokens` | `0` (never) | Compaction triggers once the last request used more than this many tokens (`src/agent/compact.zig:shouldCompact`). |
| `compact_at_window_fraction` | `0` (never) | Compaction triggers once the last request used more than this share of `context_window` (`src/agent/compact.zig:shouldCompact`). |

Compaction changes only the request view for that turn: old tool output is
elided in the copy sent to the provider (`compactItems`); `transcript.json`
keeps the full text. If the provider answers 400/413 with a context-length
message, the agent drops the oldest half of the conversation (keeping at least
two user messages), at most twice per run, and saves the previous transcript
under `state/trim-N.json` (`src/agent/compact.zig:shrinkForContextOverflow`,
`trimOldTurns`).

Other size knobs: `project_max_chars` (8000) bounds the AGENTS.md text
(`src/prompt.zig:loadProjectInstructions`); `persona_max_chars` (4000) and
`memory_max_chars` (4000) bound those blocks (`src/persona.zig:load`,
`src/memory.zig:loadIndex`); `image_max_pixels` (2500000) resizes a larger
image before it is attached (`src/agent/images.zig:resizeImage`); `report_changes`
and `life_log` switch the change report and the life log; `command_registry`
switches the registry recording and its prompt note (200 commands max, top 8
in the prompt); the MCP prompt note is capped at 1200 characters, 8 servers
and 12 tools per server (`src/mcp.zig:renderPromptNote`), and an MCP message
at 4 MiB (`max_message_bytes`).

### Limits are guardrails, not boundaries

None of these numbers reduces what bash can do. They are checked by the same
process that runs the bash tool, and `config.json` is a file the agent can
read and rewrite with bash. `max_cost_usd` is only as good as the price table:
an unpriced model is never cut off. `bash_timeout_s` kills the process group it
started, not anything that left it. `repeat_guard` stops an obvious loop, not a
determined one. The `sandbox` mode is not one of these in-process guardrails:
it is an OS-enforced bound on the bash child (see above), though it still is
not a substitute for a container or a VM. Use the OS account, a container or a
VM for isolation.

### What is not a security boundary

- **Prompt text** — the system prompt, persona, `instruction`, memory, skills,
  transcript, the `autocli`/`zcli` notes, the command registry note: they steer
  the model, they do not restrict it.
- **Project files** — `AGENTS.md`, `project_file`, project skills, Makefile
  targets and package.json script names: repository content, untrusted until
  read, and still only text.
- **Tool descriptions** — the fixed tool schema, the `extra_tools` list and the
  detected-command list: descriptions, not enforcement.
- **The environment filter** — hygiene against an accidental `env` dump; files
  and differently named variables are unaffected.
- **The limits and cost cap** — runaway guardrails, checked in-process and
  editable by the agent's own bash.
- **The workdir** — a starting directory, not a jail.
- **A read-only web token** — hides input, not output; it is not a sandbox.
- **The attach socket's 0600 mode** — protects against other accounts, not
  against another process running as you.
- **The instruction guard** — it reports a changed instruction source after the
  fact; it does not block or revert it, and a command can edit a file between
  two snapshots.
- **Hooks** — your own shell commands around the bash tool, with the same
  authority; a `pre_bash` hook can refuse a command but it cannot confine one,
  and the config that defines the hooks is a file the agent can edit.
- **MCP servers and their tool lists** — a server runs with bash's authority,
  and the names and descriptions it returns are untrusted prompt text; the
  timeout and size caps are guardrails, not a sandbox.

The boundary is the OS account (a container or VM for untrusted work), plus the
optional bash sandbox for direct writes and network (above). See
[docs/guide.md](guide.md#safety) for the short safety notes and
[docs/web.md](web.md#security) for the gateway's own notes.

## Capability boundaries: the instruction guard

Self-extension edits the files that shape the agent's own instructions. The
instruction guard notices when a task changes one of them and says so. It is a
detector, not a boundary: it runs after the command already did its work, and
it never blocks, asks or reverts.

Before a task starts (`src/guard.zig:take`) zaif records the path, size and
sha256 of the instruction sources a run would read:

- `config.json`, the shared one and the session's (including `instruction`);
- the active persona document: `persona_file`, `persona.md`, or the facet file;
- the `AGENTS.md` (`project_file`) candidate paths from the workdir up to the
  checkout root (`.git`) and the depth limit, existing or not, so one appearing
  during a run is noticed;
- every skill file in `skills_dir` and `project_skills_dir`;
- the memory index and note files in the memory directory; and
- the autocli adapters `~/.autocli/adapters/<site>/<command>.yaml`.

After each bash tool call and at the end of the task the snapshot is taken
again and diffed. A changed path is printed on stderr:

    [harness] instruction file changed during this run: <path> (skill, modified)

(the kind and change are in parentheses: `added` for a file that appeared,
`removed` for one that is gone, `modified` for changed content) and the
finished task's life log line carries
`instruction_changes: [<path>, ...]`. `<session>/state/guard.json` keeps the
snapshot's `protected` list and the run's `changes`;
`zaif guard [--session NAME] [--json]` prints them and the switch state.
`"guard_instructions": false` turns the snapshot, the warnings and the report
off.

What it is not: a file a bash command edits between two checks can be changed
back before the next snapshot, and paths outside the list (a new `PATH`
entry behind `extra_tools`, a zcli project marker, files the prompt does not
read) are not watched. The transcript and the command registry are not in the
snapshot: the harness itself rewrites the transcript every turn, and the
registry is a derived counter it updates after every bash call. The real
boundary remains the OS account, a container or a VM — run untrusted work
there.

## Checking a session: zaif capabilities

```sh
zaif capabilities [--session NAME] [--json]
```

It prints the effective summary of the session's stored config, read the way a
run would read it: the shared `<AI root>/config.json` first, then the
session's `config.json`. It does not take the session lock, runs no task, makes
no model call, creates nothing, and never prints a web token.

```text
capability summary for session "dev"
  workdir: /home/me/work/app
  model: deepseek-chat (provider openai-chat)
  tool: bash (bash -lc); sandbox: none; confirmation: none; authority: invoking user
  tool profile: auto -> minimal
  limits: max_turns 1000, max_cost_usd $0.00 (no limit), bash_timeout_s 120, tool_output_max_chars 40000
          repeat_guard 5, request_max_retries 4, queue_timeout_s 900
          context_window 0, compact_after_turns 3, compact_over_tokens 0, compact_at_window_fraction 0
  bash env: allow: (none)
            stripped suffixes: _KEY, _TOKEN, _SECRET, _PASSWORD, _PASSWD, _CREDENTIALS
            stripped from this process: OPENAI_API_KEY
  web: off
  attach socket: /home/me/.cache/zaif/ai/dev/attach.sock (not present)
  docs: docs/capabilities.md
```

When a sandbox is on there is one more line after the tool line:
`sandbox network: off; helper: sandbox-exec (found)`.

`--json` has `schema: 1` and these keys:

- `session`, `workdir`, `provider`, `model`;
- `tool` (`"bash"`), `sandbox` (`"none"` for `off`, else `"read-only"` or
  `"workspace"`), `sandbox_network` (bool), `sandbox_helper` (`"sandbox-exec"`
  or `"bwrap"`), `sandbox_helper_found` (whether that helper is on `PATH`
  right now), `confirmation` (always `"none"`), `authority` (`"invoking user"`);
- `tool_profile` (as configured) and `tool_profile_resolved` (`off`, `minimal`
  or `full` for this model);
- `limits`: `max_turns`, `max_cost_usd`, `bash_timeout_s`,
  `tool_output_max_chars`, `repeat_guard`, `request_max_retries`,
  `queue_timeout_s`, `context_window`, `compact_after_turns`,
  `compact_over_tokens`, `compact_at_window_fraction`;
- `bash_env_allow`, `bash_env_stripped_suffixes`, and `bash_env_stripped` (the
  names present in this process's environment the filter would drop — names,
  not values);
- `web`: `{"channel": "on" | "off", "read_only": bool}` — the first is the
  session's token file (the `web --up`/`--down` switch); it does not say whether
  a gateway is currently serving;
- `attach`: `{"socket": path, "present": bool}` — `present` is whether the
  socket path exists right now (only a running REPL serves it);
- `doc`: `"docs/capabilities.md"`.

`workdir` is the stored config workdir, else the directory you run the command
in (what a new session would get). The summary is the session's stored config:
the one-shot `--workdir`, `--model`, `--max-cost` and `--no-project` overrides
of an agent run are not applied. An invalid session name exits 2.

## Files and code

| Topic | Where |
| --- | --- |
| the single tool, environment, limits, prompt assembly | `src/agent.zig`, `src/bash_tool.zig` |
| hooks: user shell commands around the bash tool, their environment, timeout and output bound | `src/hooks.zig` |
| the bash sandbox: mode parsing, seatbelt profile, bwrap argv, prompt line | `src/sandbox.zig` |
| fixed prompt, project instructions, skills, notes | `src/prompt.zig`, `src/prompt.md` |
| the command registry and its prompt note | `src/registry.zig` |
| the stdio MCP bridge (`zaif mcp list/call`) and its prompt note | `src/mcp.zig`, `tools/ai-smoke/fake_mcp.py` |
| persona, facet, memory, transcript | `src/persona.zig`, `src/facet.zig`, `src/memory.zig`, `src/session.zig` |
| the web gateway | `src/web/gateway.zig`, `auth.zig`, `listener.zig`, `store.zig`, `cli.zig` |
| the attach socket | `src/attach.zig` |
| this summary and its CLI | `src/capabilities.zig` |
