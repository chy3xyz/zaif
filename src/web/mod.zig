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

const std = @import("std");

pub const ws = @import("ws.zig");
pub const http = @import("http.zig");
pub const auth = @import("auth.zig");
pub const store = @import("store.zig");
pub const listener = @import("listener.zig");
pub const assets = @import("assets.zig");
pub const bridge = @import("bridge.zig");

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
}
