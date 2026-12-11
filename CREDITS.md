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

The browser gateway under `src/web/` (the terminal page, the WebSocket and
HTTP handling, the token files) was ported from zeg's `src/server/webgw/`.
The behaviour and the tests are zeg's; the terminal behind it is now a PTY
instead of zeg's session IPC.

If you run zaif inside a zeg session, `zeg ai` launches it and `Ctrl+a`
opens a REPL pane. Nothing in zaif requires zeg to run.

## xterm.js

The browser terminal embeds [xterm.js](https://github.com/xtermjs/xterm.js)
(`src/web/assets/`), Copyright (c) 2014-2024 The xterm.js authors, MIT
License. The files are vendored unmodified; see `THIRD_PARTY_NOTICES.md` and
`LICENSES/MIT-xterm.txt`.

## autocli

[autocli](https://github.com/chy3xyz/autocli) turns a site into a command: a
declarative YAML adapter per command, a few hundred bundled ones, and a place
for the agent to keep its own (`~/.autocli/adapters/`). It is how zaif's agent
writes a command once and reuses it, instead of spending tokens on curl plus
parsing every time. zaif does not bundle it: when the binary is on `PATH` the
prompt tells the model how to use it, and nothing else changes.

- Copyright (c) 2026 AutoCLI contributors
- MIT License

## FreeHand

The design follows FreeHand's one-agent-one-transcript model: one tool, a
transcript the model maintains itself, a per-turn meter, and sessions you can
continue. No FreeHand code, assets or trademarks are used here; the reference
is to the product design only.

## Toolchain

Zig (MIT) and the standard library. The zedit prototype in `tools/ai-tools/`
also came from zeg and is MIT, same author.

Bundled third-party material is listed in `THIRD_PARTY_NOTICES.md`, with the
licence texts under `LICENSES/`.
