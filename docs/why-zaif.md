# Why zaif

Most terminal agents are a chat window wired to a shell. When the session
ends the person is gone: a little project file, maybe a summary, and a clean
context window the next time. zaif starts from a different idea — **a session
is a continuous identity**. It keeps a transcript it can edit, a persona you
write, a memory index it curates, a life log of what it did, and a CLI that
grows new commands as you work.

This page is the argument for that bet, and an honest list of what it is not.

## An agent is a person, not a prompt

A session in zaif is a directory of plain files:

- `transcript.json` — the model's own transcript, writable by the model
- `persona.md` — your document of values, tone and standing instructions
- `<AI root>/facets/<name>.md` — named voices; every facet shares one
  `<AI root>/memory` store
- `memory/index.md` plus notes — the long-term memory the agent curates
- `life.log` — one JSON line per finished task, with project and outcome
- `log/result.md` — the result and the changed-file summary of a run

`zaif recall` searches all of it, with the transcript and the life log. And
`AGENTS.md` from the workdir is read as project instructions. The model can
read and curate these files — they are not hidden state behind an API.

Nothing is lost when the terminal closes. The next session is the same
person, with the same voice, memories and work.

## One tool is enough

zaif gives the model one tool: `bash -lc` in your workdir. Everything else —
reading files, editing, running tests, calling a script — is already there.
The transcript is a file the model can read and compact, so the context is
something the agent manages rather than a fixed window.

That keeps the harness small and legible: streaming SSE, a per-turn meter
(context, tokens, cost), budgets, compaction, a loop guard, images, and an
editable transcript. Tool profile tiers (`tool_profile`) and usage hints keep
the prompt small; the rest is a prompt.

## The terminal is the product

zaif is one static Zig binary (about 2.5 MB, no runtime) for macOS and Linux.
It works locally, over SSH, inside a pane, and in a browser tab through
`zaif web` — one PTY per session, a read-only token, a phone key bar.
A second terminal can `zaif attach --session NAME` to a running REPL, and the
pane title goes to a host pane or tmux. There is no server to run and no
account to create.

## A command line should grow

The CLI you have is not the limit of the CLI you can have:

- `extra_tools` advertises commands already on your `PATH`
- [autocli](https://github.com/chy3xyz/autocli) adapters let the agent write
  a command once; later sessions can call it
- the [zcli](https://zcli.sh) bridge tells the agent about a project's command
  tree, its guide and its structural commands
- the **command registry** counts which commands succeeded and names the top
  ones in the next prompt
- a stdio **MCP bridge** (`mcp_servers`, `zaif mcp list` / `zaif mcp call`)
  brings in Model Context Protocol servers — still through the one bash tool

Self-extension needs a boundary. The instruction guard snapshots the files
that shape the prompt (persona, `AGENTS.md`, skills, memory, config) and
reports a change; the capability model and an optional OS sandbox (Seatbelt
on macOS, bubblewrap on Linux) say what the bash tool may touch.

## Legible by design

- [docs/capabilities.md](capabilities.md) lists every limit with the line of
  code that enforces it
- the session format is a versioned contract with `zaif migrate` and backups
- `zaif export` / `zaif import` move a session as one tar.gz
- `zaif capabilities` prints the effective summary for a session
- state is plain JSON, owner-only (0600), no database, no telemetry
- the source is ~20k lines of Zig, MIT, no third-party runtime dependencies

## What zaif is not

zaif is not a hosted coding-agent platform, a team product, or a plugin
marketplace. It has one provider family of choice (OpenAI-compatible plus
Anthropic), one tool, and a small team's budget. It does not try to be a
superset of the large hosted harnesses: for many providers, deep MCP/skill
ecosystems and default OS sandboxes, those are better choices. See
[comparison.md](comparison.md).

## The bets

1. **Memory beats a long context window.** Curated files that persist across
   sessions are a better place for a person to live than a bigger context.
2. **Files beat databases.** Inspectable, portable, diffable, yours to edit.
3. **One tool beats a tool catalogue.** Bash is the universal interface; the
   rest belongs in the prompt and the transcript.
4. **The terminal is a home, not a fallback.** SSH, panes, attach, a browser.
5. **The CLI should be grown by its user.** The agent learns a command, the
   registry remembers it, the next prompt names it.
6. **Trust has to be legible.** Every limit, its enforcement point and its
   gaps are in a document you can read in five minutes.

## Try it and judge for yourself

```sh
curl -fsSL https://raw.githubusercontent.com/chy3xyz/zaif/main/install.sh | sh
export OPENAI_API_KEY=sk-...
zaif -p "explain this repository"
zaif --list
zaif capabilities
```

A five-minute tour is in the [README](../README.md#a-five-minute-tour); the
full handbook is [guide.md](guide.md).
