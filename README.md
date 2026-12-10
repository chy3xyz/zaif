# zaif

A terminal-based personal AI agent, built in Zig.

zaif is the agent that used to live inside zeg as
`zeg ai`, extracted into its own project. The model gets one bash tool, keeps
an editable transcript, and every turn ends with a meter line showing context,
tokens and cost. The design follows FreeHand's one-agent-one-transcript model;
the implementation is original Zig and shares no code with FreeHand.

- **One binary, no runtime.** Zig 0.17, macOS and Linux, no Python/Node/UV.
- **One tool.** `bash -lc` in the workdir. The transcript is the memory.
- **Two providers.** OpenAI-compatible chat and the Anthropic Messages API,
  streaming SSE with a buffered fallback.
- **Budget aware.** `--max-cost`, per-turn meter, spend summary across sessions.
- **Resumable.** Sessions, transcript compaction, project instructions
  (`AGENTS.md`), image inputs, and a REPL that survives Ctrl+C.

## Relationship to zeg

zaif was extracted from zeg's `src/ai/` and kept the agent behaviour. It runs
standalone and does not need zeg, a session socket, or a terminal multiplexer.
If `zaif` is on PATH, zeg's `zeg ai` command launches it with the same
arguments and forwards the exit status; `Ctrl+a` in a zeg session opens a
zaif REPL pane. The optional `ZAIF_PANE_ID`/`ZEG_PANE_ID` hook still updates a
zeg pane title through `zeg action`.

## Requirements

- Zig 0.17.x
- macOS (arm64/x86_64) or Linux (glibc/musl)
- An API key for an OpenAI-compatible endpoint (`OPENAI_API_KEY`, default) or
  Anthropic (`ANTHROPIC_API_KEY`, set `"provider": "anthropic"` in a session
  config)

## Install

```sh
git clone https://github.com/chy3xyz/zaif.git
cd zaif
zig build -Doptimize=ReleaseSafe
install -m755 zig-out/bin/zaif ~/.local/bin/zaif
```

`make install` uses `zig build --prefix ~/.local`. There is no package manager
formula yet; release archives will appear on the repository page.

## Build

`@sh
zig build                 # -> zig-out/bin/zaif
zig build test            # unit tests
make smoke                # offline smoke suite (fake provider, no key)
`@

## Quick start

`@sh
export OPENAI_API_KEY=sk-...
zaif -p "fix the failing test in src/"
zaif                      # interactive REPL
zaif --list               # sessions
zaif --stats              # spend across sessions
`@

## Commands

| Command | Meaning |
| --- | --- |
| `zaif -p "TASK"` | Run one task, then exit |
| `zaif` | Interactive REPL (no `-p`) |
| `zaif --session NAME` | Use a named session (default `default`) |
| `zaif --model M` / `--workdir DIR` | Per-run overrides |
| `zaif --max-cost USD` | Stop before the next request once spent |
| `zaif -i FILE` | Attach an image to the prompt (repeatable) |
| `zaif --no-project` | Do not load `AGENTS.md` from the workdir |
| `zaif --list [--json]` | List sessions |
| `zaif --stats [--json]` | Spend and token totals |
| `zaif --rm NAME` | Delete a session |

Run `zaif --help` for the same list, and see
[docs/guide.md](docs/guide.md) for the full behaviour reference: transcript
format, config keys, budgets, compaction, loop guard, images and the meter.

## Sessions and files

Sessions live under `ZAIF_AI_DIR` or `<cache>/zaif/ai` (cache root
`~/.cache/zaif`, overridable with `ZAIF_CACHE_DIR`), one directory per
session:

`@
<root>/<session>/config.json     the session config (see below)
<root>/<session>/transcript.json the model's transcript (editable by the model)
<root>/<session>/meta.json       turn/spend counters
<root>/<session>/state/          compaction state, locks, trimmed copies
<root>/<session>/result.md       per-run result and changed-file summary
<root>/config.json               shared config inherited by new sessions
`@

Files are created owner-only (`0600`, directories `0700`). A session lock keeps
two zaif processes off the same transcript; `--rm` deletes the whole session.

## Configuration

A session's `config.json` (all keys optional):

`@json
{
  "model": "gpt-6-astra",
  "provider": "openai-chat",
  "api_base": "https://api.openai.com/v1",
  "api_key_env": "OPENAI_API_KEY",
  "workdir": null,
  "bash_timeout_s": 120,
  "max_turns": 1000,
  "max_cost_usd": 0,
  "project_file": "AGENTS.md",
  "repeat_guard": 5,
  "compact_over_tokens": 0,
  "image_max_pixels": 2500000
}
`@

The shared `<root>/config.json` is inherited by sessions that do not override
it. Unknown keys are ignored; out-of-range integers are dropped with a warning.

## Safety

zaif runs commands as your user with no sandbox and no confirmation prompt.
`AGENTS.md` from the project (and its parents) reaches the system prompt; the
transcript stores command output, including anything secret a command printed.
Read [docs/guide.md](docs/guide.md) before pointing it at code you do not
trust, and use a container or a separate account for untrusted work.

## Testing

- `zig build test`: unit tests next to the code (config, meter, prompts,
  sessions, SSE, providers).
- `make smoke`: `tools/ai-smoke/run.py` drives the real binary against a
  scripted fake provider: tool round-trips, transcript, result.md, images,
  Anthropic wire shape, budgets, locks, compaction and permissions.
- `tools/ai-smoke/live.py`: optional live-model evaluation
  (`ZAIF_AI_LIVE=1`, spends real tokens).

## License and provenance

MIT, see [LICENSE](LICENSE). zaif started as `src/ai/` in zeg (same MIT
license, same copyright holder); the extraction changed product names, default
data paths and CLI plumbing only. No third-party code is bundled in this
repository beyond the standard Zig toolchain.
