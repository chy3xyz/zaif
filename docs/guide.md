# zaif guide — a terminal-native personal agent

`zaif` is a terminal-native personal agent: one bash tool, a transcript it
curates, a persona that persists across sessions, and a CLI surface that can
grow. This page is the reference for the current release; the product
direction is in [vision.md](vision.md).

## Install

The quickest path is the POSIX `sh` installer at the repository root:

```sh
curl -fsSL https://raw.githubusercontent.com/chy3xyz/zaif/main/install.sh | sh
```

It maps `uname -s`/`uname -m` to one of four targets (`aarch64-macos`,
`x86_64-macos`, `x86_64-linux-musl`, `aarch64-linux-musl`). Without
`--version TAG` it resolves the newest release tag by following
`https://github.com/chy3xyz/zaif/releases/latest` to its
`/releases/tag/<tag>` URL and taking the last path component (no GitHub API
call, so no rate limit); `--version v0.9.0` (or `0.9.0`) skips that step. It
then downloads `zaif-<tag>-<target>.tar.gz` and its `.sha256` from
`https://github.com/chy3xyz/zaif/releases/download/<tag>/`, checks the
checksum with `sha256sum`, `shasum -a 256` or `openssl`, extracts it and
installs the binary to `~/.local/bin` (or `--dir DIR`), printing a PATH hint
when that directory is not on `PATH`. `install.sh --dry-run` prints the
target, version, URLs and destination without touching the network (with no
`--version` it prints `<latest>` for the tag), and `install.sh --print-target`
prints just the detected target. The script is `set -eu` POSIX sh and can be
read before it is run.

