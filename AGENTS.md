# AGENTS.md

Instructions for anyone (human or AI) changing this repository. It is short on
purpose: the code and `docs/guide.md` explain how zaif works, this file
explains how to change it without breaking what is already there.

## Ground rules

- Zig **0.17.x** (`minimum_zig_version` in `build.zig.zon`). macOS and Linux.
- Build: `make build` (or `zig build`). Unit tests: `make test`. The full
  gate is **`make ci`** — formatting, unit tests and the offline smoke suite
  against a fake provider. Run it before saying a change is done.
- `make live` spends real tokens; it is a manual check, never part of CI.
- The tree is `zig fmt` clean. Format the files you touch; a formatting-only
  change should be its own commit.
- One topic per commit, imperative subject, and say in the body what changed,
  why, and how it was tested (the commands you ran).

Start with [docs/architecture.md](docs/architecture.md): it maps the modules,
the processes and threads, the state layout and where a new subcommand goes.

## Layout

| Path | What |
| --- | --- |
| `src/agent.zig` (facade) + `src/agent/*.zig` | the agent core: turn loop, sessions, transcript, prompt assembly, compaction, images, result and life log; `src/agent/` is mapped in docs/architecture.md |
| `src/probe.zig` | bounded connect: non-blocking connect under one deadline, the request goes out on the address that answered; keeps SNI on the real host name |
| `src/queue.zig` | the zero-token `queue` provider: request and reply files in `api_base`, no API call |
| `src/skills.zig` | `zaif skills`: the merged skills view and the file checks |
| `src/persona.zig` | the persona file: path resolution, loading and clipping, and `zaif persona` |
| `src/facet.zig` | persona facets: `<root>/facets/<name>.md` name validation, path, listing, and `zaif facet list/init/use`; `--facet` and REPL `/facet` switching use the same helpers |
| `src/memory.zig` | the long-term memory index: `memory/index.md`, note listing, and `zaif memory` |
| `src/recall.zig` | `zaif recall`: bounded, ranked line search across the memory index and notes, transcript, life log, result.md, persona and skills |
| `src/lifelog.zig` | the life log: one JSON line per finished task in `<root>/life.log`, and `zaif log` |
| `src/registry.zig` | the command registry: which shell commands succeeded across runs (`<root>/command-registry.json`), the prompt note and `zaif commands` |
| `src/zcli.zig` | the zcli bridge: zcli on PATH and whether the workdir is a zcli project |
| `src/attach.zig` | `zaif attach`: the per-session Unix socket a REPL serves, and the client relay into it |
| `src/host.zig` | the host pane title command: a host pane via `ZAIF_PANE_ID` + `ZAIF_HOST_BIN`, tmux via `TMUX`/`TMUX_PANE`; builds the argv and spawns it |
| `src/sandbox.zig` | the optional bash sandbox: mode parsing, the macOS seatbelt profile and argv, the Linux bubblewrap argv, the prompt line and the capability fields |
| `src/capabilities.zig` | the effective capability summary and `zaif capabilities` |
| `src/guard.zig` | the instruction guard: sha256 snapshots of the instruction sources, change warnings, the life-log field, `state/guard.json` and `zaif guard` |
| `src/hooks.zig` | hooks: user shell commands around the bash tool (a `pre_bash` hook can block with its output, `post_bash` appends output), their environment, timeout and output bound |
| `src/session.zig` | the session format: path layout, transcript and meta load/save, format version checks |
| `src/migrate.zig` | `zaif migrate`: upgrades session JSON to the current format, with backups, `--dry-run` and `--check` |
| `src/export.zig` | `zaif export` / `zaif import`: the tar.gz session archive, manifest, validation and restore |
| `src/prompt.zig` | system prompt assembly, tool advertising and usage hints, project command priming (`Makefile` targets, `package.json` scripts), the skills paragraphs (`skills_dir`, `project_skills_dir`), the zcli note |
| `src/mcp.zig` | the MCP bridge: a stdio JSON-RPC client (`initialize` -> `notifications/initialized` -> `tools/list` / `tools/call`), `zaif mcp list/call`, and the bounded prompt note |
| `src/main.zig` | the CLI: argument parsing and the `zaif web` entry point |
| `src/web/` | the browser gateway: HTTP, WebSocket, tokens, the page and xterm.js, the shared PTY |
| `tools/ai-smoke/` | the offline smoke suite (`run.py`) and the fake provider |
| `tools/queue/` | `zaif-queue.py`, the answering side of the queue provider |
| `docs/` | guide, session format (`session-format.md`), web gateway, the capability model (`docs/capabilities.md`), product vision |
| `packaging/` | nginx, systemd and launchd templates for the gateway, the Homebrew formula template (`homebrew/zaif.rb`) |
| `.github/workflows/release.yml`, `tools/release.sh` | tagged release archives: ReleaseSafe tarballs for the four targets, `.sha256` files, `make dist` |
| `install.sh` | the POSIX installer: target detection, latest tag from the `releases/latest` redirect or `--version`, sha256 check, install to `~/.local/bin` or `--dir`; `--dry-run` and `--print-target` |
| `CHANGELOG.md` | one section per tagged release, newest first, linked to the release page |
| `.github/ISSUE_TEMPLATE/` | bug report and feature request issue templates |

## Tests: make sure they actually run

Zig only collects `test` blocks from a test target's root file and from files
reachable through a `test` block. A unit test in an imported file that is not
registered **does not run and does not even compile**. Register it here:

| Module | Where to register |
| --- | --- |
| `src/*.zig` (agent core) | the `test { _ = @import("..."); }` block at the end of `src/agent.zig` |
| `src/web/*.zig` | the `comptime { _ = @import("..."); }` block in `src/web/mod.zig` |
| a stand-alone module | add a test root in `build.zig` (`b.addTest` with its own module) |

Verify by breaking the assertion: change an expected value, run `zig build
test`, confirm the new test fails, then restore it. A test that has never
failed has never run.

Behaviour that needs the real binary belongs in `tools/ai-smoke/run.py` (it
runs against a scripted provider, with no network and no key). Add the case to
`CASES` and to the list at the top of the file.

## Coding rules

1. **Validate at the boundary.** Terminal bytes, page messages, HTTP requests,
   tokens and session names are untrusted: clamp sizes, reject names that could
   escape a directory, and never `@panic` or `unreachable` on input that came
   from a browser, a model or a file.
2. **Errors that write user data are propagated** (transcript, config, session
   metadata, token files). Cleanup paths may ignore an error when a comment
   says why.
3. **Secrets are files with 0600 in a 0700 directory** (tokens under
   `<cache>/zaif/web/tokens/`). Never log a token, an API key or file contents
   that may hold secrets.
4. **Threads and locks.** In `src/web/terminal.zig` the order is hub ->
   terminal -> pty / subscriber write, a terminal is only torn down by the
   thread that removes it from the hub while holding the hub lock, and a stream
   has one writer at a time (its `write_mutex`). In `src/web/pty.zig` nothing
   may allocate after `forkpty`: build the path, argv and environment in the
   parent and `execve` in the child.
5. **No new third-party dependency** without a decision. Anything bundled is
   listed in `THIRD_PARTY_NOTICES.md` with its text under `LICENSES/`.
6. **English** comments and user-facing strings.

## What zaif is not

By default the bash tool is not sandboxed: it runs as the user. The optional
`sandbox` mode adds an OS file-write and network boundary for the bash child
and its descendants (see `docs/capabilities.md`); it does not cover reads,
process execution or other processes acting for the command, and it is not a
full security sandbox. Do not claim more than that in docs or in a release
note.
