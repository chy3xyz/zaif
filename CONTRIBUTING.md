# Contributing to zaif

Thanks for taking a look. zaif is a small project — every issue, reproduction
and documentation fix helps.

## Ways to help

- **Use it** and tell us what broke or what was confusing. A minimal
  reproduction is gold.
- **Fix docs**: wording, missing flags, wrong examples. Documentation is a
  first-class part of the product (see [docs/guide.md](docs/guide.md)).
- **Add tests** for a behaviour you rely on: unit tests live next to the code,
  smoke cases in `tools/ai-smoke/run.py`, stories in `tools/scenarios/run.py`.
- **Pick a roadmap item**: [docs/vision.md](docs/vision.md) lists the direction
  and what is next; [docs/comparison.md](docs/comparison.md) says where the
  gaps are.

## Getting started

You need [Zig 0.17.1](https://ziglang.org/download/) (the version pinned in
`build.zig.zon`), Python 3 for the smoke suites, and a shell.

```sh
git clone https://github.com/chy3xyz/zaif.git
cd zaif
zig build
make ci                      # the gate: fmt, unit tests, smoke, scenarios
```

`make ci` runs, in order:

```sh
make fmt        # zig fmt src build.zig — keep the tree formatted
make test       # zig build test — unit tests next to the code
make smoke      # python3 tools/ai-smoke/run.py — offline end-to-end
make scenarios  # python3 tools/scenarios/run.py — the six short stories
```

`make live` runs the optional live-model evaluation; it needs real API keys
and is not part of the gate. `make dist TARGET=... VERSION=v...` builds a
release archive the same way the release workflow does.

macOS and Linux CI both run the gate. If you can, cross-compile the test roots
for Linux as well:

```sh
zig test src/agent.zig -lc --test-no-exec -target x86_64-linux-gnu
zig test src/web/mod.zig -lc --test-no-exec -target x86_64-linux-gnu
zig test src/main.zig -lc --test-no-exec -target x86_64-linux-gnu
```

## Making a change

- Read [AGENTS.md](AGENTS.md) first: it is the code map and the house rules.
- One topic per commit. Imperative subject, a blank line, then why, what
  changed, and the commands you ran.
- **Add a test** near the code. New `src/*.zig` modules must be registered in
  the `test { _ = @import("..."); }` block at the end of `src/agent.zig`.
  Break the assertion once to see it fail, then restore it.
- User-visible behaviour gets an offline smoke case in `tools/ai-smoke/run.py`
  (and a row in `tools/ai-smoke/README.md`).
- Update the docs the change touches: `README.md`, `docs/guide.md`, and — when
  a limit or trust boundary changes — `docs/capabilities.md`.
- Add a line to the `Unreleased` section of [CHANGELOG.md](CHANGELOG.md).
- Run `make ci` before you open the pull request.

## Design values

zaif is built around a few choices; a change that fights them is a hard sell:

- **One tool.** The model gets `bash -lc`; everything else is a file. New
  tools need a very good reason.
- **Plain files.** State is JSON and Markdown, owner-only, inspectable, and
  movable (`zaif export` / `zaif import`).
- **Legible trust.** Every limit is in `docs/capabilities.md` with where it is
  enforced; be honest about what a boundary does not cover.
- **A small surface.** No runtime dependencies; Zig std plus the vendored
  xterm.js; a binary you can copy to a server.
- **Tests that would fail.** A test you have not seen fail has not run.

## Where things live

| Area | Files |
| --- | --- |
| the loop, prompts, sessions | `src/agent.zig` (facade), `src/agent/*.zig`, `src/prompt.zig`, `src/session.zig` |
| the bash tool and its boundary | `src/bash_tool.zig`, `src/sandbox.zig`, `src/hooks.zig` |
| memory, persona, facets, recall | `src/memory.zig`, `src/persona.zig`, `src/facet.zig`, `src/recall.zig` |
| providers | `src/provider.zig`, `src/anthropic.zig`, `src/sse.zig` |
| extension points | `src/registry.zig`, `src/mcp.zig`, `src/zcli.zig`, `src/skills.zig` |
| session format and migration | `src/session.zig`, `src/migrate.zig`, `src/export.zig` |
| web gateway, attach | `src/web/`, `src/attach.zig` |
| tests and tools | `tools/ai-smoke/`, `tools/scenarios/`, `tools/release.sh` |

`AGENTS.md` has the fuller map.

## Security

Please do not open a public issue for a vulnerability. See
[SECURITY.md](SECURITY.md).

## Community

Be kind and assume good faith — the short version is in
[CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md).
