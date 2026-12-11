# Packaging

Templates for running the zaif browser gateway (`zaif web --serve`) as a
service and behind a reverse proxy. Nothing here is needed to build or use
zaif from a shell.

| Path | What |
| --- | --- |
| `nginx/zaif-web.conf.example` | nginx server block: TLS in front of the gateway, WebSocket upgrade forwarded |
| `systemd/zaif-web.service` | user unit for Linux |
| `launchd/com.chy3xyz.zaif-web.plist` | launchd agent for macOS (edit the binary path) |

The gateway speaks plain HTTP and the session token travels in the page URL,
so it binds loopback and expects a proxy to terminate TLS. See
[docs/web.md](../docs/web.md) for the security notes.
