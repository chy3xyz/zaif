# Architecture

This is the map of zaif's code: which file owns what, how a process is laid
out, how one task moves through it, and what must stay true. The user-facing
handbook is [guide.md](guide.md); the authority and limits model is
[capabilities.md](capabilities.md); the on-disk JSON contract is
[session-format.md](session-format.md). Read those for behaviour and this
file for structure.

One static Zig binary, one CLI process per invocation (plus the optional
`zaif web --serve` gateway), one model loop, one `bash` tool. At v0.8.0 the
source is about 22,000 lines of Zig across 48 files (32 under `src/`, 16
under `src/web/`).

## Module map

`src/main.zig` is the only executable root. `src/agent.zig` is the public
facade of the agent core; its implementation is the `src/agent/` directory.
The other root modules are used either from `main.zig`, from the agent core,
or from both. `src/web/` is a module of its own.

| File | Responsibility |
| --- | --- |
| `src/main.zig` | argv to `Args` (`parseArgs`), `--help`/`--version`, dispatch to the subcommand modules, then `agent.run` for one task or the REPL; the `zaif web` entry |
| `src/agent.zig` | the public facade of the agent core (`run`, `RunOpts`, `Config`, `Meta`, ...) and the agent test root; the code is in the `src/agent/` table below |
| `src/config.zig` | `Config` schema and defaults, shared/session JSON merge, range validation, serialisation |
| `src/session.zig` | on-disk `Paths`, `meta.json`, transcript version classification, session listing and totals |
| `src/provider.zig` | OpenAI chat-completions client, streaming, the `bash` tool spec, `Reply` |
| `src/anthropic.zig` | Anthropic Messages client; converts the same transcript items at request time |
| `src/sse.zig` | shared SSE line parsing, delta callbacks, tool-call accumulation, usage |
| `src/queue.zig` | the zero-token `queue` provider: request and reply files |
| `src/probe.zig` | bounded connect used by the HTTP clients so a blackholed address has a deadline |
| `src/meter.zig` | price table, token/cost accounting, the per-turn status line |
| `src/context.zig` | rough token estimate and context-window guess |
| `src/bash_tool.zig` | the one tool: spawn `bash -lc`, merged output file, per-command watchdog, bounded result text |
| `src/sandbox.zig` | optional Seatbelt (macOS) / bubblewrap (Linux) wrap and its prompt text |
| `src/hooks.zig` | `pre_bash` / `post_bash` hooks around each bash call |
| `src/interrupt.zig` | SIGINT bookkeeping; kills the running process group and leaves a safe resume point |
| `src/changes.zig` | before/after stat snapshot; the "Files changed" section of `result.md` |
| `src/prompt.zig` + `src/prompt.md` | fixed system-prompt text, tool hints, skills/project/zcli/MCP paragraphs |
| `src/persona.zig` | persona document path/load/block and `zaif persona` |
| `src/facet.zig` | named facets: `<root>/facets/<name>.md`, validation, `zaif facet list/init/use` |
| `src/memory.zig` | long-term memory index and note listing, `zaif memory` |
| `src/skills.zig` | the merged skills view and file checks, `zaif skills` |
| `src/zcli.zig` | zcli detection and the prompt note for a zcli project |
| `src/guard.zig` | instruction guard snapshots/diffs (`state/guard.json`) and `zaif guard` |
| `src/mcp.zig` | stdio JSON-RPC MCP client and `zaif mcp list` / `zaif mcp call` |
| `src/lifelog.zig` | `<root>/life.log` append/read and `zaif log` |
| `src/registry.zig` | `<root>/command-registry.json` record/read and `zaif commands` |
| `src/recall.zig` | `zaif recall` search over memory, transcript, life log, results, persona and skills |
| `src/capabilities.zig` | `zaif capabilities`: the effective summary of a session's limits and authority |
| `src/migrate.zig` | `zaif migrate`: old sessions to format 1, with backups |
| `src/export.zig` | `zaif export` / `zaif import`: validated tar.gz archives |
| `src/attach.zig` | per-REPL Unix-socket server and the `zaif attach` client relay |
| `src/host.zig` | pane-title command for a host pane (`ZAIF_PANE_ID`, `ZAIF_HOST_BIN`) and tmux (`TMUX_PANE`) |
| `src/web/mod.zig` | the web module root: public imports and the `comptime` test registration block |
| `src/web/cli.zig`, `serve.zig` | the `zaif web` actions and the gateway process, its state file and signal loop |
| `src/web/gateway.zig`, `listener.zig` | HTTP surface, WebSocket upgrade, session hub; accept thread, per-connection thread, header watchdog |
| `src/web/terminal.zig`, `pty.zig`, `bridge.zig`, `protocol.zig`, `utf8.zig`, `ws.zig`, `http.zig` | shared PTY per session, the child process, frame and protocol codecs |
| `src/web/auth.zig`, `store.zig`, `paths.zig` | token compare and Origin check, owner-only token/state files, cache paths |
| `src/web/assets.zig` + `assets/` | the embedded page, xterm.js, CSS and fit addon |

