# zaif

[![release](https://img.shields.io/github/v/release/chy3xyz/zaif)](https://github.com/chy3xyz/zaif/releases)
[![ci](https://img.shields.io/github/actions/workflow/status/chy3xyz/zaif/ci.yml?branch=main&label=ci)](https://github.com/chy3xyz/zaif/actions/workflows/ci.yml)
[![license](https://img.shields.io/github/license/chy3xyz/zaif)](LICENSE)
[![zig](https://img.shields.io/badge/zig-0.17.1-f7a41d)](https://ziglang.org)

**A terminal-native personal agent that remembers who it is.**

One static Zig binary. One bash tool. A memory that outlives the session —
and a command line that grows while you work.

![zaif — a terminal-native AI coding agent with a memory](docs/social-preview.png)

Open source (MIT) · no telemetry · a single 2.5 MB binary for macOS and Linux ·
OpenAI-compatible + Anthropic

```sh
curl -fsSL https://raw.githubusercontent.com/chy3xyz/zaif/main/install.sh | sh
```

zaif lives where you already work: a shell, an SSH session, a tmux pane, or
its own browser terminal. It is not a chat box with a terminal theme — it is
a long-lived personal agent whose state is plain files on your disk.

[Website](https://chy3xyz.github.io/zaif/) · [Why zaif](#what-makes-zaif-different) · [Quick start](#quick-start) · [Tour](#a-five-minute-tour)
  · [Comparison](#how-it-compares) · [Documentation](#documentation) · [Install](#install) · [Status](#status)

## What makes zaif different

- **A persistent identity, not a chat log.** A session keeps a transcript it
  can edit, a `persona.md` you write, named persona *facets* that share one
  memory store, a `memory/index.md` the agent curates, and a `life.log` of
  every finished task. `zaif recall` searches all of it.
- **One tool, no ceremony.** `bash -lc` in your workdir; everything else is a
  file. Streaming output, a live meter (context, tokens, cost), budgets,
  compaction, a loop guard, images.
- **A CLI that grows.** `extra_tools`, autocli adapters, a zcli bridge, an MCP
  bridge, and a command registry that remembers which commands paid off and
  puts them in the next prompt.
- **A capability model you can read.** Every limit is in
  [docs/capabilities.md](docs/capabilities.md) with where it is enforced. An
  optional OS sandbox (`sandbox: workspace` / `read-only`: Seatbelt on macOS,
  bubblewrap on Linux) wraps the bash tool; hooks add your own rules.
- **Everything is yours.** Plain JSON files (0600), a versioned session
  format with `zaif migrate`, `zaif export` / `zaif import`, no database, no
  required service, no runtime.

## Quick start

```sh
curl -fsSL https://raw.githubusercontent.com/chy3xyz/zaif/main/install.sh | sh

export OPENAI_API_KEY=sk-...
zaif -p "find the failing test and fix it"   # one task, then exit
zaif                                         # interactive REPL
zaif --list                                  # sessions
zaif --stats                                 # spend across sessions
```

Any OpenAI-compatible endpoint works with `api_base`; for Anthropic set
`"provider": "anthropic"` in the session config and `ANTHROPIC_API_KEY`. A
local model behind an OpenAI-compatible server works the same way.

Config lives in JSON under the AI directory (`~/.cache/zaif/ai` by default,
`ZAIF_AI_DIR` overrides it): `<root>/config.json` is the shared default and
`<root>/<session>/config.json` is the session's own. Every key is described
in [docs/guide.md](docs/guide.md#config-reference).

## A five-minute tour

### 1. A persona you write, facets you switch

```sh
zaif persona --init                  # write a starter persona.md for this session
zaif facet init engineer             # a named voice: <AI root>/facets/engineer.md
zaif facet use engineer              # this session now speaks as engineer
zaif --facet critic -p "review it"   # one run only, not saved
```

In the REPL, `/facet engineer` switches on the spot and rebuilds the prompt.
Every facet shares `<AI root>/memory`, so your memories follow you between
voices. `zaif --facet NAME` overrides the session for a single run.

### 2. Memory that outlives the session

```sh
zaif memory --init                  # the long-term memory index the agent curates
zaif log --json --limit 5           # what it did, for which project, how it went
zaif recall "the flaky auth test"   # ranked snippets: memory, transcript, life log…
zaif --list                         # one session is one identity
```

The transcript, `meta.json`, `result.md` and your project's `AGENTS.md` are
files the model can read and curate. `zaif recall` searches memory, notes,
transcript, `life.log`, results, persona and skills — case-insensitive, all
terms on one line, ranked by hits and recency.

### 3. A command line that grows

- `extra_tools` advertises commands already on your `PATH`.
- [autocli](https://github.com/chy3xyz/autocli) adapters: the agent writes a
  command once and every later session can call it.
- The [zcli](https://zcli.sh) bridge: the prompt knows the project's command tree.
- The **command registry** counts what succeeded and names the top commands
  in the next prompt (`zaif commands`).
- **MCP**: `mcp_servers` plugs in stdio MCP servers, called through the same
  one bash tool — `zaif mcp list`, `zaif mcp call SERVER TOOL --args '{...}'`.

### 4. Reaching further — safely

- `sandbox: "workspace"` limits bash writes to the workdir, `/tmp` and the
  session outputs; `"read-only"` denies writes; `sandbox_network` opens the
  network. A missing helper fails closed — the command is not run unsandboxed.
- `hooks`: your own shell commands before and after each bash call; a non-zero
  `pre_bash` blocks the command.
- The instruction guard snapshots the files that shape the prompt (persona,
  `AGENTS.md`, skills, memory, config) and warns when a run changes one.
- `zaif capabilities` prints a session's effective limits and authority.

### 5. Your terminal, everywhere

- `zaif attach --session NAME` attaches a second terminal to a running REPL.
- `zaif web --session NAME --up` gives you a browser terminal (shared PTY,
  read-only tokens, a phone key bar).
- Pane titles go to a host pane or tmux; the browser page works over bare SSH.
- `zaif export` / `zaif import` move a session between machines as one tar.gz.

## How it compares

zaif is deliberately small: about 20k lines of Zig, no third-party runtime, a
single bash tool, and plain files for all of its state. It does not try to be
a superset of the large hosted coding agents — for a battery-included harness
with many providers, plugins and team features, use one of those.

| | zaif | a typical terminal coding agent |
| --- | --- | --- |
| shape | one static Zig binary (~2.5 MB), no runtime | Node / Python / Rust runtime |
| model for the loop | one tool: `bash -lc` in the workdir | a tool set: edit, read, grep, patch… |
| memory | persona + facets + memory index + life log + `zaif recall` | project instructions + session logs |
| self-extension | command registry, autocli / zcli bridge, stdio MCP bridge | plugins, MCP, skills |
| sandbox | opt-in `sandbox: workspace` / `read-only` (Seatbelt / bwrap) | often on by default |
| providers | OpenAI-compatible + Anthropic | typically many more |
| browser terminal | built in (`zaif web`), phone key bar, attach | rare |

[docs/comparison.md](docs/comparison.md) has the longer, honest version.

**Is zaif for you?** Yes, if you live in a terminal, want an agent that
remembers you, and like owning its state in plain files. No, if you need the
broad integration surface and defaults of a large hosted harness — those
tools are good, and they are a different bet.

## Documentation

| Read | What it is |
| --- | --- |
| [docs/guide.md](docs/guide.md) | the handbook: command reference, config, budgets, providers, skills, testing |
| [docs/architecture.md](docs/architecture.md) | the module map, process and thread model, state ownership and where to add code |
| [docs/capabilities.md](docs/capabilities.md) | the capability model: what the agent may do and where each limit is enforced |
| [docs/why-zaif.md](docs/why-zaif.md) | the idea behind zaif, and the design bets |
| [docs/comparison.md](docs/comparison.md) | how zaif compares with other terminal agents |
| [docs/session-format.md](docs/session-format.md) | the versioned session format (v1) and migration |
| [docs/web.md](docs/web.md) | the browser terminal gateway |
| [docs/vision.md](docs/vision.md) | the roadmap and direction |
| [docs/sleep.md](docs/sleep.md) | a design note (not implemented): sleep-time consolidation of memory between days |
| [CHANGELOG.md](CHANGELOG.md) | what shipped in each release |
| [AGENTS.md](AGENTS.md) | the code map and contributor notes |

## Install

The installer resolves the latest release, verifies its SHA-256 and puts the
binary in `~/.local/bin` (`--dir DIR` changes that; `--version TAG` pins the
release; `--dry-run` and `--print-target` need no network):

```sh
curl -fsSL https://raw.githubusercontent.com/chy3xyz/zaif/main/install.sh | sh
```

Prebuilt archives for macOS (arm64, x86_64) and Linux (x86_64, aarch64, musl)
with `.sha256` files and a combined `SHA256SUMS` sit on the
[releases page](https://github.com/chy3xyz/zaif/releases).

| Platform | `uname -s` / `uname -m` | Archive target |
| --- | --- | --- |
| macOS, Apple silicon | `Darwin` / `arm64` | `aarch64-macos` |
| macOS, Intel | `Darwin` / `x86_64` | `x86_64-macos` |
| Linux, x86_64 | `Linux` / `x86_64` | `x86_64-linux-musl` |
| Linux, arm64 | `Linux` / `aarch64` | `aarch64-linux-musl` |

The long form is in [docs/guide.md#install](docs/guide.md#install); building
from source needs Zig 0.17.1:

```sh
git clone https://github.com/chy3xyz/zaif.git
cd zaif
zig build -Doptimize=ReleaseSafe
install -m755 zig-out/bin/zaif ~/.local/bin/zaif
```

## Status

zaif is at **0.9.0** (December 2026). The 1.0 scope is shipped: the agent
loop, versioned sessions, persona and memory, the self-extending CLI, a
browser terminal, attach, the capability model, hooks, a bash sandbox and an
MCP bridge. The next items are listed in [docs/vision.md](docs/vision.md) and
the per-release history in [CHANGELOG.md](CHANGELOG.md).

Quality gates on every push: formatting, 226 unit tests, 55 offline smoke
cases (about 600 checks) and a six-story scenario suite on macOS and Linux.

## Contributing

Issues and pull requests are welcome. Start with [CONTRIBUTING.md](CONTRIBUTING.md)
for the build, the tests (`make ci`) and the code map; report a vulnerability
through [SECURITY.md](SECURITY.md); the community rules are in
[CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md).

## Credits and license

[MIT](LICENSE) © 2026 chy3xyz. Third-party components and their licences are
in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) and [LICENSES/](LICENSES);
thanks are in [CREDITS.md](CREDITS.md).
