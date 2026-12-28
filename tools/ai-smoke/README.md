# zaif smoke tests

Two layers, both run against the real `zaif` binary:

- `run.py` - offline and deterministic. A scripted fake provider
  (`fake_server.py`) answers OpenAI chat-completions and Anthropic Messages
  requests, so the whole tool loop is exercised without a network or an API
  key. This is what `make ai-smoke` runs.
- `live.py` - optional, spends real tokens. Four graded tasks against a real
  provider, used to measure model capability rather than harness behaviour.

## Layout

`run.py` is the CLI entry: argument parsing, the `CASES` registry, the run loop
and `--keep` cleanup. The rest is a small package next to it:

- `harness.py` - shared state and helpers: `Env`, `start_server`,
  `requests_of`, `system_text`, `check`, the case timeout and the server list.
- `cases_loop.py` - the turn loop, provider wire shapes, context and interrupts.
- `cases_prompt.py` - prompt options, tool priming, hooks, MCP, autocli, zcli and skills.
- `cases_sessions.py` - sessions, state, migration, export and the REPL.
- `cases_memory.py` - persona, facets, memory, recall, life log and commands.
- `cases_web.py` - the browser gateway, host titles, attach and capabilities.
- `cases_guard.py` - the bash sandbox, the instruction guard, release and install.

Each case module's docstring lists its cases. `tools/scenarios/run.py` loads
`run.py` by path and reuses its `Env` and request helpers.

## Offline checks (`make ai-smoke`)

| case | what it guards |
| --- | --- |
| basic | tool call executes, bash output returns to the model, transcript roles, `result.md` + meter line, system prompt free of session paths, session paths reach bash via env vars |
| image | a provider rejecting an image is stripped, the turn is retried, the run still succeeds |
| anthropic | `/v1/messages` wire shape: `x-api-key`, `anthropic-version`, top-level `system`, `tool_use` answered with `tool_result` |
| tools | extra_tools from the config are advertised only when the command really exists on PATH |
| escalate | the same command failing twice adds one harness nudge; successes and unrelated failures stay quiet |
| compact | a context threshold elides old tool output, and no threshold never does |
| resize | an oversized image is shrunk when a system image tool exists, or reported as sent unchanged |
| repl | REPL `/tools` reports the profile and tools, and `/compact` persists a threshold |
| zedit | the `tools/ai-tools/test_zedit.py` unit tests pass |
| tier | `auto` keeps the list only, `full` adds the edit nudge, `off` hides the list |
| budget | `--max-cost` stops before the next request, records the spend and a raised limit resumes the session |
| context | `/tokens` shows and stores the context window; a squeezed window warns; an unknown window is admitted |
| overflow | a "too long" rejection drops the oldest turns and retries once |
| repeat | the loop guard stops a repeated tool output, notes it and can be turned off; raising the guard resumes |
| interrupt | Ctrl+C kills the running command, keeps the transcript, exits 130 |
| probe | a request to a blackholed address fails inside the connect budget instead of parking |
| queue | provider `queue`: no API key, a request file and a reply file answer the turn, a queued tool call runs in the workdir, zero tokens |
| autocli | the prompt notes autocli only when it is on PATH, and lists adapter commands the agent already wrote |
| zcli | the prompt notes zcli only when it is on PATH, and uses the project wording (zcli guide, zcli tree, src/commands) in a zcli project |
| skills | `skills_dir` files reach the prompt, a project file replaces the global one, `zaif skills --json/--check` |
| provider-options | `temperature`, `max_tokens` and `extra_headers` reach the OpenAI chat and Anthropic Messages bodies; unset fields are omitted and Anthropic keeps its 16000 default |
| tool-priming | one-line usage hints for installed built-ins and Makefile targets / package.json scripts reach the prompt, are identical across a run, and `tool_profile: off` hides them |
| hooks | `pre_bash` blocks a command with its output as the tool result; `post_bash` appends output and sees `ZAIF_EXIT`/`ZAIF_ELAPSED_MS`; hook env vars do not leak into bash; a hanging hook is killed at `timeout_s` |
| mcp | a tiny stdio MCP server (`fake_mcp.py`): `zaif mcp list [--json]` shows servers -> tools with inputSchema, `zaif mcp call` prints text and exits 1 on isError, env entries reach the server, the prompt note names the tools, and a silent server times out instead of hanging |
| config | a new session inherits the shared config at the root of the AI directory and persists the merged copy |
| list | `zaif --list` shows each session's model and turn count |
| lock | a second process on the same session exits 1 with "busy" instead of corrupting state |
| resume | `max_turns` truncation exits 1 and the next run continues the same transcript |
| elapsed | a resumed run reports its own duration, not the age of the session |
| session-name | a session name that would escape the AI directory is rejected |
| session-rm | `--list --json` shape, then `--rm` busy, missing, traversal and removal |
| project | AGENTS.md reaches the prompt from a subdirectory, and how to skip it |
| changes | `result.md` lists the files a task added, modified and removed |
| stats | `--stats` and `--stats --json` agree with `--list --json` |
| bad-numbers | absurd tool indexes and negative usage counts are neutralised |
| session-perms | session files are owner-only; a lock that cannot be opened is not ignored |
| big-output | a megabyte-sized command output is trimmed without reading it whole |
| migrate | an old-style session gains `version: 1` in transcript and meta, a backup and a matching transcript sha; `--dry-run` and `--check` write nothing, the session still lists and runs |
| export | a session archive round-trips into a new AI directory, `--list` sees it and a run continues; collision/--force, `--session` rename, `--all`, and traversal rejection |
| repl-new | a session that has never run opens the REPL instead of refusing |
| persona | `persona.md` and `persona_file` reach the system prompt; `zaif persona [--json] [--init]` |
| facet | a named facet replaces `persona.md` in the prompt and shares `<ai>/memory`; `zaif facet list --json`, `init`, `use` |
| facet-switch | `--facet NAME` overrides one run only and is not saved; REPL `/facet [NAME]` prints, persists and rebuilds the prompt (persona and shared memory) on the next turn; invalid or missing names change nothing |
| memory | the memory index and its note names reach the prompt; `memory_dir` overrides; `zaif memory [--json] [--init]` |
| recall | `zaif recall`: ranked snippets over memory, notes, transcript, life log and result.md; case-insensitive AND terms, `--json`, `--limit`, `--session`, the shared facet store, bounded snippets |
| log | the life log gets one JSON line per finished task; `zaif log [--json] [--limit] [--session]`; `life_log: false` stops it |
| commands | the command registry counts successful bash commands across runs (not `ls`), names the top ones in the next prompt, `zaif commands [--json]` prints it, `command_registry: false` stops both |
| web | the browser gateway: page, assets, token gating, browser sharing, read-only tokens and a terminal over a WebSocket |
| host | tmux `select-pane` and the `ZAIF_HOST_BIN` rename-pane protocol get the pane id and the meter title; `ZAIF_PANE_ID` wins over tmux |
| attach | a running REPL serves an owner-only socket; a second CLI attaches while the lock is held, sees the reply, sends a task; Ctrl+D detaches and the socket goes away on exit |
| capabilities | `zaif capabilities`: the effective summary in text and `--json` (sandbox none, workdir, limits, env filter, web channel, attach socket) |
| sandbox | bash sandbox: `workspace` writes inside the workdir and not outside it, `read-only` denies writes, the prompt line and the capability summary name the mode, network is off by default and `sandbox_network: true` allows it, a missing helper refuses the call (skipped without sandbox-exec/bwrap) |
| guard | the instruction guard: a bash call that writes a skill file warns on stderr, lands in the life log and `zaif guard --json`, a quiet run clears it, and `guard_instructions: false` turns it off |
| release | `tools/release.sh` packages the named target with the binary and the three docs, passes ReleaseSafe/target/version to zig, and writes a matching `.sha256` |
| install | `install.sh` passes `sh -n`, detects the target for the four fake-`uname` hosts, prints the right asset/URL in `--dry-run` without the network, and installs from a fake curl only after the sha256 matches |

