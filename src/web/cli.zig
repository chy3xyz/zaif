//! "zaif web": the browser gateway from the command line.
//!
//!   zaif web --serve      run the gateway (foreground)
//!   zaif web --stop       stop the gateway recorded in gateway.state
//!   zaif web --status     gateway address, per session web channel and count
//!   zaif web --up         enable the web channel of a session
//!   zaif web --down       disable it
//!
//! Tokens are secrets: the status output prints the page URL with the token
//! in the fragment so it can be pasted into a browser, and nothing else in
//! this module writes a token anywhere but the 0600 token file.

const std = @import("std");

const serve = @import("serve.zig");
const store = @import("store.zig");

pub const Options = struct {
    serve: bool = false,
    stop: bool = false,
    status: bool = false,
    up: bool = false,
    down: bool = false,
    read_only: bool = false,
    ip: []const u8 = "127.0.0.1",
    port: u16 = 2010,
    public_url: ?[]const u8 = null,
    base_path: []const u8 = "",
    max_connections: u32 = 0,
    /// Command run in the browser terminal instead of "zaif --session NAME".
    terminal_cmd: ?[]const u8 = null,
    session: []const u8 = "default",
};

/// True for a bind address only this machine can reach. The gateway serves
/// plain HTTP with tokens in the page URLs, so anything else is a warning.
pub fn isLoopbackBind(ip: []const u8) bool {
    if (std.mem.eql(u8, ip, "localhost") or std.mem.eql(u8, ip, "::1")) return true;
    return std.mem.startsWith(u8, ip, "127.");
}

/// The port a flag value asks for, or null when it is not a port number.
pub fn parsePort(text: []const u8) ?u16 {
    const port = std.fmt.parseInt(u16, text, 10) catch return null;
    if (port == 0) return null;
    return port;
}

/// Run the requested action. "session_names" are the sessions zaif knows,
/// used by --status; the others do not need it.
pub fn run(alloc: std.mem.Allocator, io: std.Io, opts: Options, session_names: []const []const u8) !void {
    if (opts.serve) return runServe(alloc, io, opts);
    if (opts.stop) return runStop(alloc, io);
    if (opts.up) return runUp(alloc, io, opts);
    if (opts.down) return runDown(alloc, io, opts);
    return runStatus(alloc, io, opts, session_names);
}

fn runServe(alloc: std.mem.Allocator, io: std.Io, opts: Options) !void {
    if (!isLoopbackBind(opts.ip)) {
        // Plain HTTP plus tokens in the page URLs: say so before the gateway
        // starts and the message scrolls away.
        std.debug.print(
            "zaif web: warning: binding {s} serves the gateway in plain HTTP on the network\n" ++
                "  put HTTPS/WSS in front of it (nginx, Caddy); see docs/web.md\n",
            .{opts.ip},
        );
    }
    // The terminal command is split on whitespace: enough for "zaif --session
    // dev" or "/bin/cat", and it keeps the flag free of shell quoting.
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(alloc);
    if (opts.terminal_cmd) |cmd| {
        var parts = std.mem.tokenizeAny(u8, cmd, " \t");
        while (parts.next()) |part| argv.append(alloc, part) catch return error.OutOfMemory;
        if (argv.items.len == 0) {
            std.debug.print("zaif web: --terminal-cmd is empty\n", .{});
            std.process.exit(2);
        }
    }

    try serve.runGateway(alloc, io, .{
        .ip = opts.ip,
        .port = opts.port,
        .public_url = opts.public_url,
        .base_path = opts.base_path,
        .max_connections = opts.max_connections,
        .argv = argv.items,
    });
}

fn runStop(alloc: std.mem.Allocator, io: std.Io) !void {
    var state = serve.readGatewayState(alloc, io) orelse {
        stdoutPrint("zaif web: no gateway is recorded\n", .{});
        return;
    };
    defer state.deinit(alloc);

    if (state.pid) |pid| {
        std.posix.kill(@intCast(pid), std.posix.SIG.TERM) catch |err| switch (err) {
            error.ProcessNotFound => {
                stdoutPrint("zaif web: gateway {d} is not running; clearing the record\n", .{pid});
                serve.clearGatewayState(alloc, io);
                return;
            },
            else => {
                std.debug.print("zaif web: cannot stop pid {d}: {s}\n", .{ pid, @errorName(err) });
                std.process.exit(1);
            },
        };
        stdoutPrint("zaif web: stopped gateway {s}:{d} (pid {d})\n", .{ state.ip, state.port, pid });
    } else {
        stdoutPrint("zaif web: no pid recorded for {s}:{d}\n", .{ state.ip, state.port });
    }
    serve.clearGatewayState(alloc, io);
}

