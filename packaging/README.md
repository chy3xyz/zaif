# Packaging

Templates for running the zaif browser gateway (`zaif web --serve`) as a
service and behind a reverse proxy. Nothing here is needed to build or use
zaif from a shell.

| Path | What |
| --- | --- |
| `nginx/zaif-web.conf.example` | nginx server block: TLS in front of the gateway, WebSocket upgrade forwarded |
| `systemd/zaif-web.service` | user unit for Linux |
| `launchd/com.chy3xyz.zaif-web.plist` | launchd agent for macOS (edit the binary path) |
| `homebrew/zaif.rb` | Homebrew formula template for the prebuilt release archives |

The gateway speaks plain HTTP and the session token travels in the page URL,
so it binds loopback and expects a proxy to terminate TLS. See
[docs/web.md](../docs/web.md) for the security notes.

The Homebrew file is a template, not a tap: copy it into a tap, set `version`
to the release tag without its leading `v`, and replace the four `sha256`
values with the lines for `zaif-v<version>-<target>.tar.gz` in that release's
`SHA256SUMS`. `install.sh` at the repository root is the simpler path on macOS
and Linux.