Requirements: `python3`, and a built binary at `zig-out/bin/zaif`
(`make ai-smoke` builds it). Scratch state goes to a temp directory and is
removed on success; `--keep` keeps it, `run.py basic` runs one case.

## A/B with repeats

`ab.py` runs the live tasks N times per arm with fresh fixtures and reports
pass rate, turns and tokens as mean and standard deviation, plus how often the
optional command was actually used. Arms: `bash` (today), `zedit` (auto
profile), `zedit-minimal` and `zedit-full` to compare priming directly, and
`zedit-noesc` to compare with the failure nudge switched off.

```sh
DEEPSEEK_KEY=... python3 tools/ai-smoke/ab.py --repeats 5
```

The task set now has two halves: the original five quick tasks, and three
harder ones (a keyword-only signature change across six files, three bugs in
one module, and a 500 line file that needs a minimal diff). `--tasks` picks
either subset; `--repeats` controls the sample.

`router` is a third arm: run the cheap model first, and on failure continue the
same session and workdir with `ROUTER_MODEL` (default `deepseek-v4-pro`),
counting both attempts. `--config '{"max_turns": 6}'` and friends are merged
into every session config, which is how cost caps get measured.
## Live evaluation (`live.py`)

```sh
DEEPSEEK_KEY=... ZAIF_AI_LIVE=1 AI_MODEL=deepseek-chat \
AI_API_BASE=https://api.deepseek.com/v1 python3 tools/ai-smoke/live.py
```

Environment: `AI_MODEL`, `AI_API_BASE`, `AI_KEY_ENV` (name of the key
variable), `AI_PROVIDER` (`openai-chat` by default, `anthropic` for the
Messages API), `ZAIF_BIN` to test another build.

The four tasks are graded by `live.py` itself - a failing test suite, a CSV
aggregation with a decoy row, a script with a typo, and a cross-file rename -
so a model that claims success without doing the work is scored as a failure.
It prints a per-task table, writes `report.md` in the scratch directory, and
exits non-zero if any task fails. A full run costs a few cents on a small
model.
