# Third-party notices

zaif bundles the following third-party material. Each licence text is in
`LICENSES/`.

## xterm.js

- Used by: the browser terminal page (`src/web/assets/xterm.mjs`,
  `xterm.css`, `addon-fit.mjs`), embedded in the binary.
- Source: https://github.com/xtermjs/xterm.js
- Copyright (c) 2014-2024 The xterm.js authors; Copyright (c) 2012-2013,
  Christopher Jeffrey.
- MIT License: `LICENSES/MIT-xterm.txt`

The files are vendored unmodified; the licence header inside
`xterm.mjs` is kept as shipped.

## zeg

- Used by: the agent core this repository started from, the `zedit`
  prototype in `tools/ai-tools/`, and the browser gateway under
  `src/web/` (page, WebSocket, HTTP and token handling) which was ported
  from zeg's `src/server/webgw/`.
- Source: https://github.com/chy3xyz/zeg
- Copyright (c) 2026 huahl
- MIT License: `LICENSES/MIT-zeg.txt`

The ported gateway keeps zeg's behaviour and its tests; the naming, the file
paths and the terminal host (a PTY instead of zeg's session IPC) are zaif's.
