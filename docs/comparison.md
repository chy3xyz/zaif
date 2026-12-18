# How zaif compares

zaif is not a superset of the large terminal coding agents, and this page will
not pretend otherwise. It is a small, personal, terminal-native agent with a
different bet: a persistent identity, plain files you own, and a CLI that
grows. This page says where that fits, and where the other tools are the
better choice.

> Anything said about other tools is based on their public documentation as
> of December 2026 and will drift. Check their docs before deciding.

## The one-paragraph version

The field — Claude Code, Codex CLI, Gemini CLI, GitHub Copilot CLI, OpenCode,
Aider and friends — is strong: many providers, deep MCP and skills support,
OS sandboxes, IDE integrations, large teams and communities. If you want a
batteries-included, hosted coding harness, pick one of those. zaif is for the
person who lives in a terminal and wants an agent that *remembers* them: a
single static Zig binary, one bash tool, plain files for all state, a persona
and facets, a memory index, a life log, and a command line that grows.

## Side by side

| | zaif | a typical large terminal coding agent |
| --- | --- | --- |
| what it is | personal agent with a persistent identity | coding harness with a large feature surface |
| runtime | one static Zig binary (~2.5 MB), no runtime | Node, Python, Rust or Bun runtime |
| source | ~20k lines of Zig, MIT, no runtime dependencies | large codebases, often teams |
| loop | one tool: `bash -lc` in the workdir | a tool set: edit, read, grep, patch… |
| memory | transcript, persona, facets, memory index, life log, `zaif recall` | project instruction file + session logs |
| self-extension | extra_tools, autocli/zcli bridge, command registry, MCP bridge | plugins, MCP, skills |
| sandbox | opt-in `sandbox: workspace` / `read-only` (Seatbelt, bwrap) | often on by default with approval modes |
| providers | OpenAI-compatible + Anthropic | usually many, plus hosted subscriptions |
| browser terminal | built in (`zaif web`), shared PTY, read-only token, phone key bar | rare |
| attach a second terminal | yes (`zaif attach`) | rare |
| session format | versioned (v1), `zaif migrate`, export/import | varies |
| integrations | none required; CLI + files | IDE plugins, MCP servers, cloud features |

## Where zaif is worth a try

- You want the agent's memory to be **files you can read, diff and edit** —
  persona, memory index, transcript, life log — rather than a service's
  database.
- You want a **small binary** you can drop on a server over `scp` and run
  over SSH.
- You like the **one-tool** design: the model reads files, runs tests and
  edits with bash; the transcript is something it can manage.
- You want **named voices** (facets) sharing one memory store, and a
  one-command `zaif recall` over everything the agent remembers.
- You want the agent to get better at *your* command line: a command
  registry, autocli adapters, a zcli bridge, MCP servers.
- You care about **legibility**: every limit is written down in
  [capabilities.md](capabilities.md), with the line that enforces it.

## Where another tool is the better choice

- You need **many providers** or hosted subscriptions (Bedrock, Vertex,
  ChatGPT plans, local runtimes): choose one of the big harnesses.
- You rely on a **default OS sandbox and approval modes** on every command:
  zaif's sandbox is opt-in (`sandbox: workspace` or `read-only`) and is a
  bound on direct file writes and network for the bash child tree only.
- You want **deep MCP and skills ecosystems**: zaif's MCP bridge lists tools
  and calls them (`zaif mcp list` / `zaif mcp call`); a first-class MCP
  client with resources and prompts is not what this is.
- You need **IDE integration, hooks everywhere, sub-agents, plan modes, team
  features, cloud sync or compliance**: those are different products.
- You need a project with a **large community, frequent releases and a
  support contract**. zaif is a small, young, single-maintainer project.

## What zaif really is not

- Not a hosted service and not a wrapper around someone else's subscription:
  you bring your own API key or point `api_base` at an OpenAI-compatible
  endpoint.
- Not a multi-tenant system: one user, one machine, one AI directory.
- Not a plugin marketplace or a plugin runtime; there is no plugin ABI.
- Not a team product: there is no telemetry, no account and no cloud.

## It is early — and that is part of the offer

zaif is at 0.8.0 and moved fast. The session format is versioned and ships
with `zaif migrate`; sessions can be exported and imported; the capability
document is explicit about gaps (reads, process execution, and anything
outside the bash child tree are not confined). The source is MIT; the
tests — unit, smoke and six scenario stories — run on macOS and Linux on
every push. Read the code, try it on a scratch directory, and decide.

## Sources and further reading

- [README](../README.md) — the five-minute tour
- [docs/why-zaif.md](why-zaif.md) — the idea and the design bets
- [docs/capabilities.md](capabilities.md) — what the agent may do, and where
  each limit is enforced
- [docs/vision.md](vision.md) — the roadmap
- the official documentation of Claude Code, Codex CLI, Gemini CLI, GitHub
  Copilot CLI, OpenCode and Aider for their current features