Tagged releases also carry prebuilt `ReleaseSafe` archives for macOS (Apple
silicon and Intel) and Linux (x86_64 and aarch64). Download the
`zaif-<tag>-<target>.tar.gz` archive and its `.sha256` file from the
[releases page](https://github.com/chy3xyz/zaif/releases), check the checksum,
unpack it, and put the `zaif` binary on your `PATH`. The
[README](../README.md#install) has the target table and the exact commands.
Each release's changes are in [CHANGELOG.md](../CHANGELOG.md).

`tools/release.sh --target TARGET --version TAG` (or `make dist TARGET=...
VERSION=...`) builds the same archive locally in `dist/`; the release
workflow calls that script for each target.

To publish a release, push a `v*` tag (for example `git tag v1.0.0 && git push
origin v1.0.0`), add its section to `CHANGELOG.md`, and let
`.github/workflows/release.yml` build the four archives, write `SHA256SUMS`,
and attach everything to the release for that tag. The workflow can also be
dispatched by hand for an existing tag. `install.sh` resolves the latest
release from the `releases/latest` redirect, so no list needs updating after a
tag is published.

## Quick start

```sh
export OPENAI_API_KEY=sk-...        # OpenAI-compatible chat endpoint
zaif -p "fix the failing test in src/"      # one-shot task
zaif                               # interactive REPL in the terminal
```

## Safety

The authoritative capability model is [capabilities.md](capabilities.md): the
bash tool's authority, what enters the prompt and how far each source can be
trusted, the web gateway and attach socket, and every limit with where it is
enforced. `zaif capabilities [--session NAME] [--json]` prints the effective
summary for a session.

`zaif` runs with the permissions of the user who started it, and it does not
ask before acting:

- By default the bash tool runs arbitrary commands (`bash -lc`) in the
  workdir, with no sandbox, no allow-list and no confirmation prompt. A model
  error or a prompt injection is a command running as you. `sandbox:`
  `"workspace"` (writes only in the workdir, `/tmp` and the session's outputs
  dir) or `"read-only"` (no writes), with `sandbox_network` false by default,
  adds an OS boundary around the bash child (`sandbox-exec` on macOS, `bwrap`
  on Linux); a missing helper refuses the call instead of falling back to an
  unsandboxed shell. It bounds direct writes and network only: reads, process
  execution and other processes acting for the command are outside it.
  [capabilities.md](capabilities.md#the-bash-sandbox) has the exact model.
- `AGENTS.md` from the project and its parents is added to the system prompt
  (see below), so a cloned repository can give the model instructions. Review
  that file before running the agent in a checkout you do not trust, or pass
  `--no-project`. Nothing in a fetched file, an issue, a README or a web page
  is more trustworthy than the person who asked for the task.
- The model can edit its own `transcript.json` and read files with bash.
  Everything it prints is untrusted text: do not paste it into a shell.
- The transcript stores command output, which includes whatever you asked for
  (`env`, `.env`, API keys). Session directories are `0700` and their files
  `0600`, so other accounts on the machine cannot read them, but backups and
  copies made with your account carry the same content.
- The request body (system prompt, project instructions, transcript) goes to
  the configured `api_base`; only point `api_base` at a host you trust. The API
  key itself is never written to the transcript or printed.

The sandbox is off by default. For untrusted code, run the agent (or its
workdir) inside a container or under a separate user account; even with the
bash sandbox on it is not a full security sandbox.

The instruction guard (`guard_instructions`, default true) snapshots the files
that shape what the agent is told before each task — the persona or facet,
the `AGENTS.md` the workdir lookup finds, skills, the memory index and its
notes, `config.json` and the autocli adapters — and reports a change after a
bash tool call and at the end of the task on stderr:
`[harness] instruction file changed during this run: <path>`. The change is
also recorded in the task's life log line (`instruction_changes`) and the last
snapshot in `<session>/state/guard.json`; `zaif guard [--json] [--session
NAME]` shows what is protected and what changed last run. This is detection
after the fact, not enforcement: nothing is blocked or reverted, a command can
edit a file between two snapshots, and the real boundary is still the OS
account, container or VM (the optional bash sandbox limits direct writes and
network when it is on).

Hooks (`hooks` in `config.json`) are your own shell commands around a bash
tool call. They run with your authority and are not a sandbox; a `pre_bash`
hook can block a command (its output becomes the tool result) and
`post_bash` sees the exit code and elapsed time. See [Hooks](#hooks) below.

## Hooks

Hooks are your own shell commands run around each bash tool call. They are
off by default: an empty `pre_bash` or `post_bash` list does nothing.

```json
{
  "hooks": {
    "pre_bash": ["case \"$ZAIF_COMMAND\" in rm\\ *) echo 'refusing rm'; exit 1;; esac"],
    "post_bash": ["printf 'exit %s in %s ms\\n' \"$ZAIF_EXIT\" \"$ZAIF_ELAPSED_MS\""],
    "timeout_s": 10
  }
}
```

`pre_bash` hooks run in order before the command. The first hook that exits
non-zero blocks the command: the model gets a tool result naming the hook
and carrying that hook's merged stdout and stderr (clipped to 2000
characters) instead of a command result. A pre hook that exits 0 is quiet.
`post_bash` hooks run after a command that was not blocked or interrupted;
each hook's output is appended to the tool result under a `[post_bash hook
N]` line, clipped to 2000 characters in total.

Each hook runs `bash -lc` in the workdir with the bash tool's (filtered)
environment plus:

| Variable | Value |
| --- | --- |
| `ZAIF_HOOK` | `pre_bash` or `post_bash` |
| `ZAIF_COMMAND` | the command the model asked the bash tool to run |
| `ZAIF_WORKDIR` | the workdir |
| `ZAIF_SESSION` | the session name (`ZAIF_AI_SESSION` is still the session directory) |
| `ZAIF_EXIT` | `post_bash` only: the command's exit code, empty when it was signalled or timed out |
| `ZAIF_ELAPSED_MS` | `post_bash` only: how long the command took, in milliseconds |

A hook that runs longer than `timeout_s` (default 10, at most 600) is killed
with its process group; for a `pre_bash` hook that blocks the command like a
non-zero exit. Hook output files are kept under
`<session>/log/hooks/<n>/outputs/`. Hooks run with your user's authority and
are not a sandbox: they are your code, but a model that can edit
`config.json` with bash can change them. See [capabilities.md](capabilities.md).

## Command reference

```
zaif -p "TASK" [--session NAME] [--model M] [--facet NAME] [--workdir DIR]
                [--max-cost USD] [--no-project]
zaif --list [--json]
zaif --stats [--json]
zaif skills [--json] [--check] [--session NAME]
zaif persona [--json] [--session NAME]
zaif persona --init [--session NAME]
zaif memory [--json] [--session NAME]
zaif memory --init [--session NAME]
zaif recall QUERY [--json] [--limit N] [--session NAME]
zaif facet list [--json] [--session NAME]
zaif facet init NAME [--session NAME]
zaif facet use NAME [--session NAME]
zaif log [--json] [--limit N] [--session NAME]
zaif commands [--json]
zaif --rm NAME
zaif attach --session NAME
zaif capabilities [--json] [--session NAME]
zaif guard [--json] [--session NAME]
zaif mcp list [--json] [--session NAME]
zaif mcp call SERVER TOOL [--args JSON] [--session NAME]
zaif migrate [--session NAME] [--dry-run] [--check]
zaif export [--session NAME] [--all] [-o FILE] [--json]
zaif import FILE [--session NAME] [--force] [--json]
```

| Flag | Meaning |
| --- | --- |
| `-p`, `--prompt TASK` | The task; starts (or continues) the session |
| `--session NAME` | Agent session name (default: `default`) |
| `--model M` | Override the model for this run |
| `--facet NAME` | Use that persona facet for this run only (not persisted) |
| `--workdir DIR` | Working directory for the bash tool |
| `--max-cost USD` | Stop before the next request once the session has spent this much (0 = no limit) |
| `-i`, `--image PATH` | Attach an image to the prompt (repeatable) |
| `--no-project` | Ignore the project's `AGENTS.md` for this run |
| `--list` | List agent sessions |
| `--json` | With `--list`, `--stats`, `facet list`, `commands` or `capabilities`, print as JSON |
| `--rm NAME` | Delete a session directory (refused while a run holds it) |
| `attach --session NAME` | Attach another terminal to the running REPL (see below) |
| `--stats` | Spend and token totals across every session in the AI directory |
| `commands [--json]` | The command registry: commands that paid off before, best first (`ok` / `uses`) |
| `migrate [--session NAME] [--dry-run] [--check]` | Upgrade session files to the current format (see below) |
| `export [--session NAME] [--all] [-o FILE]` | Write a session (or all sessions) to a tar.gz archive (see below) |
| `import FILE [--session NAME] [--force]` | Restore an export archive; rename its one session or replace an existing one |
| `recall QUERY [--json] [--limit N] [--session NAME]` | Search memory, notes, transcript, life log, result.md, persona and skills; ranked snippets with path and line (see "Recall" below) |
| `guard [--session NAME] [--json]` | The instruction guard: protected instruction files and what changed last run |
| `mcp list [--json] [--session NAME]` | The configured stdio MCP servers and the tools they list (`initialize` then `tools/list`) |
| `mcp call SERVER TOOL [--args JSON]` | Call one MCP tool (`tools/call`); print its text content, exit 1 on `isError` |

With `-p` the agent runs to completion and exits. Without it the REPL starts:
type a task per line; REPL commands:

| Command | Meaning |
| --- | --- |
| `/model M` | Switch model (persisted in the session config) |
| `/facet [NAME]` | Print the current facet; `/facet NAME` switches and persists it, rebuilding the prompt for the next turn |
| `/status` | Meter totals for this session so far |
| `/tools` | Which tools the prompt advertises, plus priming and compaction settings |
| `/compact TOKENS` | Set (and persist) the compaction threshold; `/compact` alone prints it |
| `/tokens [WINDOW]` | Show the context estimate and the window it is measured against; `WINDOW` sets (and persists) the assumed size, `0` detects it |
| `/budget [USD]` | Show or set (and persist) the cost budget; `/budget 0` turns it off |
| `/quit` | Leave the REPL (session state is kept) |

## Sessions and the transcript

State lives in `<cache>/zaif/ai/<session>/`: `config.json` (provider, model,
api_key_env, api_base), `transcript.json` (`{"version": 1, "items": [...]}`,
rewritten every turn) and `state/meta.json` (counters and the transcript
hash; both files are format version 1). The model may edit its own transcript
with the bash tool; edits are adopted after a sha256 comparison, keeping
unsaved trailing turns. Older sessions (no transcript version, meta
`"version": "0.1"`) still load; `zaif migrate` upgrades them (see
"Migrating session files" below). The full contract is
[session-format.md](session-format.md).

Session-specific paths are not interpolated into the system prompt: bash
receives `ZAIF_TRANSCRIPT` (the transcript path) and `ZAIF_MEMORY_DIR` (the
memory directory), and the system prompt refers to them by name. Keeping the
prompt free of per-session paths lets providers reuse one cached prefix across
sessions.

New sessions inherit the shared config at `<cache>/zaif/ai/config.json` when it
exists, so a provider, model or key variable set once there applies to every
later session; a session `config.json` overrides it field by field.
Point `ZAIF_AI_DIR` at a directory to keep that shared file next to your
sessions.

`zaif --list` prints one line per session with its model, turn count and
cost; `zaif --list --json` prints the same rows as a JSON array of
`{name, model, turns, cost_usd, cost_known}`, for a script or a status bar
that would rather not parse text. `zaif --rm NAME` deletes a whole session
directory and exits 1 when a running agent holds its lock, so a removal can
never race a run that is still writing into it.

### Migrating session files

The on-disk session format is versioned. Writers write `"version": 1` in
`transcript.json` and `state/meta.json`; readers accept older forms (a
transcript with no version field, the 0.1-era meta string `"0.1"`) and
refuse a document from a newer format instead of rewriting it. The shapes
and compatibility rules are in [session-format.md](session-format.md).

`zaif migrate [--session NAME] [--dry-run] [--check]` upgrades sessions to
format 1: it adds the missing transcript version, normalises the meta version
to the integer 1, recomputes `meta.transcript_sha` after the transcript
rewrite, and keeps every other field and transcript item. Before a file
changes, its old bytes are copied to `state/pre-migrate-<ms>-transcript.bak`
or `state/pre-migrate-<ms>-meta.bak`; the new file is written through a
temporary name and renamed into place. A session whose lock is held by a
running agent is skipped, and a session already at format 1 is not rewritten
(running the command again is a no-op). Without `--session` every session
under the AI root is visited. `--dry-run` prints what would change and writes
nothing; `--check` also writes nothing and exits 1 when any session needs
migration (0 when all are at format 1). A newer format or malformed document
is refused and left untouched.
The system prompt lists the commands the model may lean on: a fixed set of
well known tools (`rg fd jq git python3 curl`) plus whatever
`"extra_tools": ["mytool"]` names in the config, each one only when it
really is on PATH. Nothing extra is installed or bundled. An entry may carry a
usage hint as `name=hint`, shown to the model in the same sentence; a bare name
is usually ignored, because the model has no reason to guess the command line.
The default `"tool_profile": "auto"` tiers by model name: cheap names
(`flash`, `mini`, `small`, `lite`, `haiku`, `7b`...) get the list plus one
nudge towards exact-replace editing, strong names (`opus`, `sonnet`, `gpt-5`,
`reasoner`, `405b`, `v4-pro`...) and unknown names get the list alone. Measured
with `tools/ai-smoke/ab.py` (3 tasks x 3 repeats, 9/9 passing everywhere):
`deepseek-flash` 5.3 turns / 10.8k tokens with the nudge versus 5.7 / 15.4k
without, `deepseek-v4-pro` 6.1 / 15.7k with versus 5.9 / 12.2k without. Force
one behaviour with `"minimal"` or `"full"`; `"off"` hides the list.
On the cheap tier the prompt also carries one line of discipline - "After a
check passes, stop and report. Never print a whole file" - because that is
where a small model spends its tokens. Measured on deepseek-flash, three tasks,
three repeats, 9/9 passing in every arm:

| variant | turns | tokens | cost |
| --- | --- | --- | --- |
| list + nudge | 5.7 | 19.5k +/- 27.3k | $0.0204 |
| + 8k tool output cap | 5.9 | 13.4k +/- 8.6k | $0.0144 |
| + stop-and-report line | 5.3 | 10.8k +/- 6.9k | $0.0119 |

The gain is mostly in the tail: the uncapped arm had one 91k-token run.
`"instruction"` in the config replaces that default line.
Failures escalate instead of priming: once the same command has failed twice in
a run (a retry that failed again, not two unrelated mistakes), the next tool
result carries a one-line harness note pointing at the
exact-replace command (only when one is installed), so a model that is already
struggling hears about the tool and a run that is going well never does.
`"escalate": false` turns that off.

The tool paragraph also carries one-line usage hints for the built-in commands
that are really on `PATH` (`rg PATTERN .`, `fd NAME .`, `jq 'EXPR' FILE`,
`git status`/`git diff`, `python3 - <<'PY'`, `curl -fsSL URL`), and names the
commands the workdir itself already defines: up to 12 `make <target>` entries
from a `Makefile` and `npm run <script>` entries from `package.json` (sorted,
deduplicated, names only). Both are built once per run, so they stay in the
cached prefix; `tool_profile: "off"` hides them together with the list.

### Export and import

`zaif export --session NAME -o FILE` writes one session to a tar.gz archive
(default `zaif-NAME.tar.gz`); `zaif export --all -o FILE` puts every session
under the AI root in one archive (default `zaif-all.tar.gz`). The tar.gz
starts with `manifest.json` — `kind: "zaif-session-export"`, `format: 1`,
`zaif_version`, `created_at` (Unix seconds) and the `sessions` array — and
then carries each session's durable files under `sessions/<name>/...`:
`config.json`, `transcript.json`, `state/meta.json`, `persona.md`, `memory/`,
`log/result.md` and anything else beside them. Files that only matter on
the machine that ran the session do not travel: `state/session.lock`,
`attach.sock`, `state/transcript.last_good.json`, `state/trim-*.json`,
`state/pre-migrate-*.bak` and `*.tmp`. Symlinks are not followed.

`zaif import FILE` restores the archive into the current AI directory
(`ZAIF_AI_DIR` or `<cache>/zaif/ai`). Session names come from the manifest;
`--session NAME` renames the only session in the archive. An existing
session is refused (exit 1) unless `--force` is given, and a session a
running agent holds the lock on is refused even with `--force`. A manifest
`format` newer than this build is refused. Every archive path is checked
(no absolute path, no `..`, no empty or dot component, no backslash, no
links or special files) and the entry count and sizes are bounded. The
restored tree is staged in a temporary directory under the AI root and
renamed into place only after it validates, with files 0600 and
directories 0700. The imported session lists and continues like any other.
`export --json` prints `{file, format, sessions, files, bytes}` and
`import --json` prints `{sessions, files, bytes}`.

## Attach to a running REPL

A REPL owns the session lock, so a second `zaif --session NAME` says the
session is busy. To look at and type into the running REPL from another
terminal:

```sh
zaif --session work            # terminal 1: the REPL (lock held)
zaif attach --session work     # terminal 2: attached
```

The attached terminal shows the output the REPL prints (stdout and stderr,
streaming included) and a line typed there joins the REPL's input queue. A
line sent while a task is running waits for that task and then runs as the
next task, in the same transcript. Ctrl+C in the attached terminal asks the
running task to stop (the same resumable interrupt as in the original
terminal); Ctrl+D or closing the terminal detaches and the REPL keeps
running.

The transport is a local Unix-domain socket next to the session files,
`<session dir>/attach.sock`, created by the REPL with owner-only permissions
(0600 in the 0700 session directory) and removed on exit. When the session
path is too long for a socket address it falls back to a short hashed name
under `<AI dir>/attach/`. Only an interactive REPL serves it; a one-shot `-p`
run has no socket. Attaching does not take the session lock, so `zaif --session
work` in a third terminal still says busy. Several attach clients can watch
and type at once, but recent output is not replayed: you see output from the
moment you connect. If the socket is missing, the command exits 1 and says so.

## Persona and memory

- `persona.md` in the session directory is the persona document: who you want
  the agent to be, in your own words — values, tone, standing instructions.
  It is read once per run and becomes a `## Persona` block of the system
  prompt (the rules above still win where the two disagree).
  `zaif persona --init --session NAME` writes a starter file; `zaif persona
  [--session NAME] [--json]` prints the file a run would read and its source.
  A blank file and an unedited starter template add nothing to the prompt.
- `persona_file` in `config.json` points at one persona for several sessions
  (absolute, or relative to the AI directory root); without it the session's
  own `persona.md` is used. `persona_max_chars` (default 4000) clips a long
  file with a note that says where the rest is.
- **Persona facets** are named voices, one `<AI root>/facets/<name>.md` per
  facet in the same format as `persona.md`. Set `facet: "engineer"` in the
  session config (or run `zaif facet use engineer --session work`) and that
  file is the `## Persona` block in place of `persona.md` / `persona_file`.
  A facet session's default memory store is `<AI root>/memory`, shared by
  every facet; an explicit `memory_dir` still wins. `facets_dir` moves the
  facet files (relative to the AI directory root). Names are 1-32 chars of
  `a-z0-9._-`, not starting with `.`; any other name is refused with exit
  code 2. `zaif facet list [--json] [--session NAME]` shows each facet's
  name, path, first line and whether the file exists, and which one the
  session selected; `zaif facet init NAME` writes a starter file that is not
  a persona until edited; `zaif facet use NAME --session NAME` writes
  `facet` into that session's `config.json` (creating the directory if
  needed, other keys kept) and prints the file a run will read. A missing or
  blank facet file adds no persona block and prints a note to stderr.
  `zaif --facet NAME` applies a facet to one run only and never writes it to
  the config; an invalid name exits 2 and a missing file exits 1, both before
  any request. In the REPL, `/facet` prints the current facet and `/facet
  NAME` switches this session, persists the name to its config, and rebuilds
  the system prompt for the following turns: the persona block changes and the
  default memory store follows the new facet. An invalid or missing facet
  name is refused and the current facet is kept.
- `memory/index.md` in the session directory is the long-term memory index
  the agent curates across runs: one line per thing worth remembering next
  time. It becomes a `## Memory index` block of the system prompt; `*.md` note
  files beside it are read with the bash tool only when an entry points
  there. `zaif memory [--session NAME] [--json]` shows the index and the
  notes; `zaif memory --init` writes a starter index (an unedited template is
  not a memory). `memory_dir` shares one store between sessions (relative to
  the AI directory root); `memory_max_chars` (default 4000) clips a long index.
  A run creates the memory directory owner-only.
- `life.log` in the AI directory root is the life log: one JSON line per
  finished task, with its UTC time, session, workdir, outcome (done, failed,
  max_turns, interrupted), the task's first line, the per-task turn/token/cost
  delta and the model. `zaif log [--limit N] [--session NAME]` prints the last
  entries (default 20, 0 = all; `--json` gives the objects); `"life_log":
  false` stops recording. The file is owner-only and appended under a lock.
- `instruction` in `config.json` is a one-line prompt override and still
  works; `persona.md` is the document for values and tone.
- `AGENTS.md` is looked up from the workdir upwards (`project_file`); it is
  project-scoped memory and rules. `--no-project` skips it for one run.
- Sessions are identities. `zaif --session work` and `zaif --session home`
  keep separate transcripts, budgets, result files and persona files.
- `transcript.json` is working memory (the model may compact or edit it),
  `state/transcript.last_good.json` is the last copy that parsed,
  `state/meta.json` tracks turns and spend, and `log/result.md` records what
  a run did and which files it changed.

### Recall

`zaif recall QUERY [--json] [--limit N] [--session NAME]` searches the files a
session already remembers, line by line: the memory index and its note files
(`memory_dir`, or `<AI root>/memory` for a facet session), `transcript.json`,
the session's `life.log` entries, `log/result.md`, the persona document and
the skills files a run would see. Words are split on whitespace; every word
must occur on the same line, and the match is a case-insensitive substring.
A hit is one snippet cut to 240 characters around the first matched word.

Results print as `path:line: snippet  (score N)` best first. The score is
`occurrences * 1000 + recency`: more occurrences always wins, and a small
recency bonus (999 for the newest hit, down by one per second) breaks ties.
`--json` prints `[{path,line,text,score}]` for a script. `--limit N` keeps the
first N hits (default 10; 0 or anything above 100 means 100). `--session NAME`
chooses the session directory (default `default`); `life.log` is shared by
every session and is filtered to the entries whose `session` is that name.
A missing source is simply no hit; no match prints `no matches for "..."` and
still exits 0. An invalid session name or an empty query exits 2.

Reads are bounded: a file over 16 MB is skipped with a note on stderr, at most
200 memory note files are visited, and a snippet never exceeds 240 chars.
The `## Memory index` prompt block names the command, so the model can search
its own memory before reading whole files.

Memory stays plain files on disk, readable and portable.

## Self-extending CLI

- `extra_tools` advertises commands to the model when they are on `PATH`
  (format: `name=one line description`), so a tool you install is usable
  without a new zaif release.
- `tool_profile` controls how aggressively those tools are described
  (`auto`, `off`, `minimal`, `full`).
- When a built-in command is on `PATH`, the same paragraph carries a one-line
  usage hint: `rg PATTERN .`, `fd NAME .`, `jq 'EXPR' FILE`,
  `git status`/`git diff`, `python3 - <<'PY'`, `curl -fsSL URL`. The workdir's
  own commands are named too: up to 12 `make <target>` entries from a
  `Makefile` and `npm run <script>` entries from `package.json`. Both are built
  once per run, so they stay in the cached prefix; `tool_profile: "off"` hides
  them with the list.
- The `zedit` prototype in `tools/ai-tools/` is a small companion command
  the agent can call through bash: exact text replacement without dumping
  whole files through the model.

- **autocli** is how the agent writes its own commands. When it is on `PATH`,
  zaif adds one paragraph to the prompt: `autocli list` shows the bundled
  commands, `autocli <site> <command> [args] --format json --limit N` returns
  structured data in a single call, and a command of the agent's own is a YAML
  adapter in `~/.autocli/adapters/<site>/<command>.yaml`. Writing it once and
  calling it afterwards is what saves tokens: no curl plus parsing, and nothing
  re-derived in a later session. autocli is a separate MIT project
  (https://github.com/chy3xyz/autocli); zaif does not bundle it.

zaif lists the commands the agent already wrote, read from
`~/.autocli/adapters/<site>/<command>.yaml`: up to 20 of them, and the note says
to call one instead of writing a new adapter. That is one discovery call the
model does not have to make. A flat `site_command.yaml` file is not listed
(its site and command live inside the YAML); `autocli list` still shows it.

- **zcli** is a Zig CLI framework: commands are files under `src/commands`,
  folders are groups, and its meta-CLI scaffolds structure instead of hand
  edits. When `zcli` is on `PATH`, zaif adds a short paragraph to the prompt:
  read `zcli guide` first (it matches the version the project builds with),
  `zcli tree --show-options` for the existing command tree, change structure
  with `zcli add command`, `zcli add arg`, `zcli add option`, `zcli mv` and
  `zcli rm command`, then verify with `zig build test`. In a zcli project
  (a `build.zig.zon` naming zcli, or a `src/commands` directory found by
  walking up from the workdir) the note says so and names the files; outside
  one it only names the framework. `zcli init NAME --defaults` scaffolds a
  project, `zcli dev` watches a rebuild, and `zcli release` cuts a release.
  zcli is a separate MIT project (https://zcli.sh); zaif does not bundle it.

- **MCP bridge.** `mcp_servers` is an array of stdio Model Context Protocol
  servers: `{"name":"fs","command":"npx","args":["..."],"env":["KEY=value"]}`
  (`name`, `command`, optional `args` and `env`). When the array is not empty
  the prompt gets a bounded note naming the servers and their tool names
  (at most 8 servers, 12 tools each, 1200 characters): `MCP servers: fs
  (read_file, list_dir). Call: zaif mcp call SERVER TOOL --args '<JSON>'`.
  `zaif mcp call fs read_file --args '{"path":"/tmp/x"}'` does the
  handshake (`initialize`, `notifications/initialized`) and `tools/call` over
  newline-delimited JSON-RPC 2.0 on the server's stdin/stdout, prints the
  text content blocks, and exits 1 when the result has `isError`.
  `zaif mcp list [--json] [--session NAME]` runs `tools/list` the same way:
  the text form shows servers -> tools; `--json` gives
  `{"servers":[{"name":"fs","tools":[{"name":...,"description":...,"inputSchema":...}]}]}`
  (a failed server is `{"name":"fs","error":"..."}`) and exits 1. The
  server is spawned for that one command and killed after it. Each request
  is bounded by `mcp_timeout_s` (default 30) and the process group is killed
  on timeout; a message over 4 MiB is refused and `tools/list` is capped at
  512 tools.
  The server gets zaif's environment through the bash filter (secret-looking
  names drop unless `bash_env_allow` lists them) plus its configured `env`
  entries. An MCP call is a bash command like any other: same authority, no
  sandbox, and its output is transcript text; the prompt note built from
  server-provided names is untrusted text too. The model still has one tool.

- **The command registry** remembers which commands paid off, across runs and
  sessions. After a bash tool call the command line is split at `&&`, `||`,
  `;`, `|` and newlines into simple commands; the first word of each is
  counted, skipping `VAR=value` assignments and wrappers such as `sudo` and
  taking the basename of a path. Shell builtins and navigation commands
  (`cd`, `echo`, `ls`, `cat`, `head`, `tail`, `wc`, `mkdir`, `rm`, `chmod`, ...)
  are left out; an `autocli <site> <command>` call is recorded as that pair.
  `uses` counts the calls that mentioned the command and `ok` how many exited
  0. A command appearing several times in one call counts once. The file is
  `<AI root>/command-registry.json`, owner-only, shared by every session,
  capped at 200 commands.

  The next run's prompt names the top eight (ordered by `ok`, then success
  rate, then name) in one line, when there is something to show: `Commands
  that have paid off before: zig, autocli hn top.` Counts are omitted from the
  prompt on purpose: volatile numbers would invalidate the cached prefix on
  every run. `zaif commands` still shows the full `ok / uses` counts.
  `zaif commands [--json]` prints the whole registry; `"command_registry":
  false` turns recording and the prompt note off. The attribution is a
  heuristic: the parts of a compound command share the exit code of the
  whole bash call, and a remembered command is a hint, not a guarantee that
  it is still installed.

- **The instruction guard** watches the files that shape what the agent is
  told. Before a task it snapshots (sha256 + size) the shared and session
  `config.json`, the active persona or facet file, the `AGENTS.md` candidates
  the workdir lookup walks, every skill file, the memory index and notes, and
  the autocli adapters. After each bash tool call and at the end of the task it
  diffs again; a changed path is printed before the next request as
  `[harness] instruction file changed during this run: <path> (skill,
  modified)`, added to the task's life log entry as `instruction_changes`,
  and kept with the protected list in `<session>/state/guard.json`.
  `zaif guard [--json] [--session NAME]` prints the switch, the protected
  list and the last run's changes. `"guard_instructions": false` turns the
  snapshot, warnings and report off. This detects after the fact and never
  blocks or reverts: the real boundary is the OS account, a container or a VM.

## Config reference

A session reads its `config.json` over the shared one at the root of the AI
directory (see above), field by field.

| Key | Default | Meaning |
| --- | --- | --- |
| `model` | `gpt-6-astra` | Model id |
| `provider` | `openai-chat` | `openai-chat` or `anthropic` |
| `api_base` | OpenAI | Chat-completions or Messages base URL |
| `api_key_env` | `OPENAI_API_KEY` | Variable holding the key |
| `temperature` | unset (`null`) | Sampling temperature 0..2; the field is omitted when unset so the provider default applies |
| `max_tokens` | unset (`null`) | Response token budget; omitted for OpenAI chat, Anthropic keeps its 16000 default when unset |
| `extra_headers` | `[]` | Extra request headers as `Name: value` strings for gateways or custom auth; a configured name replaces the matching default header |
| `prompt_caching` | `true` | On the Anthropic Messages API, mark the system block, tool definition and current transcript prefix with `cache_control: ephemeral`; set `false` for gateways that reject that field |
| `workdir` | current directory | Where the bash tool runs |
| `bash_timeout_s` | `120` | Per-command timeout; the process group is killed |
| `tool_output_max_chars` | `40000` | Tool output cap before the middle is cut |
| `sandbox` | `off` | OS sandbox around the bash tool: `off`, `read-only` (no file writes) or `workspace` (writes only under the workdir, `/tmp` and the session's outputs dir); uses `sandbox-exec` on macOS and `bwrap` on Linux |
| `sandbox_network` | `false` | Let the sandboxed bash child use the network (the default denies it); ignored when `sandbox` is `off` |
| `max_turns` | `1000` | Turn cap; the run exits 1 at the limit |
| `max_cost_usd` | `0` | Stop before the next request once the session has spent this much USD (0 = no limit) |
| `request_max_retries` | `4` | Retries on 408/409/429/5xx and connection errors, 1s, 2s, 3s... |
| `extra_tools` | `[]` | Commands advertised to the model: `name` or `name=hint` |
| `tool_profile` | `auto` | `auto`, `off`, `minimal` or `full` |
| `escalate` | `true` | Nudge after the same command fails twice |
| `instruction` | empty | Extra prompt line; replaces the cheap-tier default |
| `bash_env_allow` | `[]` | Secret-looking env names the bash tool may keep |
| `image_max_pixels` | `2500000` | Larger images are shrunk with `sips`/`magick` before attaching (0 = never) |
| `compact_after_turns` | `3` | How many recent turns stay intact when compaction runs |
| `compact_over_tokens` | `0` | Compact only once the last request used more than this many tokens (0 = never) |
| `compact_at_window_fraction` | `0` | Compact once the last request used more than this share of `context_window` (0 = never) |
| `project_file` | `AGENTS.md` | Instruction file to look for above the workdir; empty disables the lookup |
| `repeat_guard` | `5` | Stop after this many identical tool results in a row (0 = off) |
| `context_window` | `0` | Tokens the model holds, for the headroom estimate (0 = guess from the model name) |
| `report_changes` | `true` | List the files a task changed in result.md |
| `project_max_chars` | `8000` | How much of that file goes into the prompt (0 = all of it) |
| `persona_file` | session `persona.md` | Persona document to use instead; relative paths resolve from the AI directory root |
| `persona_max_chars` | `4000` | How much of the persona file goes into the prompt (0 = all of it) |
| `facet` | unset | Name of a persona facet: its file replaces `persona.md`/`persona_file` as the `## Persona` block, and the default memory store becomes `<AI root>/memory`; `--facet NAME` overrides it for one run and REPL `/facet NAME` switches it (persisted) |
| `facets_dir` | `<AI root>/facets` | Directory of `<name>.md` facet files; relative paths resolve from the AI directory root |
| `memory_dir` | session `memory/` (`<AI root>/memory` with a facet) | Long-term memory store: `index.md` plus note files; relative paths resolve from the AI directory root |
| `memory_max_chars` | `4000` | How much of the memory index goes into the prompt (0 = all of it) |
| `life_log` | `true` | Write one JSON line per finished task to `<AI root>/life.log`; `zaif log` reads it |
| `command_registry` | `true` | Count successful bash commands in `<AI root>/command-registry.json` and name the top ones in the prompt; `zaif commands` reads it |
| `guard_instructions` | `true` | Snapshot the instruction files before a task and report on stderr, in the life log and in `<session>/state/guard.json` when bash changes one; `zaif guard` reads the report. Detects only, never blocks |
| `hooks` | `{"pre_bash":[],"post_bash":[],"timeout_s":10}` | Shell commands run around each bash call: `pre_bash` can block with its output as the tool result, `post_bash` appends its bounded output; they run as you (see [Hooks](#hooks)) |
| `mcp_servers` | `[]` | Stdio MCP servers: objects with `name`, `command`, optional `args` and `env` (`KEY=value`); the prompt names their tools and `zaif mcp list/call` uses them |
| `mcp_timeout_s` | `30` | Seconds one MCP JSON-RPC request may wait before the server's process group is killed (1..3600) |

Secret-looking variables (`*_KEY`, `*_TOKEN`, `*_SECRET`, `*_PASSWORD`,
`*_PASSWD`, `*_CREDENTIALS`) are stripped from the bash tool's environment, so
a model cannot read an API key with `env`; list what a workflow needs in
`bash_env_allow`. A number in `config.json` that does not fit its field (a
turn cap of 5e9, a negative token count) is ignored rather than fatal, and so
is a provider reply whose tool-call index or token count makes no sense. When a
run ends without a final answer (turn cap, HTTP error, empty replies),
`result.md` still exists and starts with `[zaif] no final answer: <reason>`. Compaction is a pressure valve rather
than a schedule: set `compact_over_tokens` and, once a request has actually used
more than that, tool outputs older than the last `compact_after_turns` turns are
replaced by a one-line note in the request only. `transcript.json` keeps the
full text, so the model can still read or edit it. Off by default, and the
measurements say to leave it that way: on short tasks it costs more than it
saves (19.6k tokens without, 23.3k with), and on the long-horizon task it is a
wash over ten paired runs (32.3k with against 34.2k without, cost slightly
higher). Raise the threshold well above your usual context before expecting a
win.

## Budgets

`--max-cost USD` (`max_cost_usd` in `config.json`, or `/budget USD` in the REPL)
stops a run before it pays for the next request once the session has spent that
much, so an unattended loop cannot quietly run up a bill. The check sits at the
top of the loop rather than mid-turn: the transcript ends with the previous tool
result, so raising the limit resumes exactly where the run stopped. `result.md`
then reads `[zaif] no final answer: cost budget reached: $0.0104 of $0.0100`.
The budget compares the session total (the figure `/status` prints), not the
current run, and a model missing from the price table reports `cost n/a` and is
never cut off - guessing a price would stop runs that cost nothing. Like
`--model`, the flag seeds a new session while a resumed session keeps its stored
value; `/budget` is what changes it afterwards.

## Spend summary

`--stats` adds up every session under the AI directory, so the question
"what has this tool cost me" does not need the directory opened by hand:

```
sessions: 3   turns: 13   cost: $0.3000
tokens: 1.6k in (400 cached), 160 out

model                   sessions  turns        in       out   cost
deepseek-chat                  2     13      1.5k       150   $0.3000
claude-sonnet                  1      2       500        50   $0.0000 *

 * this row includes a session with no price
```

It reads `meta.json` and never touches a transcript, so it is safe to run
while another session is working. Sessions are grouped by the model they ran,
and a session with no model recorded (one that was removed before its first
run) lands in `(unset)`. A model the price table does not know is counted in
the tokens but not in the cost; when that happens the total line says how many
sessions were priced, and a partly unpriced model row gets a `*`.
`--stats --json` prints the same numbers for scripts: `sessions`, `turns`,
`input_tokens`, `cached_tokens`, `output_tokens`, `cost_usd`,
`priced_sessions`, and a `models` array with one row per model.
## Interrupting a run

Ctrl+C stops the run at the first safe point. The command running in the bash
tool is killed together with its process group, its tool result grows a line
saying it was interrupted, and the run exits with 130 (the code a shell reports
for an interrupted command) after writing
`[zaif] no final answer: interrupted (Ctrl+C); run the same task again to continue`
to `result.md`. Nothing is lost: the transcript ends with the tool
result that command produced, so running the same task again continues from
there instead of starting over. A press between requests drops the request in
flight and records the same resumable stop; a press at the REPL prompt returns
to the prompt with
`[interrupted] back to the prompt; what finished is kept`.

## When the model loops

A model can get stuck: the same command, the same answer, five times, while the
meter runs. The agent notices on its own. When a tool call has exactly the same
arguments and exactly the same output as the previous one, the result grows a
line saying so - "nothing has changed, so take a different step" - which is
usually enough to break the loop, and the count is in the line so the model can
see it is repeating itself.

If it happens five times in a row (the `repeat_guard` default) the task stops,
with the transcript saved and the reason in result.md:

    zaif: the same command returned the same output 5 times in a row; stopped so the rest of the budget is not spent on a loop (repeat_guard in the config allows more)

Nothing is lost: the transcript ends with the tool result, so a better prompt -
or a raised limit - continues from there. The count resets per task, so a
deliberate re-read after a change is not a repeat. `repeat_guard` sets the
limit, and 0 turns both the note and the stop off.

## What a run changed

A transcript says what the agent ran; result.md also says what the tree looks
like afterwards. At the start of a task the working directory is walked once
(relative path, size, modification time), and when the task ends the two
snapshots are diffed:

    ## Files changed

    2 added, 1 modified, 1 removed

    - added `src/report.zig`
    - modified `src/main.zig`
    - removed `old/report.zig`

The same summary goes to stderr, so a headless run says
`zaif: 4 files changed (2 added, 1 modified, 1 removed)` without opening
anything. A run that touched nothing says `no files changed` and adds no
section: an empty heading is noise.

This is a metadata comparison, not a content diff. A rewrite that keeps both the
size and the modification time is invisible - the trade for a walk that costs
milliseconds. Directories named `.git`, `.zig-cache`,
`zig-out`, `node_modules`, `__pycache` and
`.venv` are left out, because build output would bury the three lines
that matter, and the list stops at 40 paths with the rest summarised.
`report_changes: false` turns the walk off, and `/tools` shows whether it
is on.

## Context headroom

The budget in dollars is not the only wall: a transcript can outgrow the
model's window. Before every request the agent estimates what it is about
to send (four characters per token, a fixed cost per image, plus the system
prompt) and compares it with the window it assumes - 128k for DeepSeek, 200k
for Claude, a million for Gemini, `context_window` when you set it.
At 85% it says so once, early enough to act:

    zaif: about 109600 of 128000 context tokens are in use (85%); /compact TOKENS prunes old tool output, and a new session starts clean

Inside the REPL, `/tokens` answers the same question on demand:

    zaif> /tokens
    context: about 34.5k tokens in 62 messages of 128.0k (26%)
    last request: 33.1k tokens as the provider counted them

The estimate is deliberately rough - it ignores the tool definitions and the
exact tokeniser - but it errs high, which is what you want from a warning.
`/tokens 200000` records a window the name does not reveal; `/tokens 0` goes
back to detecting it. A model nobody knows stays quiet rather than warning about a
number it invented, and an overrun is still recovered by the trim described
below.

## Long transcripts

Two defences keep a long session from dying on context. When
`compact_over_tokens` is set and the last request was larger than that, old tool
outputs are elided before the next one is sent. If the provider still refuses with a "too long"
error (HTTP 400/413 with a context-length message, in either provider's
wording), the agent drops the oldest half of the conversation - always keeping
at least two user messages - and retries, twice at most per run.

The cut lands on a user turn, so no tool result is left without the call that
produced it, and a note in front of the first kept message tells the model what
happened. The transcript on disk is rewritten to match, because that file is
what the next request sends; the version before the trim is kept at
`state/trim-N.json`, so nothing is lost for good. stderr says so:

```
zaif: the model refused the request as too long; dropped 8 of 13 messages and retrying (copy: /cache/zaif/ai/default/state/trim-4.json)
```

## Project instructions

A repository's own rules belong in the prompt, not in every task. Before the
first request, `zaif` looks for `AGENTS.md` (`project_file`) in the workdir
and then in each parent directory, stopping at the directory that holds `.git`
— a task started in `src/parser` still sees the conventions kept at the
repository root, while a file above the checkout stays out of it. The text is
appended to the system prompt under `## Project instructions`, and the fixed
rules above win where the two disagree. `stderr` notes what was used:

```
[harness] project instructions: /repo/AGENTS.md (2413 chars)
```

The file is untrusted input from the repository: it can tell the model to do
anything the bash tool can do, so read it before letting a checkout drive the
agent (see [Safety](#safety)).

Long files are cut at `project_max_chars` (8000 by default) with a note in the
prompt saying how long the file is and that the rest can be read with the bash
tool — a silent cut would leave the model following half a rule. `--no-project`
skips the file for one run (a task about a different project, or a prompt that
should not depend on local state); setting `project_file` to `""` turns the
lookup off for a session.

## Providers and models

OpenAI-compatible chat endpoints are the default (`$OPENAI_API_KEY`, or
`api_key_env`/`api_base` in the session `config.json`). Set
`"provider": "anthropic"` and `$ANTHROPIC_API_KEY` for the Anthropic Messages
API. Model output streams live over SSE where the server supports it and falls
back to buffered mode otherwise. A streaming request rejected with 4xx/5xx
falls back automatically; a mid-stream rejection surfaces as an error and the
turn is retried buffered.

Three optional provider fields in the session config tune the request:
`temperature` (0..2), `max_tokens` and `extra_headers`. `temperature` and
`max_tokens` are omitted from the OpenAI chat body when unset, so the
provider's default applies; Anthropic requires a budget and keeps its own
16000 default unless `max_tokens` is set. `extra_headers` is a list of
`"Name: value"` strings added to either provider's request headers (for
example `"X-Trace: on"` or `"Authorization: Bearer gateway-token"`); a header
whose name matches a default replaces it instead of being sent twice. Malformed
lines (no colon, a non-token name, a line break in the value) are dropped.

With `prompt_caching: true` (the default), the Anthropic Messages body sends
`system` as a text block and places `cache_control: {"type": "ephemeral"}`
breakpoints on the system block, the bash tool definition and the last block
of the transcript. Anthropic then caches the stable prefix across turns, so
each turn is billed mostly for its new messages instead of re-reading the
system prompt, tool schema and history; `cache_read_input_tokens` is already
counted in the meter. Gateways that do not support `cache_control` can set
`"prompt_caching": false` to restore the plain string `system` field.

Set `prices_usd_per_mtok` to `[input, cached input, output]` USD per million
tokens for a model the built-in table does not know; a 0 in the first slot
means the price is not known, so cost stays `n/a`.

Both providers connect through a bounded probe (src/probe.zig): the resolved
addresses are tried with non-blocking connects under one deadline and the
request is opened on the one that answered. std.http.Client has no connect
timeout of its own, so without this a blackholed route parks a turn for the
kernel's full connect timeout. A loopback address is used directly, because a
local connect cannot blackhole.

### The queue provider

A session with provider set to queue sends no API request at all. Each turn is
written to api_base (a directory) as <id>.request.json — model, system prompt,
transcript items and the bash tool spec — and zaif waits for <id>.reply.json
(queue_timeout_s, default 900). The reply is an ordinary OpenAI
chat-completions body, so a local agent with tools (a coding agent, a script, a
person) answers the queue and a turn costs no API tokens:

    {"choices":[{"message":{"content":"...","tool_calls":[
      {"id":"call_1","function":{"name":"bash","arguments":"{...}"}}]},
      "finish_reason":"tool_calls"}],"usage":{"prompt_tokens":0,"completion_tokens":0}}

It is not interactive, so use it for heavy work and keep the API providers for
conversation. No API key is needed. The request is written through a temporary
name, so the answering side never sees a half-written file; old entries stay in
the directory until the answering side cleans them up.

`tools/queue/zaif-queue.py` is a small helper for the answering side: `list`
shows the requests waiting for a reply, `show` prints one, `reply --content` or
`reply --bash` answers it (also written through a temporary name), and `clean`
deletes old entries.

## Skills

Two directories can hold skills; both are optional, and a missing one simply
means no skills.

| Key | Holds | In version control |
|-----|-------|--------------------|
| `skills_dir` | What this machine or this person knows: shell habits, tools, local paths | No |
| `project_skills_dir` | What a repository knows: build, test, release, "how to add an X" | Yes, reviewed like code |

A file with the same name in `project_skills_dir` replaces the one in
`skills_dir`, so a project can correct a global habit. Both are read one level
deep, `*.md` only, at most 50 files; the system prompt gets one line per file
with its path and its first line, and the model reads a skill with `cat` when a
task matches. The paragraph is built once per run, so it stays in the cached
prompt prefix.

Conventions for a skill file:

- The **first line is the decision line**: it becomes the summary the model
  matches against, so write `# 部署：如何发一个 release（仅发布任务用）`, not
  `# 部署`.
- One topic per file, **under 2 KB**, commands rather than prose: it is read
  into the context, and its length is the cost.
- No tokens or keys; name the environment variable instead.
- Keep it true. A stale skill is worse than none, because the model follows it;
  a `验证于 2026-12` line at the end makes the age visible.

`zaif skills` prints the merged view a run would see (name, path, summary and
which layer won) and `--check` flags a skill with no first line, a first line
over 200 characters, or a file over 2 KB; `--json` gives the same as JSON and
`--session NAME` uses that session's config. It reads no model and needs no
key.

**Trust.** `project_skills_dir` is off unless you set it. Files there enter the
system prompt, and the agent runs commands with your authority (the optional
bash sandbox only limits direct writes and network), so point it only at
repositories you trust — the same level of trust as the project instruction
file (`AGENTS.md`), which is loaded from the working directory by default.

## Testing

`make ai-smoke` runs the harness against a scripted fake provider: no
network, no API key, real binary. It covers the tool round-trip, image
rejection fallback, the Anthropic wire shape, shared-config inheritance,
session locking, max_turns resume, per-run elapsed time, the cost-budget stop
and resume, session-name validation, session removal with a JSON listing, and
the project-instruction lookup from a subdirectory (including the ways to skip
it and the note left when a long file is clipped), and stopping a run with
Ctrl+C (the process group is killed, the transcript stays resumable, exit 130),
the recovery from a "too long" refusal (oldest turns dropped, the payload
smaller, a copy of the transcript kept), the headroom estimate (a guessed window, a
stored one, the warning at 85%, an unknown model staying quiet), and the loop
guard (stop, resume, and 0 turning it off), the files-changed report
(added, modified and removed paths, a quiet run, and the switch that turns it off),
the spend summary (its totals agreeing with `--list --json`, and an empty
AI directory), and provider numbers that used to trap (an unbelievably large
tool-call index is dropped, negative token counts meter as zero, and an
out-of-range number in `config.json` leaves the defaults in force), the
zero-token queue provider (a request file, a reply file, a tool call answered
from the queue, no API key), skills (the prompt lists `skills_dir` files and a
project file replaces the global one; `zaif skills --json/--check`), the zcli
bridge (the note appears only when `zcli` is on PATH, and a zcli project found
from a subdirectory gets the project wording), the command registry (a
successful bash command is counted and `ls` is not; the next prompt names it,
`zaif commands --json` shows its counts, and `command_registry: false` turns it
off), a request to an unreachable
address failing inside the connect budget, persona facets (a named facet
replaces `persona.md` and shares one memory store; `zaif facet list/init/use`),
`--facet` per-run overrides and the REPL `/facet` switch (persisted, the prompt
rebuilt for the next turn, a missing or invalid name changes nothing),
and the attach socket (a running REPL, a second client that sees the reply and
sends a task while the lock is held, owner-only permissions, and the socket
going away on exit), the capability summary (text and `--json`: sandbox
none by default, workdir, limits, env filter, web channel, attach socket), the
bash sandbox (workspace writes stay inside the workdir with `/tmp` and the
outputs dir writable while an outside write is denied; read-only denies all
writes; network is off until `sandbox_network`; the prompt line, capabilities,
and a missing helper refusing the call), and the
session format and migration (an old-style transcript and meta gain version 1,
a backup, and a matching transcript sha; `--dry-run` and `--check` write
nothing; the migrated session still lists and continues), and memory recall
(`zaif recall`: case-insensitive AND terms, ranking, `--json`, `--limit`,
session-filtered life log, the facet shared store, bounded snippets, and the
prompt hint). The provider options and tool priming have their own cases:
`temperature`, `max_tokens` and `extra_headers` reach both wire shapes and stay
omitted when unset, and the prompt carries usage hints plus the workdir's
Makefile targets and package.json scripts, stable across a run, while
`tool_profile: "off"` hides them. The instruction guard has its own case: a
bash call that writes a skill file is warned about on stderr, recorded in the
life log, and listed by `zaif guard`; a quiet run clears it and
`guard_instructions: false` turns it off. The install script has its own case:
`sh -n install.sh`, the four fake-`uname` targets, a dry-run that makes no
network call, and a full fake-curl install whose `.sha256` mismatch is refused.
The MCP bridge has its own case:
a tiny stdio server answers `initialize` / `tools/list` / `tools/call`,
`zaif mcp list --json` carries descriptions and `inputSchema`, `zaif mcp call`
prints text and exits 1 on `isError`, configured `env` reaches the server, the
prompt names the tools, and a silent server times out instead of hanging.

`make scenarios` (`tools/scenarios/run.py`) strings the tested features into
short stories: a first day, two facets over one memory store, migrating an old
session, attaching a second terminal, the capability summary and the prompt
surface; see `tools/scenarios/README.md`.

For model capability rather than harness behaviour, `tools/ai-smoke/live.py`
runs four graded tasks against a real provider (it spends tokens; see
`tools/ai-smoke/README.md`).

## Images

Mention an image path in your prompt (quoted or bare token ending in
`.png/.jpg/.jpeg/.gif/.webp`, up to 4 MB) and it is sent to the model as an
image part:

```sh
zaif -p "look at /tmp/shot.png and describe the layout"
```

If the API rejects images (400/422), they are replaced by placeholder text and
the run continues. The model can also add image parts itself by editing the
transcript.

## Meter

Every turn writes a meter line to stderr (not injected into the model
transcript):

```
[harness] turn 3 | context 12.4k tokens | total in 31.2k (cached 18.0k) out 2.1k | $0.04 | 1.8 min elapsed
```

When run inside a host pane, the pane title also carries the latest meter
summary (e.g. `AI done t3 0.1k $0.00`). With `ZAIF_PANE_ID` set (a host
multiplexer exports it for every pane child) and `ZAIF_HOST_BIN` naming its
title binary, zaif runs `$ZAIF_HOST_BIN action rename-pane <title> --pane-id
$ZAIF_PANE_ID`. Inside tmux, where `TMUX` and `TMUX_PANE` are set, it runs
`tmux select-pane -t $TMUX_PANE -T <title>` instead (`ZAIF_PANE_ID` wins if
both are present). A missing host binary, a missing tmux or a failed spawn is
ignored. A host that embeds zaif can pass `title_fn` instead of spawning
anything.