fn runUp(alloc: std.mem.Allocator, io: std.Io, opts: Options) !void {
    if (!store.isValidSessionName(opts.session)) {
        std.debug.print("zaif web: '{s}' is not a valid session name\n", .{opts.session});
        std.process.exit(2);
    }
    const token = serve.loadOrCreateToken(alloc, io, opts.session) orelse {
        std.debug.print("zaif web: cannot write the token file (is the cache directory writable?)\n", .{});
        std.process.exit(1);
    };
    if (opts.read_only) {
        if (!serve.setSessionTokenReadOnly(alloc, io, opts.session, true)) {
            std.debug.print("zaif web: cannot mark the token read-only\n", .{});
            std.process.exit(1);
        }
    }
    stdoutPrint(
        "zaif web: session '{s}' is on the web{s}\n  open it with: zaif web --status\n",
        .{ opts.session, if (opts.read_only) " (read-only)" else "" },
    );
    _ = token;
}

fn runDown(alloc: std.mem.Allocator, io: std.Io, opts: Options) !void {
    if (!serve.deleteSessionToken(alloc, io, opts.session)) {
        stdoutPrint("zaif web: session '{s}' had no web channel\n", .{opts.session});
        return;
    }
    stdoutPrint("zaif web: session '{s}' is off the web\n", .{opts.session});
}

fn runStatus(alloc: std.mem.Allocator, io: std.Io, opts: Options, session_names: []const []const u8) !void {
    // The recorded gateway knows the real bind address and whether it is up;
    // --ip/--port override the probe target, --public-url the advertised base.
    // The state owns the strings it was read into, so it has to outlive the
    // slices borrowed from it: it is freed at the end of the function.
    var recorded = serve.readGatewayState(alloc, io);
    defer if (recorded) |*state| state.deinit(alloc);

    var gw_ip: []const u8 = opts.ip;
    var gw_port: u16 = opts.port;
    var public_url = opts.public_url;
    if (recorded) |state| {
        gw_ip = if (std.mem.eql(u8, state.ip, "0.0.0.0") or std.mem.eql(u8, state.ip, "::")) "127.0.0.1" else state.ip;
        gw_port = state.port;
        if (public_url == null) public_url = state.public_url;
    }

    const reachable = canConnectTcp(io, gw_ip, gw_port);

    var base_buf: [512]u8 = undefined;
    const base = if (public_url) |raw|
        (normaliseBase(&base_buf, raw) orelse "http://127.0.0.1:2010")
    else
        (std.fmt.bufPrint(&base_buf, "http://{s}:{d}", .{ gw_ip, gw_port }) catch "http://127.0.0.1:2010");

    if (reachable) {
        stdoutPrint("zaif web: gateway {s}/\n", .{base});
    } else {
        stdoutPrint("zaif web: gateway {s}/ (not reachable)\n", .{base});
        stdoutPrint("  start it with: zaif web --serve --ip {s} --port {d}\n", .{ opts.ip, opts.port });
    }

    // A gateway killed with SIGKILL leaves the mirror behind, so the counts
    // are only trusted while the gateway answers.
    const live = serve.readLiveState(alloc, io, gw_port);
    defer serve.freeLiveState(alloc, live);

    // Sessions zaif knows, plus any that only have a web channel (the token
    // exists, the session has not run yet).
    const token_names = serve.listTokenSessions(alloc, io) catch &.{};
    defer serve.freeNames(alloc, token_names);

    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(alloc);
    for (session_names) |name| names.append(alloc, name) catch return error.OutOfMemory;
    for (token_names) |name| {
        var seen = false;
        for (session_names) |known| {
            if (std.mem.eql(u8, known, name)) seen = true;
        }
        if (!seen) names.append(alloc, name) catch return error.OutOfMemory;
    }

    if (names.items.len == 0) {
        stdoutPrint("  no sessions yet (start one with zaif -p \"task\")\n", .{});
        return;
    }

    for (names.items) |name| {
        stdoutPrint("  {s}\n", .{name});
        const token = serve.tokenIfPresent(alloc, io, name);
        if (token == null) {
            stdoutPrint("    web: off  (enable: zaif web --session {s} --up)\n", .{name});
            continue;
        }
        stdoutPrint("    web: on{s}\n", .{if (token.?.read_only) "  (read-only)" else ""});
        var attached: u32 = 0;
        if (reachable) {
            for (live) |entry| {
                if (std.mem.eql(u8, entry.name, name)) attached = entry.count;
            }
        }
        if (attached > 0) {
            stdoutPrint("      attached: {d} browser{s}\n", .{ attached, if (attached == 1) "" else "s" });
        }
        var ws_buf: [512]u8 = undefined;
        stdoutPrint("      page: {s}/?session={s}#token={s}\n", .{ base, name, token.?.slice() });
        stdoutPrint("      ws:   {s}/ws/{s}?token={s}\n", .{ wsBase(&ws_buf, base), name, token.?.slice() });
    }
}

