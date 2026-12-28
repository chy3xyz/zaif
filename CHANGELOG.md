# Changelog

All notable changes to zaif, newest first. Each heading links to the tagged
release on GitHub. Release tags keep the leading `v`; `zaif --version` prints
the same version without it.

## [v0.9.0](https://github.com/chy3xyz/zaif/releases/tag/v0.9.0) — 2026-12-28

### Added

- **Anthropic prompt caching.** `prompt_caching` (default `true`) sets
  `cache_control` breakpoints on the system block, the bash tool definition
  and the last transcript block for the Anthropic Messages API. Gateways
  that do not support `cache_control` can set `"prompt_caching": false`.
- **Cross-platform edit hints.** Tool guidance covers BSD vs GNU `sed`
  differences for multi-file edits, and bash guidance states that commands
  already run in the session workdir.

### Changed

- **Cache-stable system prompt prefix.** Session-specific paths
  (`{workdir}`, `{transcript_path}` and the memory directory line) no longer
  appear in the system prompt; bash exposes them to commands as
  `ZAIF_TRANSCRIPT` and `ZAIF_MEMORY_DIR` instead. The tool registry prompt
  drops `ok / uses` boilerplate and bash results end with `[exit N]`.
  In HarnessLedger A/B testing on a local Qwen model this cut effective cost
  (uncached + 0.1 x cached + output) by 20.1% at unchanged pass rate.
- **Meter line moved to stderr.** Per-turn telemetry is written to stderr
  (and still shown in host pane titles) instead of being injected into the
  model transcript as a user message. In HarnessLedger A/B testing this
  saved about 22% tokens per passed task (36 runs per arm, 100% pass).
- **macOS BSD `sed` word-boundary feedback.** When a bash command combines
  `sed` with `\b` on macOS, the tool result appends a short `[hint]` noting
  that BSD `sed` does not treat `\b` as a word boundary and suggesting
  Python or plain text replacement. In HarnessLedger T3 A/B this reduced
  bash calls by 13.4% and effective cost by 24.9% at unchanged pass rate.

### Fixed

- **UTF-8-safe bash output truncation.** Middle truncation of large command
  output (both the whole-file and the windowed read paths) now aligns its
  head and tail cuts to UTF-8 codepoint boundaries instead of raw byte
  offsets, so truncated CJK or other multi-byte output no longer puts
  invalid UTF-8 into the tool result and request JSON. ASCII cuts and
  marker strings are unchanged.

### Internal

- Split `src/agent.zig` into `src/agent/`, table-drive CLI dispatch and
  numeric config validation, share small helpers in `src/util.zig`, and
  split the ai-smoke runner into a harness and case modules.
- Pin GitHub Actions, add syntax and ReleaseSafe checks to CI, add a landing
  README, comparison and architecture docs, and publish a Pages site.

## [v0.8.0](https://github.com/chy3xyz/zaif/releases/tag/v0.8.0) — 2026-12-18

### Added

- **Bash sandbox.** `sandbox` in `config.json` is `"off"` (the default),
  `"workspace"` or `"read-only"`, and `sandbox_network` defaults to false.
  macOS runs the shell under `sandbox-exec` (Seatbelt), Linux under `bwrap`;
  `workspace` allows writes only to the workdir, `/tmp` and
  `<session>/log/outputs`. A missing helper or an invalid mode refuses the
  bash call instead of running it unsandboxed. The prompt carries one line and
  `zaif capabilities` reports the mode and the helper.
- **Hooks.** `hooks.pre_bash` and `hooks.post_bash` (plus `timeout_s`) run user
  shell commands around each bash tool call with `ZAIF_HOOK`, `ZAIF_COMMAND`,
  `ZAIF_WORKDIR` and `ZAIF_SESSION`; `post_bash` also sees `ZAIF_EXIT` and
  `ZAIF_ELAPSED_MS`. A non-zero `pre_bash` blocks the command and becomes the
  tool result; hook output is clipped to 2000 characters.