## Dependency direction

`main.zig` imports `agent.zig` for the run/REPL path, imports each subcommand
module directly (`skills`, `persona`, `migrate`, ...), and `web/cli.zig` for
`zaif web`. `src/agent.zig` is the facade of the agent core and re-exports the
handful of helpers main needs (`Config`, `Meta`, `listSessionInfos`, ...).
The code lives in `src/agent/`: `run.zig` leads to `task.zig` (one task) or
`repl.zig` (the interactive loop), and the rest are the pieces around them.

### The agent core (`src/agent/`)

| File | Responsibility |
| --- | --- |
| `src/agent/task.zig` | one task: the multi-turn loop (`runTask`) — model call, tool execution, meter note, save; retries and streaming |
| `src/agent/run.zig` | `run`: session setup and the headless / REPL dispatch |
| `src/agent/repl.zig` | the interactive REPL, its `/commands`, and config saves |
| `src/agent/ctx.zig` | `RunOpts`, `TaskResult`, `Agent`, `Ctx`: the in-memory state of a run |
| `src/agent/prompt.zig` | the persona/facet and memory blocks, `composeSystemPrompt` |
| `src/agent/transcript.zig` | transcript load, item construction, save and external adoption |
| `src/agent/result.zig` | `result.md`: answer, failure reason, meter line, changed files |
| `src/agent/images.zig` | prompt images: discovery, validation, resize, attach and strip |
| `src/agent/compact.zig` | context pressure: elide old output, trim turns, repeat guard, `contextWindow` |
| `src/agent/lifecycle.zig` | instruction-guard change reports and the life-log entry |
| `src/agent/output.zig` | stdout/stderr (also mirrored to an attached terminal) and the pane title |
| `src/agent/env.zig` | the bash tool environment and its secret filter |
| `src/agent/util.zig` | small shared helpers of the agent core |

Leaf helpers do not reach up: `config.zig`, `session.zig`, `context.zig`,
`meter.zig`, `interrupt.zig`, `changes.zig`, `sandbox.zig`, `host.zig` and
`probe.zig` import only `std` (plus `session.zig` -> `config.zig`). The
modules that know about the transcript, the loop, or the CLI sit above them.
Do not read the imports as a strict DAG: there are a few domain cycles
(`persona.zig` <-> `facet.zig`, `prompt.zig` -> `bash_tool.zig` ->
`sandbox.zig`), and `capabilities.zig` imports `web/paths.zig` and
`web/store.zig` to report whether a web token exists.

The web tree is otherwise isolated: `src/web/*.zig` imports only `std` and
sibling web files, never `agent.zig` or another root module. `build.zig`
gives it its own module and test root (`src/web/mod.zig`). Keep it that way:
a gateway change should not need the agent loop, and the gateway reaches an
agent only by starting the `zaif` binary in a PTY.

There are three test roots, all declared in `build.zig`: `src/agent.zig`
(its final `test { _ = @import(...); }` block pulls in every agent-core
module), `src/web/mod.zig` (the same pattern for web modules) and
`src/main.zig` (the `parseArgs` tests). A test block in a module that is not
reached from one of those roots is never compiled or run.

## Processes and threads

A normal invocation is one OS process. `main()` initialises one
`std.Io.Threaded` with the c allocator, then passes `threaded.io()` down as
`Io` (files, sockets, timers and sleeps all go through it). There is no
global event loop and no daemon. Unit tests instead use
`std.Io.Threaded.global_single_threaded.io()` because they are not inside
`main()`.