fn canConnectTcp(io: std.Io, ip: []const u8, port: u16) bool {
    const address = std.Io.net.IpAddress.parse(ip, port) catch return false;
    var stream = address.connect(io, .{ .mode = .stream }) catch return false;
    stream.close(io);
    return true;
}

/// "host[:port]" or "http(s)://host[:port][/prefix]" -> "http(s)://host[:port][/prefix]"
/// with any trailing slash removed. Returns null when the text is unusable.
fn normaliseBase(buf: []u8, raw: []const u8) ?[]const u8 {
    var text = std.mem.trim(u8, raw, " \t");
    if (text.len == 0) return null;
    if (std.mem.startsWith(u8, text, "http://") or std.mem.startsWith(u8, text, "https://")) {
        // already a base
    } else {
        const full = std.fmt.bufPrint(buf, "http://{s}", .{text}) catch return null;
        text = full;
    }
    while (text.len > 0 and text[text.len - 1] == '/') text = text[0 .. text.len - 1];
    return text;
}

/// The ws:// or wss:// form of a base URL, written into "buf".
fn wsBase(buf: []u8, base: []const u8) []const u8 {
    if (std.mem.startsWith(u8, base, "https://")) {
        return std.fmt.bufPrint(buf, "wss://{s}", .{base["https://".len..]}) catch base;
    }
    if (std.mem.startsWith(u8, base, "http://")) {
        return std.fmt.bufPrint(buf, "ws://{s}", .{base["http://".len..]}) catch base;
    }
    return base;
}

fn stdoutPrint(comptime fmt: []const u8, args: anytype) void {
    var buf: [4096]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, fmt, args) catch return;
    const Cw = struct {
        extern "c" fn write(fd: i32, buf: [*]const u8, count: usize) isize;
    };
    var written: usize = 0;
    while (written < text.len) {
        const n = Cw.write(1, text[written..].ptr, text.len - written);
        if (n <= 0) return;
        written += @intCast(n);
    }
}

// ===========================================================================
// Tests
// ===========================================================================

test "zaif web cli splits a terminal command on whitespace" {
    const alloc = std.testing.allocator;
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(alloc);
    var parts = std.mem.tokenizeAny(u8, "  /bin/sh -c\tscript ", " \t");
    while (parts.next()) |part| try argv.append(alloc, part);
    try std.testing.expectEqual(@as(usize, 3), argv.items.len);
    try std.testing.expectEqualStrings("/bin/sh", argv.items[0]);
    try std.testing.expectEqualStrings("-c", argv.items[1]);
    try std.testing.expectEqualStrings("script", argv.items[2]);
}

test "zaif web cli only treats loopback binds as local" {
    try std.testing.expect(isLoopbackBind("127.0.0.1"));
    try std.testing.expect(isLoopbackBind("127.1.2.3"));
    try std.testing.expect(isLoopbackBind("::1"));
    try std.testing.expect(isLoopbackBind("localhost"));
    try std.testing.expect(!isLoopbackBind("0.0.0.0"));
    try std.testing.expect(!isLoopbackBind("::"));
    try std.testing.expect(!isLoopbackBind("192.168.1.10"));
    try std.testing.expect(!isLoopbackBind(""));
}

test "zaif web cli parses a port and rejects the rest" {
    try std.testing.expectEqual(@as(?u16, 2010), parsePort("2010"));
    try std.testing.expectEqual(@as(?u16, 1), parsePort("1"));
    try std.testing.expectEqual(@as(?u16, 65535), parsePort("65535"));
    try std.testing.expectEqual(@as(?u16, null), parsePort("0"));
    try std.testing.expectEqual(@as(?u16, null), parsePort("65536"));
    try std.testing.expectEqual(@as(?u16, null), parsePort("http"));
    try std.testing.expectEqual(@as(?u16, null), parsePort(""));
}

test "zaif web cli normalises a public base" {
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("http://zaif.example.com", normaliseBase(&buf, "zaif.example.com").?);
    try std.testing.expectEqualStrings("https://zaif.example.com/zaif", normaliseBase(&buf, "https://zaif.example.com/zaif/").?);
    try std.testing.expectEqualStrings("http://127.0.0.1:2010", normaliseBase(&buf, " http://127.0.0.1:2010 ").?);
    try std.testing.expectEqual(@as(?[]const u8, null), normaliseBase(&buf, "  "));
}

test "zaif web cli derives the websocket base" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("ws://127.0.0.1:2010", wsBase(&buf, "http://127.0.0.1:2010"));
    try std.testing.expectEqualStrings("wss://zaif.example.com", wsBase(&buf, "https://zaif.example.com"));
    try std.testing.expectEqualStrings("127.0.0.1:2010", wsBase(&buf, "127.0.0.1:2010"));
}