- **MCP bridge.** `mcp_servers` (name, command, args, env) and `mcp_timeout_s`
  add stdio Model Context Protocol servers without a second tool:
  `zaif mcp list [--json]` shows `tools/list`, `zaif mcp call SERVER TOOL
  --args '<JSON>'` runs `tools/call`; the prompt carries a bounded note naming
  the tools.
- `install.sh`, a POSIX `sh` installer. It detects the host target
  (`aarch64-macos`, `x86_64-macos`, `x86_64-linux-musl`,
  `aarch64-linux-musl`), resolves the latest release tag by following the
  `releases/latest` redirect (or takes `--version TAG`), downloads the archive
  and its `.sha256`, verifies the checksum and installs the binary to
  `~/.local/bin` or `--dir DIR`. `--dry-run` and `--print-target` need no
  network.
- `CHANGELOG.md` — this file.
- `packaging/homebrew/zaif.rb`, a Homebrew formula template that wraps the
  prebuilt archives, and GitHub issue templates for bug reports and feature
  requests.
## [v0.7.0](https://github.com/chy3xyz/zaif/releases/tag/v0.7.0) — 2026-12-18

### Added

- **Recall.** `zaif recall QUERY [--json] [--limit N] [--session NAME]`
  searches the memory index and notes (the shared store for a facet session),
  `transcript.json`, `life.log`, `log/result.md` and the skills files line by
  line. Terms are case-insensitive substrings that must all match on one line;
  hits are ranked snippets with `path:line` and a score
  (`occurrences * 1000 + recency`), and the Memory index prompt block names
  the command.
- **Instruction guard.** `guard_instructions` (default on) snapshots the
  files that shape the prompt (persona or facet, `AGENTS.md`, skills, memory
  index and notes, `config.json`, autocli adapters) before a task, then
  reports a changed path on stderr after each bash call and at the end of the
  task. The change is recorded as `instruction_changes` in the life log and in
  `<session>/state/guard.json`; `zaif guard [--json] [--session NAME]` shows
  the summary. It detects after the fact: it does not block or revert.
- **Provider request options.** `temperature`, `max_tokens` and
  `extra_headers` in the session config reach both the OpenAI chat and the
  Anthropic Messages request bodies. A header with a default's name replaces
  it; malformed header lines are dropped. Anthropic keeps its 16000 default
  unless `max_tokens` is set.
- **Tool priming.** One-line usage hints for installed built-ins (`rg`,
  `fd`, `jq`, `git`, `python3`, `curl`) and up to 12 `make` targets /
  `package.json` scripts from the workdir enter the prompt. Both are built
  once per run, so they stay in the cached prefix.
- **tmux pane titles.** With `TMUX` and `TMUX_PANE` set (and no
  `ZAIF_PANE_ID`) zaif runs `tmux select-pane -t $TMUX_PANE -T <title>`; the
  host pane `action rename-pane` path is unchanged. A missing host binary is
  ignored.
- **A phone key bar in `zaif web`**: Esc, Tab, sticky Ctrl and the four
  arrows above the soft keyboard, shown on coarse pointers and narrow windows.

### Changed

- macOS release archives are cross-compiled on `ubuntu-latest` along with the
  Linux ones (Zig carries the macOS libc stubs).
- Unset optional config fields serialize as JSON `null` instead of `""`.

## [v0.6.0](https://github.com/chy3xyz/zaif/releases/tag/v0.6.0) — 2026-12-18

### Added

- **Command registry.** After each bash tool call the command words that
  succeeded are counted in `<AI root>/command-registry.json` (`ok` and
  `uses`); shell builtins and navigation commands are left out. The prompt
  names the top eight commands that paid off before, and
  `zaif commands [--json]` prints the registry. `command_registry: false`
  turns both off.
- **Facet switching per run and in the REPL.** `--facet NAME` applies a facet
  to one run without saving it; `/facet [NAME]` in the REPL prints the
  current facet or switches and persists the choice, rebuilding the prompt
  (persona block and shared memory store) for the next turn.
