//! The browser gateway: a terminal for zaif in a web page.
//!
//! One port serves the page, its assets, /health, /sessions and /preflight,
//! and upgrades /ws/<session> to a WebSocket that carries a terminal. The
//! pieces are deliberately small and independent:
//!
//!   ws.zig        RFC 6455 handshake + frame codec
//!   http.zig      bounded HTTP/1.1 request/response
//!   auth.zig      constant-time token compare, Origin check
//!   store.zig     token/state files (0600 in a 0700 directory)
//!   listener.zig  accept loop, per-connection threads, header deadline
//!   assets.zig    the embedded page and xterm.js
//!   bridge.zig    WebSocket frame reader/writer
//!   protocol.zig  the messages the page sends
//!   pty.zig       a pseudo terminal with a child process in it
//!   utf8.zig      terminal bytes -> text a JSON string can carry
//!   paths.zig     where the gateway keeps its files
//!   gateway.zig   the HTTP surface and the WebSocket terminal
//!   serve.zig     process level: run a gateway, read its state, tokens
//!   cli.zig       "zaif web": --serve / --stop / --status / --up / --down
//!   terminal.zig  one PTY per session, shared by every browser attached

const std = @import("std");

pub const ws = @import("ws.zig");
pub const http = @import("http.zig");
pub const auth = @import("auth.zig");
pub const store = @import("store.zig");
pub const listener = @import("listener.zig");
pub const assets = @import("assets.zig");
pub const bridge = @import("bridge.zig");
pub const protocol = @import("protocol.zig");
pub const pty = @import("pty.zig");
pub const utf8 = @import("utf8.zig");
pub const paths = @import("paths.zig");
pub const gateway = @import("gateway.zig");
pub const serve = @import("serve.zig");
pub const cli = @import("cli.zig");
pub const terminal = @import("terminal.zig");

// Force test block inclusion from every module (Zig only collects the test
// blocks of a root file and the files it reaches from one).
comptime {
    _ = @import("ws.zig");
    _ = @import("http.zig");
    _ = @import("auth.zig");
    _ = @import("store.zig");
    _ = @import("listener.zig");
    _ = @import("assets.zig");
    _ = @import("bridge.zig");
    _ = @import("protocol.zig");
    _ = @import("pty.zig");
    _ = @import("utf8.zig");
    _ = @import("paths.zig");
    _ = @import("gateway.zig");
    _ = @import("serve.zig");
    _ = @import("cli.zig");
    _ = @import("terminal.zig");
}
