# zaif — product vision

> A terminal-native personal agent with a persistent persona and a
> self-extending CLI.

## The problem

Coding agents are sold as chat windows that happen to run commands. People who
live in a terminal want the opposite: an agent that lives where they work,
remembers what it did, keeps a consistent personality, and grows the commands
it can use instead of waiting for the next release.

## Four pillars

### 1. Terminal-native

The terminal is the product surface, not a transport. One static Zig binary,
no runtime, works locally, over SSH, inside a multiplexer pane and through its
own browser terminal (`zaif web`). The pane title follows the host: a host
pane gets `$ZAIF_HOST_BIN action rename-pane`, tmux gets `tmux select-pane
-T`. A phone gets an on-screen key bar in the browser terminal (Esc, Tab,
sticky Ctrl, arrows).
The REPL is a first-class mode: start it, work for an hour, stop it with
Ctrl+C, come back to the same session. A second terminal can attach to the
running REPL with `zaif attach --session NAME` over an owner-only local
socket and share its output and input.

### 2. FreeHand-style loop

One tool, an editable transcript, streaming, a meter. The model runs
`bash -lc` in a workdir; the transcript is a file the model can compact and
curate; every turn shows context size, tokens and cost; budgets stop a run
before it spends more than you allowed. This is deliberately small: a person
agent should be legible, not a swarm of hidden tools.

The request is tunable: `temperature`, `max_tokens` and `extra_headers` in
the config reach both the OpenAI chat and Anthropic Messages bodies and are
omitted when unset. Tool priming goes further: one-line usage hints for the
built-in commands that are really on `PATH`, and the commands the workdir
already names (`make` targets from a Makefile, `npm run` scripts from
`package.json`), built once per run so the cached prefix stays stable.

Hooks add user shell commands around each bash tool call: a `pre_bash` hook
can block a command and its output becomes the tool result, `post_bash` sees
`ZAIF_EXIT` and `ZAIF_ELAPSED_MS` and appends its output, output is clipped to
2000 characters, and every hook has a timeout. Off by default.

### 3. Digital life and persona memory

A session is an identity. The transcript, `meta.json`, `result.md` and the
project's `AGENTS.md` accumulate across runs. The persona file (`persona.md`
in the session directory) is the person's document of values, tone and
standing instructions, read into the system prompt; `instruction` is the
one-line version. The long-term memory index (`memory/index.md`) is the
agent-curated index of what it learned, with note files it reads on demand.
Named persona facets (DID-style identities) cover people who work in more than
one mode: each `<AI root>/facets/<name>.md` is its own voice, chosen by
`facet` in the session config, while every facet shares one memory store at
`<AI root>/memory`. `--facet NAME` chooses a voice for one run without saving
it, and the REPL's `/facet [NAME]` switches the session mid-conversation
(persisted to its config; the prompt is rebuilt for the next turn).

The life log (`<root>/life.log`) records what was done, for which project,
with which outcome: one JSON line per finished task.

`zaif recall QUERY [--json] [--limit N] [--session NAME]` makes that store
searchable without opening files: a bounded, case-insensitive AND search across
the memory index and notes (the shared store for a facet session), the
transcript, the life log and result.md, with a short prompt hint so the model
can look things up before rereading whole files. Hits are ranked snippets with
their path and line.

Memory is plain files on disk, owner-only, because a person's agent should be
inspectable and portable, not locked in a database.

### 4. Self-extending CLI

The agent should be able to grow its own command surface:

- now: `extra_tools` advertises commands already on `PATH`; the `zedit`
  prototype is a small command the agent can keep using; and with
  [autocli](https://github.com/chy3xyz/autocli) on `PATH` the agent writes a command
  as a YAML adapter once and every later session can call it, with the ones it
  already wrote listed in the prompt; and the zcli bridge: with
  [zcli](https://zcli.sh) on `PATH` the prompt points at the version-matched
  `zcli guide`, the existing `zcli tree --show-options`, the structural
  `zcli add`/`mv`/`rm` commands and `zig build test`, with project wording
  inside a zcli project,
- now: a command registry that remembers which commands paid off: after each
  bash tool call the command words that succeeded are counted in
  `<AI root>/command-registry.json`, the next prompt names the top few
  (`Commands that have paid off before: ...`) and `zaif commands [--json]`
  shows the whole registry,
- now: the instruction guard: before a task it snapshots the files that
  shape the agent's own instructions (persona or facet, AGENTS.md, skills,
  memory, config.json, autocli adapters) and after each bash call it reports
  a changed one on stderr, in the life log and in `zaif guard [--json]`.
  It detects; it does not block,
- now: an optional OS sandbox for the bash tool: `sandbox: "workspace"`
  limits file writes to the workdir, `/tmp` and the session's outputs dir and
  `"read-only"` denies writes; `sandbox_network` is off by default. macOS uses
  `sandbox-exec`, Linux `bwrap`, and a missing helper fails the call instead of
  running unsandboxed. The prompt says which mode is on and `zaif
  capabilities` reports it. It covers direct file writes and network of the
  bash child tree only; reads, process execution and the zaif process itself
  are outside it,
- now: an MCP bridge: stdio Model Context Protocol servers in `mcp_servers`
  are named in the prompt and called through `zaif mcp list` / `zaif mcp call`
  over the one bash tool (initialize, tools/list, tools/call, with timeouts),
- next: finer-grained allowed paths and a separate account recipe, so
  self-extension does not become self-modification of the agent's own trust
  model.

## What zaif is not

- Not a chat app with a terminal theme. The transcript is operational memory.
- Not a sandbox by default. The bash tool runs as the user; the optional
  `sandbox` mode bounds its direct writes and network, but reads, processes and
  the zaif process itself are outside it. Isolation is the container or account
  you chose, and the docs say so.
- Not a FreeHand clone. The interaction model is inspired by FreeHand; no code,
  assets or branding are used.

## Roadmap shape

1. **0.1 (shipped)** — extracted agent core, standalone CLI, sessions, persona
   instruction, budgets, smoke suite.
2. **0.2 (shipped)** — host integration: the meter title goes to the host
   pane, and `zaif web` serves the browser terminal (one PTY per session,
   shared by every browser on it, token and read-only channels). The persona
   file, the memory index and the command registry this plan left open were
   shipped later (0.3.x and 1.1).
3. **0.3 (shipped)** — `provider: "queue"` (zero-token turns answered by a
   local agent from request and reply files), layered skills (`skills_dir` and
   `project_skills_dir`) with `zaif skills` to list and check them, a bounded
   connect probe, prices for models outside the built-in table, and macOS in
   CI.
4. **0.3.x (shipped)** — the persona file (`persona.md`, or `persona_file`
   for one shared document) is read into the system prompt as a `## Persona`
   block, with `zaif persona [--init]` to show it; and the memory index:
   `memory/index.md` in the session directory (or `memory_dir`) is the
   long-term index the agent curates, shown in the system prompt with its
   note files, with `zaif memory [--init]`; the life log: one JSON line per
   finished task in `life.log` (`zaif log`); the zcli bridge: with zcli on
   PATH the prompt names the guide, the command tree, the scaffolder and
   `zig build test`, with project wording in a zcli project; persona facets:
   a named `<AI root>/facets/<name>.md` voice picked by `facet` replaces
   `persona.md` and shares `<AI root>/memory` (`zaif facet list/init/use`);
   and `zaif attach --session NAME` connects a second terminal to the running
   REPL through an owner-only per-session Unix socket, the lock staying with
   the REPL.
5. **1.0 (shipped)** — the session format is a versioned contract
   ([session-format.md](session-format.md)): `transcript.json` and
   `state/meta.json` carry format 1, older sessions still load, and
   `zaif migrate` upgrades them with backups. The capability model is
   [capabilities.md](capabilities.md): the bash tool's authority (the
   invoking user, no confirmation; the optional bash sandbox is described
   there too), what enters the prompt and
   how far to trust it, the web gateway and the attach socket, and every
   limit with where it is enforced; `zaif capabilities [--session NAME]
   [--json]` prints a session's effective summary. A facet can also be picked
   for one run with `--facet NAME` and switched in the REPL with `/facet
   [NAME]`, which persists the choice and rebuilds the prompt (persona block
   and shared memory store). Packaging is shipped:
   tagged releases build ReleaseSafe archives for macOS (arm64, x86_64) and
   Linux (x86_64, aarch64), with SHA-256 checksums, and `make dist` /
   `tools/release.sh` makes the same archive locally. The command registry is
   shipped: `<AI root>/command-registry.json` counts which commands succeeded
   across runs, `zaif commands [--json]` reads it, and the prompt names the
   ones that paid off.
6. **1.1 (shipped)** — portable sessions: `zaif export` writes one
   tar.gz of a session (or of every session with `--all`) with a manifest,
   and `zaif import` restores it on another machine under the same name or
   a new one, without the machine-local locks, sockets and backups.
7. **1.2 (shipped)** — memory recall: `zaif recall QUERY [--json] [--limit
   N] [--session NAME]` searches the memory index and notes, transcript, life
   log, result.md, persona and skills line by line (case-insensitive, all terms
   must match), ranked by occurrences and recency, with bounded snippets and
   the JSON shape `{path,line,text,score}`. FreeHand loop options and priming:
   `temperature`, `max_tokens` and `extra_headers` reach both provider request
   bodies; the prompt carries one-line usage hints for installed built-ins and
   up to 12 Makefile targets / package.json scripts from the workdir.

Distribution (shipped): `install.sh` detects the host target, resolves the
latest release tag from the `releases/latest` redirect (or takes
`--version TAG`), verifies the archive's SHA-256 and installs to
`~/.local/bin` (or `--dir`); `--dry-run` and `--print-target` work without the
network. `CHANGELOG.md` records every tagged release, and the Homebrew formula
template and issue templates live under `packaging/homebrew/` and
`.github/ISSUE_TEMPLATE/`.

8. **1.3 (shipped)** — harness hooks: user shell commands around each bash tool
   call (`pre_bash` can block and shows its output; `post_bash` appends output
   and sees `ZAIF_EXIT` and `ZAIF_ELAPSED_MS`), with a timeout and bounded
   output, off by default. The optional bash sandbox: `sandbox: "workspace"` or
   `"read-only"` with `sandbox_network`; macOS `sandbox-exec`, Linux `bwrap`;
   a helper that is missing or a mode that is invalid refuses the bash call
   rather than running it unsandboxed; `zaif capabilities` and one prompt line
   report the effective settings.

## Open ideas

- **Sleep-time consolidation** — an offline pass between days: replay the
  day's [life.log](guide.md) traces, curate the memory index, leave a short
  wake-up brief. Design note (idea only): [sleep.md](sleep.md).