- **Session archives.** `zaif export [--session NAME] [--all] [-o FILE]`
  writes a tar.gz with a manifest; `zaif import FILE [--session NAME]
  [--force]` validates paths, names and the manifest, stages owner-only files
  in a temporary tree, and restores them. Runtime files (locks, sockets,
  transcript snapshots, trim and migration backups, `*.tmp`) are left out.
- **A scenario suite** (`tools/scenarios/run.py`) with six short stories
  chaining the 1.0 features: first day, facets over one memory store,
  migrating an old session, attach, capabilities and the prompt surface.

## [v0.5.0](https://github.com/chy3xyz/zaif/releases/tag/v0.5.0) — 2026-12-17

### Added

- **Session format 1.** `transcript.json` and `state/meta.json` carry an
  integer `version`; readers accept the older forms and refuse a newer
  version. The layout and compatibility rules are in
  `docs/session-format.md`.
- **`zaif migrate [--session NAME] [--dry-run] [--check]`** upgrades older
  sessions to format 1, with a `state/pre-migrate-*.bak` backup for every
  changed file, a recomputed transcript sha, and `--check` exiting 1 when a
  session needs migration.
- **Prebuilt release archives.** A `v*` tag builds ReleaseSafe tarballs for
  `aarch64-macos`, `x86_64-macos`, `x86_64-linux-musl` and
  `aarch64-linux-musl` with a per-archive `.sha256` and a combined
  `SHA256SUMS`; `tools/release.sh` and `make dist` build the same archive
  locally, and `workflow_dispatch` rebuilds an existing tag.
- **`zaif capabilities [--session NAME] [--json]`** and
  `docs/capabilities.md`: one statement of the bash tool's authority, what
  enters the prompt and how far to trust it, the web and attach channels, and
  every limit with the function that enforces it.

### Changed

- The reported version comes from `src/VERSION`; `-Dversion` overrides it for
  an archive build.

## [v0.4.0](https://github.com/chy3xyz/zaif/releases/tag/v0.4.0) — 2026-12-17

### Added

- **Persona facets.** `<AI root>/facets/<name>.md` holds a named voice; the
  session config's `facet` replaces `persona.md` / `persona_file` as the
  `## Persona` block and shares `<AI root>/memory` across facets.
  `zaif facet list [--json]`, `zaif facet init NAME` and
  `zaif facet use NAME --session NAME` create and select them; `facets_dir`
  moves the directory.
- **`zaif attach --session NAME`** connects a second terminal to a running
  REPL over an owner-only Unix socket: both terminals see the output, a line
  typed there joins the input queue, Ctrl+C interrupts the task and Ctrl+D
  detaches. The session lock stays with the REPL.
- **zcli bridge.** With `zcli` on `PATH` the prompt points at its guide,
  command tree, structural commands and `zig build test`, with project
  wording inside a zcli project.

## [v0.3.3](https://github.com/chy3xyz/zaif/releases/tag/v0.3.3) — 2026-12-17

### Added

- **Life log.** `<AI root>/life.log` gets one JSON line per finished task
  (time, session, workdir, outcome, task, per-task token/cost delta, model);
  `zaif log [--json] [--limit N] [--session NAME]` reads it and
  `life_log: false` stops recording.

### Fixed

- The read-only web gateway test no longer hangs on a coalesced WebSocket
  frame.

## [v0.3.2](https://github.com/chy3xyz/zaif/releases/tag/v0.3.2) — 2026-12-17

### Added

- **Memory index.** `memory/index.md` in the session directory is the
  long-term index the agent curates; it becomes a `## Memory index` prompt
  block and the note files beside it are read on demand.
  `zaif memory [--json] [--init] [--session NAME]` shows it; `memory_dir`
  and `memory_max_chars` tune it.

## [v0.3.1](https://github.com/chy3xyz/zaif/releases/tag/v0.3.1) — 2026-12-17

### Added

- **Persona file.** `persona.md` in the session directory (or
  `persona_file` for one shared document) is read into the system prompt as
  a `## Persona` block and clipped at `persona_max_chars`.
  `zaif persona [--json] [--init] [--session NAME]` shows or creates it.

### Fixed

