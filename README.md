# zaif

[![release](https://img.shields.io/github/v/release/chy3xyz/zaif)](https://github.com/chy3xyz/zaif/releases)

A terminal-native personal agent with a persistent persona and a
self-extending CLI. Release notes are in [CHANGELOG.md](CHANGELOG.md).

zaif lives where you already work: a shell, an SSH session, a pane in a
terminal multiplexer, or its own browser terminal. It is a
person agent, not a chat box: one bash tool, a transcript it maintains itself,
a memory that survives sessions, and a command surface that can grow while you
use it.

- **Terminal-native.** One Zig binary, no runtime. macOS and Linux, local or
  over SSH; works inside a pane and from a phone browser through `zaif web`.
  The terminal is the UI, not a fallback.
- **FreeHand-style loop.** One tool (`bash -lc` in the workdir), an editable
  transcript, streaming SSE, a per-turn meter (context, tokens, cost), budgets,
  and sessions you can stop and continue. OpenAI-compatible and Anthropic
  providers.
- **Digital life and persona memory.** A session is a continuous identity, not
  a chat log: the transcript, `meta.json`, `result.md` and the project's
  `AGENTS.md` are memory files the model can read and curate. A persona
  instruction can be set per session; named persona facets keep distinct
  voices while sharing one memory store, switchable with `--facet NAME` per
  run or `/facet NAME` in the REPL.
- **Self-extending CLI.** `extra_tools` advertises commands already on
  `PATH`; autocli adapters and zcli projects reach the prompt when their
  tools are installed; the `zedit` prototype shows a small command the agent
  can keep using; a command registry remembers which commands paid off and
  names them in the next prompt; stdio MCP servers go in `mcp_servers` and are
  called through `zaif mcp list` / `zaif mcp call`, still with one bash tool;
  the roadmap is an agent that grows its own command surface instead of
  waiting for a release.

## Status

zaif is at 0.7.0. The 1.0 scope is shipped: the agent loop, the versioned
session format and migration, the persona file and facets, the shared memory
index and life log, the self-extending CLI, a browser terminal, CLI attach,
capability reporting and release archives. `docs/capabilities.md` says what
the agent may do.

| Pillar | Now | Next |
| --- | --- | --- |
| Terminal | one static binary, REPL + one-shot, SSH-friendly, attach from a second terminal, pane titles in zeg and tmux, a phone key bar in `zaif web` | more host integrations, richer mobile editing |
| FreeHand loop | bash tool, transcript, streaming, meter, budgets, compaction, loop guard, images, optional OS bash sandbox (`sandbox: workspace` / `read-only`), `temperature`/`max_tokens`/`extra_headers`, usage hints and project commands in the prompt, hooks around the bash tool | more provider types, richer priming |
| Persona memory | transcript + `meta.json` + `result.md` + `AGENTS.md` + per-session `persona.md`, named facets on one shared memory store, `--facet NAME` per run and REPL `/facet`, `memory/index.md`, `zaif recall` search over memory, notes, transcript and life log, `instruction`, `zaif export` / `zaif import` session archives | richer recall |
| Self-extending CLI | `extra_tools`, `tool_profile`, `zedit` prototype, autocli adapters, zcli bridge, stdio MCP bridge, command registry, instruction guard | finer-grained allowed paths inside the sandbox |

## Install

Install the latest release with the installer (POSIX `sh`, curl and tar):

```sh
curl -fsSL https://raw.githubusercontent.com/chy3xyz/zaif/main/install.sh | sh
```

It detects the target for this machine, resolves the latest release tag by
following the `releases/latest` redirect on GitHub (or pass
`--version v0.7.0`), downloads the matching archive and its `.sha256`, checks
the checksum, installs `zaif` to `~/.local/bin` (`--dir DIR` changes that) and
prints a `PATH` hint. `curl ... | sh -s -- --dry-run` shows the target, URLs
and destination without the network; `--print-target` prints the target alone.
Read [CHANGELOG.md](CHANGELOG.md) for what changed in each release.

Prebuilt binaries are attached to every tagged release on the
[releases page](https://github.com/chy3xyz/zaif/releases). To do it by hand,
pick the archive for your machine:

| Platform | `uname -s` / `uname -m` | Target in the archive name |
| --- | --- | --- |
| macOS, Apple silicon | `Darwin` / `arm64` | `aarch64-macos` |
| macOS, Intel | `Darwin` / `x86_64` | `x86_64-macos` |
| Linux, x86_64 | `Linux` / `x86_64` | `x86_64-linux-musl` |
| Linux, arm64 | `Linux` / `aarch64` | `aarch64-linux-musl` |

```sh
TAG=v0.7.0                    # the release you are installing
TARGET=aarch64-macos          # from the table above
curl -fLO "https://github.com/chy3xyz/zaif/releases/download/$TAG/zaif-$TAG-$TARGET.tar.gz"
curl -fLO "https://github.com/chy3xyz/zaif/releases/download/$TAG/zaif-$TAG-$TARGET.tar.gz.sha256"
shasum -a 256 -c "zaif-$TAG-$TARGET.tar.gz.sha256"   # Linux: sha256sum -c
tar -xzf "zaif-$TAG-$TARGET.tar.gz"
install -m755 "zaif-$TAG-$TARGET/zaif" ~/.local/bin/zaif
zaif --version
```

Each release also carries a combined `SHA256SUMS` file. The archives are
`ReleaseSafe` builds: the Linux ones link musl statically (any distribution),
the macOS ones cover Apple silicon and Intel.

To build from source instead (Zig 0.17.1):

```sh
git clone https://github.com/chy3xyz/zaif.git
cd zaif
zig build -Doptimize=ReleaseSafe
install -m755 zig-out/bin/zaif ~/.local/bin/zaif
```

`make install` uses `zig build --prefix ~/.local`. To make the same release
archive locally for this host or one target:

```sh
make dist TARGET=aarch64-macos VERSION=v1.0.0
# same as: tools/release.sh --target aarch64-macos --version v1.0.0
```

It writes `dist/zaif-v1.0.0-aarch64-macos.tar.gz` and a `.sha256` file beside
it. The release workflow runs the same script for each target.

## Quick start

`@sh
export OPENAI_API_KEY=sk-...
zaif -p "fix the failing test in src/"   # one-shot task
zaif                                     # interactive REPL (persona session)
zaif --list                              # sessions
zaif --stats                             # spend across sessions
`@

## Commands

| Command | Meaning |
| --- | --- |
| `zaif -p "TASK"` | Run one task, then exit |
| `zaif` | Interactive REPL (no `-p`) |
| `zaif --session NAME` | Use a named session/persona (default `default`) |
| `zaif --model M` / `--workdir DIR` | Per-run overrides |
| `zaif --facet NAME` | Use that persona facet for this run only (not saved) |
| `zaif --max-cost USD` | Stop before the next request once spent |
| `zaif -i FILE` | Attach an image to the prompt (repeatable) |
| `zaif --no-project` | Do not load `AGENTS.md` from the workdir |
| `zaif --list [--json]` | List sessions |
| `zaif --stats [--json]` | Spend and token totals |
| `zaif skills [--json] [--check] [--session NAME]` | The skills a run would see, and files that need a look |
| `zaif persona [--json] [--session NAME]` | Show the persona file a run would read |
| `zaif persona --init [--session NAME]` | Write a starter `persona.md` for that session |
| `zaif memory [--json] [--session NAME]` | The long-term memory index a run would read, and its notes |
| `zaif memory --init [--session NAME]` | Write a starter `memory/index.md` for that session |
| `zaif recall QUERY [--json] [--limit N] [--session NAME]` | Ranked snippets from memory, notes, transcript, life log, result.md, persona and skills |
| `zaif facet list [--json] [--session NAME]` | The named persona facets, their files and first lines |
| `zaif facet init NAME [--session NAME]` | Write a starter facet file |
| `zaif facet use NAME [--session NAME]` | Make that session use the facet (one shared memory store) |
| `zaif log [--json] [--limit N] [--session NAME]` | The life log: one line per finished task |
| `zaif commands [--json]` | The command registry: commands that paid off before, with ok/use counts |
| `zaif guard [--json] [--session NAME]` | The instruction guard: the files that shape the prompt, and what changed last run |
| `zaif mcp list [--json] [--session NAME]` | The configured MCP servers and the tools they list |
| `zaif mcp call SERVER TOOL [--args JSON]` | Call one MCP tool: prints its text, exit 1 on `isError` |
| `zaif attach --session NAME` | Attach another terminal to a running REPL (same output and input) |
| `zaif capabilities [--session NAME] [--json]` | The effective capability summary of a session: workdir, limits, env filter, sandbox mode and helper, web channel, attach socket |
| `zaif migrate [--session NAME] [--dry-run] [--check]` | Upgrade session files to the current format (version 1), with backups |
| `zaif export [--session NAME] [--all] [-o FILE] [--json]` | Write a session (or all sessions) to a tar.gz archive |
| `zaif import FILE [--session NAME] [--force] [--json]` | Restore a session archive into the AI directory |
| `zaif --rm NAME` | Delete a session |
| `zaif web --serve` | Run the browser gateway (see [docs/web.md](docs/web.md)) |
| `zaif web --status` | Gateway address, per-session channel, attached browsers |
| `zaif web --session NAME --up [--read-only]` | Enable the web channel of a session |
| `zaif web --session NAME --down` / `zaif web --stop` | Disable it / stop the gateway |

## Attach to a running REPL

A REPL holds the session lock, so a second `zaif --session NAME` refuses with
"busy". `zaif attach --session NAME` connects to the running REPL instead, from
another terminal: what the REPL prints (stdout and stderr) appears there, and a
line typed there is run as the next task in the same session, exactly as if it
had been typed at the original prompt. Input sent while a task is running waits
for that task to finish; Ctrl+C in the attached terminal asks the running task
to stop. Ctrl+D (or closing the terminal) detaches and leaves the REPL running.

The connection is a local Unix-domain socket in the session directory,
`<session>/attach.sock` (owner-only, created by the REPL and removed when it
exits; not created by a one-shot `-p` run). The session lock is unchanged and
never taken by attach.

## Export and import

Move a session to another machine with a tar.gz archive:

```sh
zaif export --session work -o work.tar.gz   # default: zaif-work.tar.gz
zaif export --all -o all.tar.gz             # one archive holding every session
zaif import work.tar.gz                     # restore into this AI directory
zaif import work.tar.gz --session copy      # rename the archive's one session
zaif import work.tar.gz --force             # replace an existing session
```

The archive starts with `manifest.json` (kind, format version 1, zaif
version, creation time and the session names) and holds each session's
durable files under `sessions/<name>/...`: config, transcript, meta, log,
persona, memory and the rest of the session directory. Runtime-only files
are left behind: the session lock, `attach.sock`, `state/transcript.last_good.json`,
`state/trim-*.json`, migration backups and `*.tmp`. Import validates every
path and session name (no absolute path, no `..`, no links) and the
manifest format, refuses an existing session unless `--force` is given (and
a session a running agent holds the lock on even then), writes files 0600
in 0700 directories, and stages the tree in a temporary directory before
moving it into place. `--json` prints what was exported or imported.

## Browser terminal

`zaif web --serve` serves a terminal page (xterm.js, embedded in the binary,
no CDN) and upgrades `/ws/<session>` to a WebSocket that carries a real PTY
running zaif. A session is only reachable while it has a token (`--up`), a
token can be read-only, and `--status` prints the link and how many browsers
are attached. Several browsers can watch the same session: they share one
terminal, and a page that joins later is given the recent output.

```sh
zaif web --session dev --up
zaif web --serve
zaif web --status      # prints the page URL with the token
```

The gateway speaks plain HTTP and the token travels in the page URL: it binds
loopback, warns when told to bind anything else, and expects a reverse proxy
to terminate TLS. On a phone the page gets an on-screen key bar (Esc, Tab,
sticky Ctrl, arrows) above the soft keyboard. Templates are in `packaging/`;
the security notes are in [docs/web.md](docs/web.md).

## Terminal host: zeg and tmux

zaif started life inside [zeg](https://github.com/chy3xyz/zeg), a terminal
multiplexer, and still fits it: with `zaif` on `PATH`, `zeg ai` launches
it with the same arguments and `Ctrl+a` opens a zaif REPL pane. Nothing in
zaif requires zeg; any terminal works.

Inside a pane, the meter line also becomes the pane title. A host that
exports `ZAIF_PANE_ID` (zeg does) gets `zeg action rename-pane <title>
--pane-id $ZAIF_PANE_ID`; `ZAIF_HOST_BIN` overrides that binary. Inside
tmux (`TMUX` and `TMUX_PANE` are set, and `ZAIF_PANE_ID` is not) zaif runs
`tmux select-pane -t $TMUX_PANE -T <title>` instead. A title is a nicety:
a missing binary or a failed spawn never fails a turn. A host that embeds
zaif can pass `title_fn` instead of spawning anything.

## Persona and memory

Current mechanics:

- `transcript.json` is the model's working memory, editable by the model for
  compacting and recall; `state/transcript.last_good.json` keeps a known-good copy.
- `meta.json` tracks turns, tokens and spend; `result.md` records the outcome
  of a run and the files it changed.
- `persona.md` in the session directory is the persona document: who you want
  the agent to be, in your own words — values, tone, standing instructions. It
  is read once per run and becomes a `## Persona` block in the system prompt.
  `zaif persona --init --session NAME` writes a starter file; `zaif persona
  [--session NAME] [--json]` shows the file a run would read. Set `persona_file`
  (a path, relative to the AI directory root) to share one persona across
  sessions; `persona_max_chars` (default 4000) clips a long file with a note.
  A blank file and an unedited starter template add nothing to the prompt.
- **Facets** are named persona voices: `<AI root>/facets/<name>.md`, in the
  same format as `persona.md`. Set `facet` in the session config (or run
  `zaif facet use engineer --session work`) and the facet file replaces
  `persona.md` / `persona_file` as the `## Persona` block. A facet session's
  default memory store is `<AI root>/memory`, shared by every facet (an
  explicit `memory_dir` still wins). `facets_dir` moves the facet directory.
  Names are 1-32 characters of `a-z0-9._-`, not starting with `.`.
  `zaif facet list [--json]` shows the files, their first lines and the
  selected facet; `zaif facet init NAME` writes a starter file;
  `zaif facet use NAME --session NAME` writes the config and says which file
  a run will read. A missing or blank facet file adds no persona block, and
  stderr says so. `zaif --facet NAME` uses a facet for one run only without
  saving it (an invalid name or a missing file is refused before the run).
  In the REPL, `/facet` prints the current facet and `/facet NAME` switches
  this session, persists the choice to its config and rebuilds the system
  prompt (the persona block and the shared memory store that follows) for
  the next turn.
- `memory/index.md` in the session directory is the long-term memory index
  the agent curates across runs: one line per thing worth remembering next
  time. The index becomes a `## Memory index` block of the system prompt; the
  note files beside it (`*.md`) are read with the tools only when the index
  points to one. `zaif memory [--session NAME] [--json]` shows the index and
  the notes. `memory_dir` shares one store between sessions (relative to the
  AI directory root); `memory_max_chars` (default 4000) clips a long index.
- **Recall.** `zaif recall QUERY [--limit N] [--session NAME]` searches the
  session's memory index and notes (the shared store when a facet is set),
  `transcript.json`, its `life.log` entries, `log/result.md`, the persona
  document and the skills files. Terms are case-insensitive substrings and
  all must occur on the same line; hits are snippets (`path:line: text`)
  ranked by occurrences and then recency. `--json` gives
  `[{path,line,text,score}]`, `--limit N` caps the hits (default 10, 0 = up to
  100), and reads are bounded (16 MB per file, 200 memory notes, 240-char
  snippets). The `## Memory index` prompt block names the command so the
  model can search before re-reading whole files.
- `life.log` in the AI directory root is the life log: one JSON line per
  finished task — time, session, workdir, outcome, the task's first line, the
  per-task turn/token/cost delta and the model. `zaif log [--limit N]
  [--session NAME]` prints it; `"life_log": false` stops recording.
- `instruction` in `config.json` is a one-line prompt override and still works.
- `AGENTS.md` (project file) is loaded from the workdir upwards and can carry
  project-level identity and rules.
- Session names are identities: `zaif --session work` and
  `zaif --session home` keep separate transcripts, budgets and personas.

## Self-extending CLI

- `extra_tools` lists commands to advertise to the model when they are on
  `PATH`, so the agent can use tools you install without a zaif release.
- `tool_profile` controls how aggressively tools are described.
- **Tool priming.** When a well known command is on `PATH` the prompt also
  carries a one-line usage hint (`rg PATTERN .`, `fd NAME .`, `jq 'EXPR' FILE`,
  `git status`/`git diff`, `python3 - <<'PY'`, `curl -fsSL URL`). The workdir's
  own commands are named too: up to 12 `make <target>` entries from a
  `Makefile` and `npm run <script>` entries from `package.json`. The hints are
  built once per run and stay in the cached prefix; `tool_profile: "off"`
  hides them with the list.
- `tools/ai-tools/zedit.py` is a prototype companion command (exact text
  replacement without dumping whole files through the model) that the agent
  can call like any other command.
- **Agent-authored commands with [autocli](https://github.com/chy3xyz/autocli).**
  When `autocli` is on `PATH`, zaif adds one short paragraph to the prompt:
  `autocli list`, then `autocli <site> <command> [args] --format json --limit N`
  for structured data in one call, and `~/.autocli/adapters/<site>/<command>.yaml`
  for a command the agent writes itself. A command written once is a command in
  every later session, which is where the tokens are saved: no curl plus
  parsing, no re-deriving the same fetch. Install it with
  `install -m755 <autocli>/zig-out/bin/autocli ~/.local/bin/autocli` (Zig 0.17.1).
- zaif lists the commands you already wrote, read from
  `~/.autocli/adapters/<site>/<command>.yaml` (up to 20, the rest is left to
  `autocli list`), so the model does not spend a call discovering them.
- **A zcli bridge.** With [zcli](https://zcli.sh) on `PATH`, zaif adds one
  short paragraph to the prompt. In a zcli project (a `build.zig.zon` that
  names zcli, or a `src/commands` directory found walking up from the
  workdir), commands are files under `src/commands` and folders are groups:
  read `zcli guide` first, then `zcli tree --show-options` for existing
  commands, change structure with `zcli add command`, `zcli add arg`,
  `zcli add option`, `zcli mv` and `zcli rm command`, and verify with
  `zig build test`. Outside a project the note just names the framework and
  its guide. `zcli init NAME --defaults`, `zcli dev` and `zcli release`
  cover scaffolding, rebuilds and shipping. zcli is a separate MIT project;
  zaif does not bundle it.
- **MCP bridge.** `mcp_servers` is a JSON array of stdio Model Context
  Protocol servers:

  ```json
  [{"name":"fs","command":"npx","args":["@modelcontextprotocol/server-filesystem","/tmp"],"env":["KEY=value"]}]
  ```

  Each server has a `name`, a `command`, optional `args`, and optional `env`
  entries (`KEY=value`). When the list is not empty the prompt gets one
  bounded note naming each server and its tool names (at most 8 servers, 12
  tools each, 1200 chars), and the model calls a tool through the same bash
  tool: `zaif mcp call SERVER TOOL --args '{"path":"..."}'`. That does the
  `initialize` -> `notifications/initialized` -> `tools/call` JSON-RPC 2.0
  exchange over the server's stdin/stdout and prints the text content; exit
  1 when the result has `isError`. `zaif mcp list [--json] [--session NAME]`
  runs `tools/list` the same way: text shows servers -> tools, and `--json`
  adds each tool's description and `inputSchema` (a failed server is
  `{"name":"fs","error":"..."}` and the exit code is 1). The server is
  spawned for the command and killed after it. Every request is bounded by
  `mcp_timeout_s` (default 30), so a silent server cannot hang a run; a
  server message over 4 MiB is refused and `tools/list` is capped at 512
  tools. The server inherits
  zaif's environment with the bash filter (secret-looking names are dropped
  unless `bash_env_allow` lists them) and its configured `env` entries are
  added on top. Server names, tool names and descriptions are untrusted text
  in the prompt, and an MCP call has the same authority as any other command
  bash runs. The model still has exactly one tool: bash.

- **A command registry.** After each bash tool call zaif counts the command
  words that succeeded in `<AI root>/command-registry.json`, shared by every
  session: `uses` counts the calls that mentioned a command and `ok` how many
  of them exited 0. Shell builtins and navigation commands (`ls`, `cat`, `cd`,
  `echo`, ...) are left out; paths, `VAR=value` assignments and wrappers such
  as `sudo` are peeled off to the command itself, and an `autocli <site>
  <command>` call is counted by that pair. A command used in several parts of
  one call is counted once. The next run's prompt names the top eight in one
  short line (built once per run, so it stays in the cached prefix):

  ```
  Commands that have paid off before: zig (12 ok / 14), autocli hn top (5 ok / 5). Prefer one of these when it fits the task.
  ```

  `zaif commands [--json]` prints the whole registry (best first);
  `"command_registry": false` turns both the recording and the note off. The
  attribution is a heuristic: the parts of a compound command all get the exit
  code of the whole bash call, and a record is a hint, not proof that the
  command still exists.

## Instruction guard

The instruction guard notices when a run changes the files that shape what the
agent is told. Before a task it snapshots (sha256 + size) the shared and
session `config.json`, the active persona or facet file, the `AGENTS.md`
candidates the workdir lookup walks, every skill file, the memory index and
notes, and the autocli adapters. After each bash tool call and at the end of
the task it diffs again: a changed path is printed on stderr as
`[harness] instruction file changed during this run: <path> (skill, modified)`,
added to the task's life log entry as `instruction_changes`, and kept with the
protected list in `<session>/state/guard.json`.

`zaif guard [--json] [--session NAME]` prints the switch, what is protected
and what changed last run. `"guard_instructions": false` turns the snapshot,
warnings and report off. The guard detects changes after the fact; it does not
block, ask or revert them, and a command can edit a file between two
snapshots. The real boundary is the OS account, a container or a VM.

## Hooks

Hooks are your own shell commands run around each bash tool call. They are
off by default: leaving both lists empty does nothing.

```json
{
  "hooks": {
    "pre_bash": ["case \"$ZAIF_COMMAND\" in rm\\ *) echo 'refusing rm'; exit 1;; esac"],
    "post_bash": ["printf 'exit %s in %s ms\\n' \"$ZAIF_EXIT\" \"$ZAIF_ELAPSED_MS\""],
    "timeout_s": 10
  }
}
```

`pre_bash` hooks run in order before the command. The first non-zero exit
blocks it: the model gets a tool result naming the hook, with that hook's
merged stdout and stderr clipped to 2000 characters, instead of a command
result. A passing pre hook stays quiet. `post_bash` hooks run after a command
that was not blocked or interrupted; each hook's output is appended to the
tool result (clipped to 2000 characters in total).

Each hook runs `bash -lc` in the workdir with the bash tool's filtered
environment plus `ZAIF_HOOK` (`pre_bash` or `post_bash`), `ZAIF_COMMAND`,
`ZAIF_WORKDIR` and `ZAIF_SESSION` (the session name; `ZAIF_AI_SESSION` is the
session directory). `post_bash` also gets `ZAIF_EXIT` and `ZAIF_ELAPSED_MS`.
A hook that runs longer than `timeout_s` (default 10) is killed with its
process group.

Hooks are your own code and run with your user's authority - the same as the
bash tool, no sandbox. `docs/capabilities.md` has the trust details.

## Configuration

A session's `config.json` (all keys optional):

`@json
{
  "model": "gpt-6-astra",
  "provider": "openai-chat",
  "api_base": "https://api.openai.com/v1",
  "api_key_env": "OPENAI_API_KEY",
  "temperature": null,
  "max_tokens": null,
  "extra_headers": [],
  "workdir": null,
  "bash_timeout_s": 120,
  "sandbox": "off",
  "sandbox_network": false,
  "max_turns": 1000,
  "max_cost_usd": 0,
  "project_file": "AGENTS.md",
  "persona_file": null,
  "persona_max_chars": 4000,
  "facet": null,
  "facets_dir": null,
  "memory_dir": null,
  "memory_max_chars": 4000,
  "life_log": true,
  "command_registry": true,
  "guard_instructions": true,
  "hooks": {"pre_bash": [], "post_bash": [], "timeout_s": 10},
  "repeat_guard": 5,
  "compact_over_tokens": 0,
  "compact_at_window_fraction": 0,
  "image_max_pixels": 2500000,
  "skills_dir": null,
  "project_skills_dir": null,
  "prices_usd_per_mtok": null,
  "instruction": "",
  "mcp_servers": [],
  "mcp_timeout_s": 30
}
`@

The shared `<root>/config.json` is inherited by sessions that do not override
it. Unknown keys are ignored; out-of-range integers are dropped with a warning.
[docs/guide.md](docs/guide.md) is the full reference: transcript format,
budgets, compaction, loop guard, images, providers and the meter.

`temperature` (0..2) and `max_tokens` are sent only when set, so without them
the provider's own default applies (the Anthropic client keeps its 16000).
`extra_headers` is a list of `"Name: value"` request headers for a gateway or
custom auth; a configured header of the same name replaces the default, so a
custom `Authorization` or `x-api-key` is not sent twice. The defaults are
`temperature: null`, `max_tokens: null` and `extra_headers: []`.

`sandbox` is `off` by default. `workspace` limits file writes to the workdir,
`/tmp` and `<session>/log/outputs`; `read-only` denies writes; both deny the
network unless `sandbox_network` is true. macOS uses `sandbox-exec`, Linux
`bwrap`; a missing helper makes the bash call fail instead of running
unsandboxed. The boundary covers the bash child's direct writes and network
only — reads, process execution and other processes acting for the command are
outside it. [docs/capabilities.md](docs/capabilities.md#the-bash-sandbox) has
the exact model.

- **`provider: "queue"`** turns every model call into a file in a directory:
  `api_base` holds `<id>.request.json` (the transcript, system prompt and bash
  tool spec) and the answer is written to `<id>.reply.json`. A local agent or
  script answers it, so no API request is made and no API key is needed. Use it
  for heavy work; it is not interactive. `tools/queue/zaif-queue.py` lists,
  shows and answers queued requests.
- **Skills** are `*.md` files in `skills_dir` and, if you opt in,
  `project_skills_dir`. A project file with the same name replaces the global
  one. The system prompt gets one line per skill (path and decision line); the
  model reads the file with `cat` when a task matches. `zaif skills [--session
  NAME]` prints that merged view and `--check` flags a missing or over-long
  first line and files over 2 KB.
- **Unpriced models** show `cost n/a`. Set `prices_usd_per_mtok` to
  `[input, cached input, output]` USD per million tokens for a model the
  built-in table does not know; a 0 in the first slot means the price is not
  known.

## Sessions and files

Sessions live under `ZAIF_AI_DIR` or `<cache>/zaif/ai` (cache root
`~/.cache/zaif`, overridable with `ZAIF_CACHE_DIR`), one directory per
session:

`@
<root>/<session>/config.json     the session config
<root>/<session>/persona.md      the persona file (optional, yours to edit)
<root>/<session>/memory/         memory index.md the agent curates, plus note files
<root>/facets/<name>.md          a named persona facet (optional)
<root>/memory/                   the shared memory store once facet is set
<root>/<session>/transcript.json the model's transcript (editable by the model)
<root>/<session>/state/meta.json  turn/spend counters and transcript hash
<root>/<session>/state/          locks, last-good and trimmed copies, migration backups
<root>/<session>/log/result.md   per-run result and changed-file summary
<root>/config.json               shared config inherited by new sessions
<root>/life.log                  the life log: one JSON line per finished task
<root>/command-registry.json     commands that paid off, shared by every session
`@

`transcript.json` and `state/meta.json` are versioned: both carry
`"version": 1`. [docs/session-format.md](docs/session-format.md) is the
contract: directory layout, item shapes, meta fields and the compatibility
rules. Sessions written by 0.1 (no transcript version, meta version `"0.1"`)
still load without migrating. `zaif migrate [--session NAME] [--dry-run]
[--check]` upgrades them in place: it adds the version, normalises the meta
version, updates the transcript hash and keeps an owner-only backup under
`state/pre-migrate-*.bak`. It is idempotent; `--check` exits 1 when a session
needs migrating.

Files are created owner-only (`0600`, directories `0700`). A session lock
keeps two zaif processes off the same transcript; `--rm` deletes the whole
session. The root is `~/.cache/zaif/ai`; set `ZAIF_AI_DIR` to an older
zeg-agent session directory to keep working with those sessions.

## Safety

By default zaif runs commands as your user with no sandbox and no confirmation
prompt. `sandbox: "workspace"` (writes limited to the workdir, `/tmp` and the
session's outputs dir) or `"read-only"` (no writes), with the network denied
unless `sandbox_network` is true, adds an OS boundary around the bash child:
`sandbox-exec` on macOS, `bwrap` on Linux; a missing helper fails the bash call
instead of running unsandboxed. It limits direct writes and network only;
reads, process execution and other processes acting for the command are
outside it.
`AGENTS.md`, the persona file and `instruction` reach the system prompt; the
transcript stores command output, including anything secret a command printed.
The authoritative account — what the one bash tool can reach, what enters the
prompt and how far to trust it, the web gateway and the attach socket, and
every limit with where it is enforced — is
[docs/capabilities.md](docs/capabilities.md). `zaif capabilities [--session
NAME] [--json]` prints a session's effective summary, including the sandbox
mode, its network setting and whether the helper is on `PATH`. The instruction
guard reports on stderr when a run changes an
instruction source (persona, `AGENTS.md`, skills, memory, config); it detects
after the fact and does not block. Read [docs/guide.md](docs/guide.md) before
pointing it at code you do not trust, and use a container or a separate
account for untrusted work.

## Testing

- `zig build test`: unit tests next to the code (config, meter, prompts,
  sessions, SSE, providers).
- `make smoke`: `tools/ai-smoke/run.py` drives the real binary against a
  scripted fake provider: tool round-trips, transcript, result.md, images,
  Anthropic wire shape, budgets, locks, compaction, permissions, the bash
  sandbox (workspace and read-only writes, network off/on, the prompt line,
  capabilities, a missing helper), `zaif recall`,
  provider options (`temperature`, `max_tokens`, `extra_headers` on both
  providers), tool priming (usage hints, Makefile targets and package.json
  scripts) and the MCP bridge (a fake stdio server, list/call, the prompt
  note, a silent-server timeout).
- `make scenarios`: `tools/scenarios/run.py` tells short stories across the
  1.0 features: a first day, two facets over one memory store, migrating an
  old session, attaching a second terminal, `zaif capabilities` and the
  prompt surface (skills, the zcli note).
- the instruction guard is covered by unit tests in `src/guard.zig` and the
  `guard` smoke case (a bash call that writes a skill file warns, is in
  the life log and in `zaif guard`; a quiet run clears it; the switch off is
  quiet).
- hooks are covered by unit tests in `src/hooks.zig` and the `hooks` smoke
  case (a pre_bash hook blocks a command with its output, a post_bash hook
  appends output and sees the exit code, a hanging hook is killed at
  `timeout_s`).
- `tools/ai-smoke/live.py`: optional live-model evaluation
  (`ZAIF_AI_LIVE=1`, spends real tokens).

## Credits and license

MIT, see [LICENSE](LICENSE). Copyright (c) 2026 chy3xyz. The agent core was
extracted from [zeg](https://github.com/chy3xyz/zeg) (MIT, Copyright (c) 2026
huahl) with the product naming and paths changed; see [CREDITS.md](CREDITS.md)
for the full thank-you list and design references.
