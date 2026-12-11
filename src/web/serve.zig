//! Process level helpers: run a gateway, read its state, manage tokens.
//!
//! A gateway is a long running process (zaif web --serve), so the address and
//! pid go to <cache>/zaif/web/gateway.state and the per-session browser counts
//! to <cache>/zaif/web/live-<port>.state. "zaif web --status" reads those
//! instead of talking to the gateway.

const std = @import("std");

const gateway = @import("gateway.zig");
const paths = @import("paths.zig");
const store = @import("store.zig");

pub const GatewayOptions = struct {
    ip: []const u8 = "127.0.0.1",
    port: u16 = 2010,
    public_url: ?[]const u8 = null,
    base_path: []const u8 = "",
    max_connections: u32 = 0,
    /// Command run in the browser terminal; empty = this binary.
    argv: []const []const u8 = &.{},
};

pub const LiveSession = store.LiveSession;
pub const freeLiveState = store.freeLiveState;

var stop_requested = std.atomic.Value(bool).init(false);

fn onSignal(_: std.posix.SIG) callconv(.c) void {
    stop_requested.store(true, .release);
}

/// Run a gateway until SIGTERM, SIGINT or SIGHUP. The state file is written
/// once the listener is up and removed on the way out.
pub fn runGateway(alloc: std.mem.Allocator, io: std.Io, opts: GatewayOptions) !void {
    const token_dir = paths.tokenDir(alloc) orelse return error.NoTokenDir;
    defer alloc.free(token_dir);
    const cache = paths.webDir(alloc);
    defer if (cache) |c| alloc.free(c);
    // A first run has no web directory yet and the state writers do not create
    // parents, so --status would have nothing to read.
    if (cache) |c| _ = std.Io.Dir.cwd().createDirPathStatus(io, c, .fromMode(0o700)) catch {};

    var server = gateway.Gateway.init(io, alloc, token_dir, opts.base_path, opts.max_connections);
    defer server.deinit();
    try server.start(.{
        .alloc = alloc,
        .ip = opts.ip,
        .port = opts.port,
        .token_dir = token_dir,
        .cache_dir = cache,
        .base_path = opts.base_path,
        .max_connections = opts.max_connections,
        .argv = opts.argv,
    });

    if (cache) |c| {
        const ip = alloc.dupe(u8, server.boundIp()) catch "";
        defer if (ip.len > 0) alloc.free(ip);
        store.writeGatewayState(io, alloc, c, .{
            .ip = ip,
            .port = server.boundPort(),
            .public_url = opts.public_url,
            .pid = @intCast(std.c.getpid()),
        }) catch {};
    }

    const act = std.posix.Sigaction{
        .handler = .{ .handler = onSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.TERM, &act, null);
    std.posix.sigaction(std.posix.SIG.INT, &act, null);
    std.posix.sigaction(std.posix.SIG.HUP, &act, null);

    while (!stop_requested.load(.acquire)) {
        std.Io.sleep(io, .{ .nanoseconds = 50 * std.time.ns_per_ms }, .real) catch {};
    }
    server.stop();
    clearGatewayState(alloc, io);
}

/// The address and pid of a running gateway, if one was recorded.
pub fn readGatewayState(alloc: std.mem.Allocator, io: std.Io) ?store.GatewayState {
    const cache = paths.webDir(alloc) orelse return null;
    defer alloc.free(cache);
    return store.readGatewayState(io, alloc, cache);
}

/// Drop gateway.state: the gateway it describes is gone.
pub fn clearGatewayState(alloc: std.mem.Allocator, io: std.Io) void {
    const cache = paths.webDir(alloc) orelse return;
    defer alloc.free(cache);
    const path = store.statePath(alloc, cache) catch return;
    defer alloc.free(path);
    std.Io.Dir.cwd().deleteFile(io, path) catch {};
}

/// The browser counts a gateway on "port" mirrored to
/// <cache>/zaif/web/live-<port>.state. Empty when no gateway wrote one.
pub fn readLiveState(alloc: std.mem.Allocator, io: std.Io, port: u16) []LiveSession {
    const cache = paths.webDir(alloc) orelse return &.{};
    defer alloc.free(cache);
    return store.readLiveState(io, alloc, cache, port) catch &.{};
}

/// Read, or create, the token record that guards a session.
pub fn loadOrCreateToken(alloc: std.mem.Allocator, io: std.Io, session: []const u8) ?store.Token {
    const dir = paths.tokenDir(alloc) orelse return null;
    defer alloc.free(dir);
    return store.loadOrCreateSessionToken(io, alloc, dir, session) catch null;
}

/// The sessions that have a web channel (one token file each). The caller
/// owns the names and the slice; free them with freeNames.
pub fn listTokenSessions(alloc: std.mem.Allocator, io: std.Io) ![][]u8 {
    const dir_path = paths.tokenDir(alloc) orelse return &.{};
    defer alloc.free(dir_path);
    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);

    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |name| alloc.free(name);
        out.deinit(alloc);
    }
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        const name = gateway.sessionNameFromTokenFile(entry.name) orelse continue;
        if (!store.isValidSessionName(name)) continue;
        const copy = try alloc.dupe(u8, name);
        try out.append(alloc, copy);
    }
    return out.toOwnedSlice(alloc);
}

pub fn freeNames(alloc: std.mem.Allocator, names: []const []const u8) void {
    for (names) |name| alloc.free(name);
    alloc.free(names);
}

/// The token of a session, or null when its web channel is off. Unlike
/// loadOrCreateToken this never creates one: --status must not hand out
/// access by merely being run.
pub fn tokenIfPresent(alloc: std.mem.Allocator, io: std.Io, session: []const u8) ?store.Token {
    const dir = paths.tokenDir(alloc) orelse return null;
    defer alloc.free(dir);
    return store.readSessionToken(io, alloc, dir, session);
}

/// Flip an existing session token to read-only (or back).
pub fn setSessionTokenReadOnly(alloc: std.mem.Allocator, io: std.Io, session: []const u8, read_only: bool) bool {
    const dir = paths.tokenDir(alloc) orelse return false;
    defer alloc.free(dir);
    var token = store.readSessionToken(io, alloc, dir, session) orelse return false;
    if (token.read_only == read_only) return true;
    token.read_only = read_only;
    store.writeSessionToken(io, alloc, dir, session, token) catch return false;
    return true;
}

/// True when the session has a token (its web channel is on).
pub fn sessionChannelOn(alloc: std.mem.Allocator, io: std.Io, session: []const u8) bool {
    const dir = paths.tokenDir(alloc) orelse return false;
    defer alloc.free(dir);
    return store.readSessionToken(io, alloc, dir, session) != null;
}

/// Drop the token of a session. False when it had none.
pub fn deleteSessionToken(alloc: std.mem.Allocator, io: std.Io, session: []const u8) bool {
    const dir = paths.tokenDir(alloc) orelse return false;
    defer alloc.free(dir);
    if (store.readSessionToken(io, alloc, dir, session) == null) return false;
    store.deleteSessionToken(io, alloc, dir, session) catch return false;
    return true;
}
