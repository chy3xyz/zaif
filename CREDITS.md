# Credits

zaif is small because it stands on other people's work.

## zeg

The agent core (the turn loop, the bash tool, the transcript, the providers,
the meter and the smoke suite under `tools/`) was written for
[zeg](https://github.com/chy3xyz/zeg), a Zellij-inspired terminal multiplexer.
It was extracted into this repository with the product naming, default data
paths and CLI plumbing changed; the behaviour is the same. Thank you to zeg
and to everyone who tested the agent there.

- Copyright (c) 2026 huahl
- MIT License (the same terms as this repository; see LICENSE)

If you run zaif inside a zeg session, `zeg ai` launches it and `Ctrl+a`
opens a REPL pane. Nothing in zaif requires zeg to run.

## FreeHand

The design follows FreeHand's one-agent-one-transcript model: one tool, a
transcript the model maintains itself, a per-turn meter, and sessions you can
continue. No FreeHand code, assets or trademarks are used here; the reference
is to the product design only.

## Toolchain

Zig (MIT) and the standard library. The zedit prototype in `tools/ai-tools/`
also came from zeg and is MIT, same author.

No third-party source is bundled in the zaif binary. If that changes, add the
license text under `LICENSES/` and list the component here.