- **One task (`zaif -p`).** The main thread runs `runTask`. `bash_tool.run`
  spawns one watchdog thread per bash command (it sleeps, then SIGKILLs the
  child's process group on timeout); the thread is joined before the call
  returns. Provider requests use the shared `std.Io.Threaded` HTTP client
  and the bounded connect probe. There is otherwise no concurrency in this
  path.
- **The REPL (`zaif`).** The main thread runs `runRepl`: read a line, run a
  task, repeat. `attach.Server.start` adds an accept thread, a stdin pump
  and one reader thread per attaching client; they feed one line queue under
  a mutex. Output is fanned out from the REPL thread only. Ctrl+C asks the
  current task to stop; Ctrl+D detaches. The session lock stays with the
  REPL for its whole life, and `zaif attach` never takes it.
- **The web gateway (`zaif web --serve`).** This is its own long-running
  process. `web/listener.zig` has one accept thread, a watchdog thread and
  one thread per connection; a WebSocket connection stays on its own thread.
  `web/terminal.zig` has one reader thread per live terminal; the first
  browser starts the PTY (by default a new `zaif --session NAME` process),
  later browsers join the same terminal, and the child stops when the last
  browser leaves. Locks are taken in the order hub -> terminal ->
  PTY/subscriber write; a terminal is only torn down by the thread that
  removes it from the hub while holding the hub lock, and a subscriber
  stream has one writer at a time (`write_mutex`). `web/pty.zig` allocates
  nothing after `forkpty`: the path, argv and environment are built in the
  parent and `execve`d in the child. The gateway and the agent processes
  share no memory; they meet only in token/state files and the PTY.
- **Across processes.** `state/session.lock` (flock, exclusive, tried once) is
  the only session ownership claim: a second agent on the same session
  refuses to run. The REPL's attach socket relays input/output to that one
  owner. The gateway reads tokens from `<web dir>/tokens/<session>.json`.

## One task, end to end

1. **Parse and open.** `parseArgs` fills `Args`; the default path calls
   `agent.run`. It resolves the session `Paths` (the name is validated before
   it becomes a path), creates the directories owner-only, takes the
   exclusive `state/session.lock`, and loads `config.json` twice:
   `<root>/config.json` and then the session's (`loadSessionConfig`).
   Overrides (`--model`, `--workdir`, `--max-cost`, `--facet`), workdir and
   API key are applied here. `environ` is inherited with secret-looking
   variables removed unless `bash_env_allow` names them.
2. **Load the conversation.** `Agent` and its `ta` arena are created;
   `state/meta.json` and `transcript.json` are loaded, the prompt is appended
   as a user item (with `-i` images attached), and a first run writes the
   session config. `Ctx` holds `Config`, `Agent`, the prompt and the
   environment for the rest of the process.
3. **Prompt.** `composeSystemPrompt` puts together the lead from
   `prompt.renderPrompt` (rules, workdir, transcript path, tools note,
   sandbox line), the persona or facet block, the memory index block, and
   the project-instructions tail. Notes for skills, the command registry,
   zcli, autocli and MCP are built once per run into the cached prefix.
4. **Request.** In `runTask`'s loop, `adoptEditedTranscript` first adopts an
   external `transcript.json` edit (sha compare against `meta.transcript_sha`),
   then `saveTranscript` writes the current items. A provider is called —
   `provider.callStream` (OpenAI-compatible), `anthropic.callStream`, or
   `queue.call` — with the transcript (or a compacted view in a short-lived
   `compact_arena` when `shouldCompact` says so). The reply arrives in its
   own arena; its text and tool calls are copied into `ta` and the assistant
   item is appended. Token/cost counters and `meta.turn` advance.
5. **Tool.** For each `bash` call the JSON arguments are parsed, `pre_bash`
   hooks may block it, and `bash_tool.run` writes `$ command` and the merged
   stdout/stderr to `<session>/log/outputs/<seq>.out`, spawns `bash -lc`
   (wrapped by `sandbox.zig` when enabled) under the watchdog, and returns a
   bounded result. `post_bash` output is appended; the command is counted in
   `command-registry.json`; the guard compares its instruction snapshot; the
   repeat guard appends its note. The result becomes a `role: tool` item in
   `ta`. The meter status line is queued as a note and flushed as a user
   item; then `saveTranscript` and `saveMeta` persist the turn.
6. **Finish.** When the model answers without a tool call, `writeResult`
   writes `<session>/log/result.md` (answer, "Files changed" summary and
   meter line) and the answer is printed. `recordLifeLog` then appends one
   JSON line to `<root>/life.log` with the task's outcome and its
   turn/token/cost delta. Failure exits (`failed`, `max_turns`) write
   `result.md` too and still reach the life log.
7. **REPL.** The same `runTask` is called per input line. `/model`, `/facet`,
   `/status`, `/tokens`, `/tools`, `/compact` and `/budget` change the live
   `Ctx` (and persist config where needed); each task still saves transcript,
   result and life log as above.

## State layout and ownership

`session.resolveBase` uses `$ZAIF_AI_DIR`, else `<cache>/zaif/ai` where
`<cache>` is `$ZAIF_CACHE_DIR`, else `$XDG_CACHE_HOME/zaif`, else
`~/.cache/zaif`. The layout is the contract in
[session-format.md](session-format.md); this is the ownership view:

| Path | Written by | Contents |
| --- | --- | --- |
| `<root>/config.json` | `config.zig` | shared settings inherited by sessions |
| `<root>/life.log` | `lifelog.zig` | one JSON line per finished task, appended under a file lock |
| `<root>/command-registry.json` | `registry.zig` | command success counts, shared by all sessions |
| `<root>/facets/<name>.md`, `<root>/memory/` | user / agent | shared persona facets and the facet memory store |
| `<session>/config.json` | `config.zig` | this session's settings (overrides the shared file) |
| `<session>/transcript.json` | `saveTranscript` | format 1: `{version, items}` — the source of truth |
| `<session>/state/meta.json` | `session.zig` | counters, `transcript_sha`, `saved_len`, model, format 1 |
| `<session>/state/transcript.last_good.json` | `saveTranscript` | last copy without a pending external edit |
| `<session>/state/trim-<N>.json` | `agent/compact.zig` | pre-trim snapshot before a context-overflow trim |
| `<session>/state/guard.json` | `guard.zig` | last instruction-guard baseline and changes |
| `<session>/state/session.lock` | `agent.run` | flock: one agent per session |
| `<session>/attach.sock` | `attach.zig` | runtime only; REPL's Unix socket (0600) |
| `<session>/log/result.md` | `writeResult` / `writeFailureResult` | last task's result, changed files, meter line |
| `<session>/log/outputs/<seq>.out` | `bash_tool.zig` | one merged output file per bash call |
| `<session>/log/hooks/<seq>/` | `hooks.zig` | hook output for that bash call |
| `<session>/persona.md`, `<session>/memory/index.md` | user / agent | persona document and memory index (plus note files) |
| `<web dir>/tokens/<session>.json` and `gateway.state`, `live-<port>.state` | `web/store.zig`, `web/serve.zig` | web channel token (0600 in 0700), gateway address/pid, live browser counts |

The web directory is `<cache>/zaif/web/` by default (`web/paths.zig`). All
files under the AI root are created 0600 and directories 0700.

### Allocators and arenas

`main` passes `std.heap.c_allocator` as `alloc`. Functions take an allocator
and free what they allocate with `defer` unless they hand ownership back
(read the module's comment: `bash_tool.RunResult.text` is freed by the
caller, `provider.Reply` instead owns an arena and is released with
`reply.deinit()`).

The transcript is deliberately different. `Agent.ta`, a
`*std.heap.ArenaAllocator` created once in `agent.run`, owns every
`std.json.Value` in `ag.items` — loaded and appended alike — for the life of
the process (a whole REPL, across tasks). Items are never freed individually,
so the arena grows with the transcript; that is accepted because the
transcript is loaded whole anyway. Everything that goes into `ag.items` is
duplicated into `ta` first (reply text, bash output, tool-call arguments).

Everything else is short lived so the never-freed arena does not grow with
temporaries:

- the provider **reply arena** is created by `parseReply` and freed by
  `Reply.deinit()` after the reply has been copied into `ta`;
- the **`compact_arena`** in `runTask`'s request loop holds one compacted
  request view for one attempt, then is freed;
- the **`sandbox_arena`** in `bash_tool.run` holds the sandbox argv and
  canonical paths for one bash command;
- `writeResult`, `recordLifeLog`, `finishGuardTask` and the config/JSON
  serialisers each create their own local arena and free it on return.

`Ctx` borrows `&Config` and `&Agent`; `Agent` borrows `ta`; the strings they
point at live as long as the process does. Sending data to another thread
means duplicating it first (the web hub does this for subscriber payloads);
the receiver frees with the allocator that allocated it.

## Invariants

- **One writer per session.** `state/session.lock` is taken exclusively for
  the whole process; a busy lock is a refusal, not a retry. `attach` only
  talks to the current owner over the socket and never takes the lock.
- **Every save is a resumable conversation.** The loop only interrupts between
  turns (or after killing the command group), and `saveTranscript` writes a
  temp file then renames it, so `transcript.json` is always complete JSON.
  `meta.transcript_sha` is the sha of exactly what was written; `saved_len`
  is the item count at that point. An external edit is adopted (disk items ++
  the unsaved tail) and counted, never quietly overwritten. `last_good` is
  only updated when no edit is pending.
- **The format is versioned and forward-closed.** Writers always write
  `version: 1`; readers accept older forms and refuse a newer one without
  rewriting it. Only `zaif migrate` upgrades files (and leaves backups).
  Adding an optional field does not bump the version; see
  [session-format.md](session-format.md).
- **Validate at the boundary.** Session names (`session.validSessionName`),
  facet names, file paths from archives, web tokens and client bytes, tool
  arguments and config values are untrusted: bounds check, cast with
  `std.math.cast`, and never `@panic`/`unreachable` on them. `config.zig`
  validates every numeric field by name; its unit test walks all numeric
  `Config` fields at comptime and fails if one has no row in the validation
  tables.
- **Errors that write user data propagate.** Transcript, config, meta and
  token writes return their errors. Cleanup paths may ignore an error only
  with a comment saying why. Never swallow an allocation failure silently.
- **Secrets stay owner-only and out of logs.** Everything under the AI root
  is 0600 in 0700 directories; web tokens are 0600 in 0700
  (`web/store.zig`). Do not log tokens, API keys or file contents that may
  hold them. Secret-looking env names are stripped from the bash environment
  unless `bash_env_allow` names them.
- **Detectors are not boundaries.** The instruction guard only reports; the
  optional bash sandbox only bounds the bash child's direct writes and
  network; the MCP bridge is not a sandbox. The authority model is
  [capabilities.md](capabilities.md) — do not claim more in docs.
- **Thread rules.** Web lock order is hub -> terminal -> PTY/subscriber
  write; a terminal is removed only by its owning thread under the hub lock;
  a stream has one writer at a time (`write_mutex`); no allocation after
  `forkpty`. The listener drops a connection whose headers miss the 10 s
  deadline and honours `--max-connections`.

## Where to add code

### A new subcommand

1. Write `src/<name>.zig`: an `Options` struct and a
   `pub fn run(alloc, io, opts) !u8` that returns the exit code, like
   `lifelog.zig` or `registry.zig`. Use `session.resolvePaths` /
   `config.loadSessionConfig` for the session, print to stdout/stderr, and
   put `test` blocks at the end of the file.
2. Wire the CLI in `src/main.zig`: add flag fields to `Args`, parse them in
   `parseArgs`, dispatch in `main()` (`std.process.exit(code)` on the
   subcommand paths), add the text to `printHelp`, and add a parse test at
   the bottom. `main.zig` is the only entry point.
3. Register the tests: add `_ = @import("<name>.zig");` to the `test { ... }`
   block at the end of `src/agent.zig` (the agent test root). Web-only modules
   go into the `comptime` block in `src/web/mod.zig`. A truly stand-alone
   module needs its own `b.addTest` module in `build.zig`.
4. Document it where the user will look: the command reference (and config
   table if relevant) in [guide.md](guide.md), [capabilities.md](capabilities.md)
   if it changes authority or limits, this module map, and a case in
   `tools/ai-smoke/run.py` (add it to `CASES` and the list at the top).

### A new module

Put it in `src/<name>.zig` (or `src/web/<name>.zig`); for agent-core code add a
module under `src/agent/` and re-export what `src/agent.zig` should expose.
Import it from the agent core (or the web file that owns it), add its test
import to the matching test block, and add a row above. The direction to keep is: leaf
utilities import only `std` (and config/session), the agent hub imports them,
`main.zig` imports the hub; web does not import the agent. Do not grow
`parseArgs`/`main` with the body of a subcommand — the body belongs in its
module.

### A new config option

Add the field with its default and doc comment to `Config` (the JSON parser
and serialiser are driven by `@typeInfo`, so no table change is needed for
them), and add a row to the matching table in `docs/guide.md`. For an int or
float scalar, add its name and inclusive bounds to `int_rules` or
`float_ranges` in `src/config.zig` — the comptime coverage test fails
otherwise. A nested struct needs its own parser and serialiser arms (see
`hooks` and `mcp_servers`).

### A new web message or route

`src/web/protocol.zig` defines the JSON messages the page may send,
`gateway.zig` the HTTP routes; both are exercised by tests in those files
and the `web` smoke case. A route that opens a socket should go through
`listener.zig` rather than a second listener.

## Related documents

- [guide.md](guide.md) — commands, config reference, providers, testing
- [capabilities.md](capabilities.md) — what the agent may do and where each limit is enforced
- [session-format.md](session-format.md) — the versioned on-disk JSON contract
- [web.md](web.md) — the browser terminal
- [vision.md](vision.md) — why the pieces exist and where they are going
