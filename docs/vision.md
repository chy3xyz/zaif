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
own browser terminal (`zaif web`). The REPL is a first-class mode: start it,
work for an hour, stop it with Ctrl+C, come back to the same session. A
second terminal can attach to the running REPL with `zaif attach --session
NAME` over an owner-only local socket and share its output and input.

### 2. FreeHand-style loop

One tool, an editable transcript, streaming, a meter. The model runs
`bash -lc` in a workdir; the transcript is a file the model can compact and
curate; every turn shows context size, tokens and cost; budgets stop a run
before it spends more than you allowed. This is deliberately small: a person
agent should be legible, not a swarm of hidden tools.

### 3. Digital life and persona memory

A session is an identity. The transcript, `meta.json`, `result.md` and the
project's `AGENTS.md` accumulate across runs. The persona file (`persona.md`
in the session directory) is the person's document of values, tone and
standing instructions, read into the system prompt; `instruction` is the
one-line version. The long-term memory index (`memory/index.md`) is the
agent-curated index of what it learned, with note files it reads on demand.
The direction:

- multiple persona facets (DID-style identities) that share one memory store
  but keep distinct voices, for people who work in more than one mode.

The life log (`<root>/life.log`) records what was done, for which project,
with which outcome: one JSON line per finished task.

Memory is plain files on disk, owner-only, because a person's agent should be
inspectable and portable, not locked in a database.

### 4. Self-extending CLI

The agent should be able to grow its own command surface:

- now: `extra_tools` advertises commands already on `PATH`; the `zedit`
  prototype is a small command the agent can keep using; and with
  [autocli](https://github.com/chy3xyz/autocli) on `PATH` the agent writes a command
  as a YAML adapter once and every later session can call it, with the ones it
  already wrote listed in the prompt,
- next: a zcli bridge, and a registry that remembers which commands paid off,
- later: safe capability boundaries so self-extension does not become
  self-modification of the agent's own trust model.

## What zaif is not

- Not a chat app with a terminal theme. The transcript is operational memory.
- Not a sandbox. The bash tool runs as the user; isolation is the container or
  account you chose, and the docs say so.
- Not a FreeHand clone. The interaction model is inspired by FreeHand; no code,
  assets or branding are used.

## Roadmap shape

1. **0.1 (shipped)** — extracted agent core, standalone CLI, sessions, persona
   instruction, budgets, smoke suite.
2. **0.2 (shipped)** — host integration: the meter title goes to the host
   pane, and `zaif web` serves the browser terminal (one PTY per session,
   shared by every browser on it, token and read-only channels). Still open
   from the original 0.2 plan: the persona file, the memory index and the
   `extra_tools` registry.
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
   note files, with `zaif memory [--init]`; and the life log: one JSON line per
   finished task in `life.log` (`zaif log`). `zaif attach --session NAME`
   connects a second terminal to the running REPL through an owner-only
   per-session Unix socket, the lock staying with the REPL.
5. **1.0** — stable session format, migration tools, packaging (macOS/Linux
   release artifacts), and a documented capability model. Still open:
   multiple persona facets and the zcli bridge.