- `zaif persona --init` keeps the session directory owner-only.

## [v0.3.0](https://github.com/chy3xyz/zaif/releases/tag/v0.3.0) — 2026-12-15

### Added

- **Bounded connect.** Resolved addresses are tried with non-blocking connects
  under one deadline, and the request opens on the address that answered;
  SNI and the certificate name stay on the real host name.
- **Queue provider.** `"provider": "queue"` sends no API request: the turn is
  written to `api_base` as `<id>.request.json` and answered by
  `<id>.reply.json` (an ordinary OpenAI chat-completions body). No API key,
  zero tokens; `tools/queue/zaif-queue.py` is the answering-side helper.
- **Layered skills.** `skills_dir` and the opt-in `project_skills_dir` hold
  `*.md` files whose path and first line enter the prompt;
  `zaif skills [--json] [--check] [--session NAME]` lists and checks them.
- **Pricing for unknown models.** `prices_usd_per_mtok` (USD per million
  input, cached input and output tokens) prices models the built-in table does
  not know; a zero input price still means unknown, not free.
- **`compact_at_window_fraction`** triggers compaction at a share of the
  context window.
- **autocli notes.** When autocli is on `PATH` the prompt teaches its
  commands and lists up to 20 adapters the agent already wrote.
- **One browser terminal per session.** `zaif web` shares one terminal
  between browsers: a later browser gets the recent 64 KiB of output and then
  follows along, input is shared, the smallest window wins, and the program
  stops when the last browser leaves.
- **A REPL for a session that has never run.** Bare `zaif` starts empty, writes
  nothing until the first line, and leaves no transcript behind on quit.
- **A testable CLI parser**, with `src/main.zig` as the third test root, and a
  macOS runner for the gate.

### Fixed

- `O_NONBLOCK` uses the platform's value (0x800 on Linux, 0x4 on macOS), so
  the connect deadline applies on both.
- The probe builds its socket address for the host's sockaddr layout, which
  repairs the Linux build.
- The queue unit test uses a threaded `std.Io` instance instead of the
  single-threaded global one, which hung on macOS.
- The smoke runner gives each case a deadline instead of holding the CI
  runner; CI job timeouts were raised to let the macOS suite finish.

## [v0.2.0](https://github.com/chy3xyz/zaif/releases/tag/v0.2.0) — 2026-12-11

### Added

- **`zaif web` browser terminal.** `--serve`, `--stop`, `--status`,
  `--up`, `--down` and `--read-only`; an embedded xterm.js page, a
  WebSocket that carries a real PTY, per-session tokens, an Origin check, a
  header deadline and a connection cap. `docs/web.md`, plus nginx, systemd and
  launchd templates under `packaging/`, describe and deploy it.
- **Host pane titles.** With `ZAIF_PANE_ID` and `ZAIF_HOST_BIN` set, the meter
  title is passed to `$ZAIF_HOST_BIN action rename-pane <title> --pane-id
  $ZAIF_PANE_ID`.

### Changed

- Only `ZAIF_*` environment variables are read; the pre-rename fallback
  names are gone. Point `ZAIF_AI_DIR` at an old session directory to reach it.

### Fixed

- The token directory is tightened by path, not through an open handle (Linux
  `O_PATH` handles cannot be `fchmod`'d).
- `zaif web --status` no longer prints a freed bind address, and the PTY
  child gets a NULL-terminated argv.

## [v0.1.0](https://github.com/chy3xyz/zaif/releases/tag/v0.1.0) — 2026-12-11

### Added

- The first tagged zaif: one Zig binary for macOS and Linux, a REPL and
  one-shot `-p` mode, one `bash -lc` tool, an editable transcript, streaming
  SSE, a per-turn meter, budgets, compaction, the loop guard and images.
- OpenAI-compatible chat and Anthropic Messages providers, sessions with
  `--session`, `--list`, `--stats` and `--rm`, shared config inheritance,
  project `AGENTS.md` lookup, a per-session `instruction`, and `--no-project`.
- `extra_tools`, `tool_profile`, the `zedit` prototype and the offline smoke
  suite.
