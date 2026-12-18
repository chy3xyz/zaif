# The browser terminal

zaif can serve itself in a browser: one port that hands out a terminal page
(xterm.js, embedded in the binary) and upgrades `/ws/<session>` to a
WebSocket that carries a real PTY. What runs in that PTY is zaif itself, so a
phone or a second machine gets the same agent as the shell does.

## Quick start

```sh
zaif web --session dev --up     # enable the web channel of session "dev"
zaif web --serve                # run the gateway on 127.0.0.1:2010
zaif web --status               # address, channels, attached browsers, links
zaif web --stop                 # stop the gateway
zaif web --session dev --down   # disable the channel again
```

`--status` prints the page URL with the token in the fragment:

```text
zaif web: gateway http://127.0.0.1:2010/
  dev
    web: on
      attached: 1 browser
      page: http://127.0.0.1:2010/?session=dev#token=...
      ws:   ws://127.0.0.1:2010/ws/dev?token=...
  scratch
    web: off  (enable: zaif web --session scratch --up)
```

A session only exists on the web while it has a token: `--up` writes one,
`--down` removes it. `--up --read-only` marks the token watch-only: the
browser still attaches and still sees the terminal, but nothing it types
reaches the program.

## Options

| Flag | Meaning |
| --- | --- |
| `--serve` | Run the gateway in the foreground (SIGTERM/SIGINT/SIGHUP stop it) |
| `--stop` | Stop the gateway recorded in `gateway.state` |
| `--status` | Gateway address, per-session channel, attached browsers |
| `--up [--read-only]` | Enable the web channel of `--session NAME` |
| `--down` | Disable it |
| `--ip IP` | Bind address (default `127.0.0.1`) |
| `--port N` | Port (default `2010`) |
| `--public-url URL` | Address `--status` advertises (`host[:port]` or `http(s)://host[:port][/prefix]`) |
| `--base-path P` | Serve under a path prefix, e.g. `/zaif` |
| `--max-connections N` | Cap simultaneously open browsers (`0` = no cap) |
| `--terminal-cmd CMD` | Command run in the browser terminal (default `zaif --session NAME`; split on spaces) |

## What the browser gets

- `GET /` — the terminal page; `GET /assets/*` — xterm.js, its stylesheet
  and the fit addon, all embedded in the binary (no CDN, no network).
- `GET /health` — `{"ok":true}`.
- `GET /sessions` — the sessions that have a web channel.
- `GET /preflight?session=NAME&token=TOKEN` — what the page asks before it
  connects: `ok`, or `session_missing` / `bad_session` / `channel_off`
  / `bad_token` / `too_many_connections`.
- `GET /ws/<session>?token=TOKEN` — the WebSocket. The page sends
  `attach_client`, `terminal_resize`, `action` and `key` messages; the
  gateway answers with `render` frames (and a `read_only` notice).

The terminal is a PTY: the program inside sees a tty, the window size follows
the browsers, and the program is stopped when the last page closes. By default
that program is `zaif --session NAME`, which opens the interactive session
(a session that has never run starts empty and writes nothing until the first
line); the gateway needs the provider key in its environment, or a session
`config.json` that names one. `--terminal-cmd` runs something else instead.

**One terminal per session, shared by every browser on it.** The first page
starts the program; a page that joins later is given the last 64 KiB of output
and then follows along, so a phone and a laptop can watch the same agent. What
one browser types is seen by all of them, and the window size is the smallest
of the attached browsers, so nobody loses columns. Read-only is a property of
the session token, so every browser on a read-only session is read-only.

## On a phone

The page follows the visual viewport, so the terminal ends above the soft
keyboard and fullscreen keeps clear of the safe-area insets. A phone keyboard
has no Esc, Tab, Ctrl or arrows: a key bar above the bottom edge provides
them (shown when the pointer is coarse or the window is narrow; a desktop
browser does not see it). Ctrl is sticky for the next key, and a key goes
through the same `key` message as a hardware keyboard, so a read-only token
still drops it.

## Security

These notes are part of the wider [capability model](capabilities.md).

- **Tokens** live in `<cache>/zaif/web/tokens/<session>.json`, mode `0600`
  in a `0700` directory, written atomically. They are compared in constant
  time and never logged.
- **Origin** must match the `Host` the browser used (or be absent).
- **Read-only tokens** drop input before it reaches the terminal, not just in
  the page.
- **Header deadline**: a connection that has not finished its request headers
  within 10 seconds is dropped, so a slow client cannot pin a thread.
- **Connection cap**: `--max-connections` refuses further browsers.
- **Plain HTTP.** The gateway does not terminate TLS and the token travels in
  the page URL. Binding anything but loopback prints a warning; put HTTPS/WSS
  in front of it before exposing it (see below).

By default zaif runs commands as your user with no sandbox (the optional
`sandbox` config bounds direct writes and network of the bash child only). A
browser terminal is the same authority with a different keyboard: only enable
channels you would hand your shell to, and prefer read-only tokens for a screen
you only watch.

## Files

| Path | What |
| --- | --- |
| `<cache>/zaif/web/gateway.state` | Address and pid of the running gateway |
| `<cache>/zaif/web/live-<port>.state` | Per-session count of attached browsers |
| `<cache>/zaif/web/tokens/<session>.json` | The token of an enabled session |

`<cache>` is `ZAIF_CACHE_DIR`, else `$XDG_CACHE_HOME/zaif`, else
`~/.cache/zaif`.

## Behind a reverse proxy

The gateway listens on loopback and speaks plain HTTP; the proxy terminates
TLS and forwards WebSocket upgrades. `packaging/nginx/zaif-web.conf.example`
is a complete nginx server block. Point `--status` at the public address
with `--public-url https://zaif.example.com`, and run the gateway under
`packaging/systemd/zaif-web.service` or
`packaging/launchd/com.chy3xyz.zaif-web.plist`.

## Tests

- Unit tests per module in `src/web/` (`zig build test` runs them with the
  agent tests): framing, HTTP, tokens, Origin, the listener deadline and cap,
  the page protocol, the PTY, UTF-8 splitting and the gateway itself, which
  drives a real WebSocket terminal.
- `tools/ai-smoke/run.py web` drives the real binary without a browser:
  page, assets, preflight, a wrong token, a terminal round trip, the
  read-only notice and `--status` while a browser is attached.
