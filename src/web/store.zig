//! Token, port and gateway-state files for the in-repo web gateway.
//!
//! The on-disk formats match what the old archive wrote, so switching the
//! implementation does not log users out:
//!   - session tokens: <data>/remote_tokens/<session>.json, JSON
//!     {"token":"<64 hex>","created_at":<unix>,"read_only":false}
//!   - login tokens:   <config>/zeg/tokens/<name>.token, same JSON shape
//!   - listener port:  <data>/remote_tokens/<session>.port, decimal text
//!   - gateway state:  <cache>/zeg/gateway.state, "<ip> <port> <url|-> <pid|->"
//!
//! Files are created 0600. Writes go through a temporary file and rename so a
//! reader never sees half a token.

const std = @import("std");
const builtin = @import("builtin");

pub const Token = struct {
    raw: [64]u8,
    read_only: bool = false,
    created_at: i64 = 0,

    pub fn slice(self: *const Token) []const u8 {
        return &self.raw;
    }
};

pub const GatewayState = struct {
    ip: []const u8,
    port: u16,
    public_url: ?[]const u8 = null,
    pid: ?u32 = null,

    pub fn deinit(self: *GatewayState, alloc: std.mem.Allocator) void {
        alloc.free(self.ip);
        if (self.public_url) |u| alloc.free(u);
    }
};

pub const TokenError = error{
    InvalidToken,
    InvalidJson,
};

/// Parse the JSON shared by session and login token files. Unknown fields are
/// ignored so a newer writer can add fields without breaking older readers.
pub fn parseTokenJson(alloc: std.mem.Allocator, content: []const u8) !Token {
    const Parsed = struct {
        token: []const u8,
        created_at: i64 = 0,
        read_only: bool = false,
    };
    var parsed = std.json.parseFromSlice(Parsed, alloc, content, .{
        .ignore_unknown_fields = true,
    }) catch return error.InvalidJson;
    defer parsed.deinit();

    var out: Token = .{ .raw = undefined };
    if (!isHexToken(parsed.value.token)) return error.InvalidToken;
    @memcpy(out.raw[0..], parsed.value.token);
    out.created_at = parsed.value.created_at;
    out.read_only = parsed.value.read_only;
    return out;
}

pub fn formatTokenJson(alloc: std.mem.Allocator, token: Token) ![]u8 {
    return std.fmt.allocPrint(
        alloc,
        "{{\"token\":\"{s}\",\"created_at\":{d},\"read_only\":{s}}}",
        .{ token.slice(), token.created_at, if (token.read_only) "true" else "false" },
    );
}

pub fn isHexToken(s: []const u8) bool {
    if (s.len != 64) return false;
    for (s) |c| {
        if (!std.ascii.isHex(c)) return false;
    }
    return true;
}

pub fn sessionTokenPath(alloc: std.mem.Allocator, token_dir: []const u8, session: []const u8) ![]u8 {
    try validateSession(session);
    return std.fmt.allocPrint(alloc, "{s}/{s}.json", .{ token_dir, session });
}

pub fn portPath(alloc: std.mem.Allocator, token_dir: []const u8, session: []const u8) ![]u8 {
    try validateSession(session);
    return std.fmt.allocPrint(alloc, "{s}/{s}.port", .{ token_dir, session });
}

pub fn statePath(alloc: std.mem.Allocator, cache_dir: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "{s}/gateway.state", .{cache_dir});
}

/// Session names become file names under the token directory, so anything
/// that could escape it (a separator, a parent reference, a NUL) is refused.
pub fn isValidSessionName(session: []const u8) bool {
    if (session.len == 0 or session.len > 128) return false;
    if (std.mem.eql(u8, session, ".") or std.mem.eql(u8, session, "..")) return false;
    for (session) |c| {
        switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '.' => {},
            else => return false,
        }
    }
    return true;
}

fn validateSession(session: []const u8) !void {
    if (!isValidSessionName(session)) return error.InvalidSession;
}

/// Per-session tokens are secrets: the directory that holds them is created
/// 0700, and tightened when an older build or a backup restore left it group or
/// world readable.
fn ensureTokenDir(io: std.Io, token_dir: []const u8) !void {
    _ = try std.Io.Dir.cwd().createDirPathStatus(io, token_dir, .fromMode(0o700));
    if (builtin.os.tag == .windows) return;
    // mkdir keeps the mode of a directory that already exists, so tighten it
    // by path. Not through the directory handle: on Linux that handle can be
    // O_PATH, and fchmod on it fails with EBADF (which std turns into a panic
    // rather than an error).
    const z = std.heap.c_allocator.dupeSentinel(u8, token_dir, 0) catch return;
    defer std.heap.c_allocator.free(z);
    _ = std.c.chmod(z.ptr, 0o700);
}

pub fn loadOrCreateSessionToken(
    io: std.Io,
    alloc: std.mem.Allocator,
    token_dir: []const u8,
    session: []const u8,
) !Token {
    const path = try sessionTokenPath(alloc, token_dir, session);
    defer alloc.free(path);

    if (readFile(io, alloc, path)) |content| {
        defer alloc.free(content);
        if (parseTokenJson(alloc, content)) |token| return token else |_| {}
    }

    var raw: [32]u8 = undefined;
    io.randomSecure(&raw) catch io.random(&raw);
    const now = std.Io.Clock.real.now(io);
    const token: Token = .{ .raw = std.fmt.bytesToHex(raw, .lower), .created_at = @intCast(@divFloor(now.nanoseconds, 1_000_000_000)) };

    const json = try formatTokenJson(alloc, token);
    defer alloc.free(json);
    try ensureTokenDir(io, token_dir);
    try writeAtomic(io, alloc, path, json);
    return token;
}

/// Rewrite an existing session token file, e.g. to flip it to read-only.
/// Creates nothing: a session without a token has no browser access to change.
pub fn writeSessionToken(io: std.Io, alloc: std.mem.Allocator, token_dir: []const u8, session: []const u8, token: Token) !void {
    const path = try sessionTokenPath(alloc, token_dir, session);
    defer alloc.free(path);
    const json = try formatTokenJson(alloc, token);
    defer alloc.free(json);
    try ensureTokenDir(io, token_dir);
    try writeAtomic(io, alloc, path, json);
}

pub fn deleteSessionToken(io: std.Io, alloc: std.mem.Allocator, token_dir: []const u8, session: []const u8) !void {
    const path = try sessionTokenPath(alloc, token_dir, session);
    defer alloc.free(path);
    std.Io.Dir.deleteFileAbsolute(io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    const port = try portPath(alloc, token_dir, session);
    defer alloc.free(port);
    std.Io.Dir.deleteFileAbsolute(io, port) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

/// Read <session>.json without creating it. Used by the gateway, which must
/// not mint tokens for sessions nobody asked to expose.
pub fn readSessionToken(io: std.Io, alloc: std.mem.Allocator, token_dir: []const u8, session: []const u8) ?Token {
    const path = sessionTokenPath(alloc, token_dir, session) catch return null;
    defer alloc.free(path);
    const content = readFile(io, alloc, path) orelse return null;
    defer alloc.free(content);
    return parseTokenJson(alloc, content) catch null;
}

pub fn saveSessionPort(io: std.Io, alloc: std.mem.Allocator, token_dir: []const u8, session: []const u8, port: u16) !void {
    const path = try portPath(alloc, token_dir, session);
    defer alloc.free(path);
    var buf: [8]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "{d}\n", .{port});
    try writeAtomic(io, alloc, path, text);
}

pub fn readSessionPort(io: std.Io, alloc: std.mem.Allocator, token_dir: []const u8, session: []const u8) ?u16 {
    const path = portPath(alloc, token_dir, session) catch return null;
    defer alloc.free(path);
    const content = readFile(io, alloc, path) orelse return null;
    defer alloc.free(content);
    return std.fmt.parseInt(u16, std.mem.trim(u8, content, " \t\r\n"), 10) catch null;
}

/// The web channel is on when the session has a token and a live listener
/// port recorded. The --down command removes both.
pub fn sessionChannelOn(io: std.Io, alloc: std.mem.Allocator, token_dir: []const u8, session: []const u8) bool {
    const token_path = sessionTokenPath(alloc, token_dir, session) catch return false;
    defer alloc.free(token_path);
    const content = readFile(io, alloc, token_path) orelse return false;
    alloc.free(content);
    return readSessionPort(io, alloc, token_dir, session) != null;
}

/// One attach-count line in <cache>/live-<port>.state.
pub const LiveSession = struct {
    name: []u8,
    count: u32,
};

pub fn liveStatePath(alloc: std.mem.Allocator, cache_dir: []const u8, port: u16) ![]u8 {
    return std.fmt.allocPrint(alloc, "{s}/live-{d}.state", .{ cache_dir, port });
}

/// Mirror of the sessions that currently have at least one browser attached.
/// Written by the gateway so `zeg web --status` and the supervisor can read it
/// without talking to the gateway process.
pub fn writeLiveState(
    io: std.Io,
    alloc: std.mem.Allocator,
    cache_dir: []const u8,
    port: u16,
    sessions: []const LiveSession,
) !void {
    const path = try liveStatePath(alloc, cache_dir, port);
    defer alloc.free(path);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    for (sessions) |s| {
        if (s.count == 0) continue;
        try out.print(alloc, "{s} {d}\n", .{ s.name, s.count });
    }
    try writeAtomic(io, alloc, path, out.items);
}

pub fn readLiveState(io: std.Io, alloc: std.mem.Allocator, cache_dir: []const u8, port: u16) ![]LiveSession {
    const path = try liveStatePath(alloc, cache_dir, port);
    defer alloc.free(path);
    const content = readFile(io, alloc, path) orelse return &.{};
    defer alloc.free(content);

    var out: std.ArrayList(LiveSession) = .empty;
    errdefer {
        for (out.items) |s| alloc.free(s.name);
        out.deinit(alloc);
    }
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const sp = std.mem.lastIndexOfScalar(u8, line, ' ') orelse continue;
        const name = std.mem.trim(u8, line[0..sp], " \t");
        if (name.len == 0) continue;
        const count = std.fmt.parseInt(u32, std.mem.trim(u8, line[sp + 1 ..], " \t"), 10) catch continue;
        if (count == 0) continue;
        const copy = alloc.dupe(u8, name) catch continue;
        try out.append(alloc, .{ .name = copy, .count = count });
    }
    return out.toOwnedSlice(alloc);
}

pub fn freeLiveState(alloc: std.mem.Allocator, sessions: []LiveSession) void {
    for (sessions) |s| alloc.free(s.name);
    alloc.free(sessions);
}

pub fn writeGatewayState(io: std.Io, alloc: std.mem.Allocator, cache_dir: []const u8, state: GatewayState) !void {
    const path = try statePath(alloc, cache_dir);
    defer alloc.free(path);
    const pid_text = if (state.pid) |pid| try std.fmt.allocPrint(alloc, "{d}", .{pid}) else try alloc.dupe(u8, "-");
    defer alloc.free(pid_text);
    const text = try std.fmt.allocPrint(alloc, "{s} {d} {s} {s}\n", .{
        state.ip,
        state.port,
        state.public_url orelse "-",
        pid_text,
    });
    defer alloc.free(text);
    try writeAtomic(io, alloc, path, text);
}

pub fn readGatewayState(io: std.Io, alloc: std.mem.Allocator, cache_dir: []const u8) ?GatewayState {
    const path = statePath(alloc, cache_dir) catch return null;
    defer alloc.free(path);
    const content = readFile(io, alloc, path) orelse return null;
    defer alloc.free(content);
    return parseGatewayState(alloc, content);
}

pub fn parseGatewayState(alloc: std.mem.Allocator, content: []const u8) ?GatewayState {
    var it = std.mem.tokenizeAny(u8, content, " \t\r\n");
    const ip = it.next() orelse return null;
    const port_s = it.next() orelse return null;
    const url_s = it.next() orelse return null;
    const pid_s = it.next() orelse return null;
    if (it.next() != null) return null;

    const port = std.fmt.parseInt(u16, port_s, 10) catch return null;
    const ip_copy = alloc.dupe(u8, ip) catch return null;
    errdefer alloc.free(ip_copy);
    const public_url: ?[]const u8 = if (std.mem.eql(u8, url_s, "-"))
        null
    else
        alloc.dupe(u8, url_s) catch return null;
    const pid: ?u32 = if (std.mem.eql(u8, pid_s, "-"))
        null
    else
        std.fmt.parseInt(u32, pid_s, 10) catch null;
    return .{ .ip = ip_copy, .port = port, .public_url = public_url, .pid = pid };
}

fn readFile(io: std.Io, alloc: std.mem.Allocator, path: []const u8) ?[]u8 {
    // No-follow keeps a symlink planted in the token directory from redirecting
    // the read at, say, /etc/shadow. Windows has no equivalent flag here.
    if (builtin.os.tag != .windows) {
        const fd = std.posix.openat(std.posix.AT.FDCWD, path, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, 0) catch return null;
        const file = std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } };
        defer file.close(io);
        var buf: [4096]u8 = undefined;
        const n = std.posix.read(fd, &buf) catch return null;
        return alloc.dupe(u8, buf[0..n]) catch null;
    }
    const file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch return null;
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    const n = file.readPositionalAll(io, &buf, 0) catch return null;
    return alloc.dupe(u8, buf[0..n]) catch null;
}

fn writeAtomic(io: std.Io, alloc: std.mem.Allocator, path: []const u8, data: []const u8) !void {
    var tag_bytes: [8]u8 = undefined;
    io.random(&tag_bytes);
    const tag = std.mem.readInt(u64, &tag_bytes, .little);
    const tmp = try std.fmt.allocPrint(alloc, "{s}.tmp.{x}", .{ path, tag });
    defer alloc.free(tmp);
    errdefer std.Io.Dir.deleteFileAbsolute(io, tmp) catch {};

    var file = try std.Io.Dir.createFileAbsolute(io, tmp, .{
        .exclusive = true,
        .permissions = .fromMode(0o600),
    });
    try file.writeStreamingAll(io, data);
    file.close(io);
    try std.Io.Dir.renameAbsolute(tmp, path, io);
}

// ===========================================================================
// Tests
// ===========================================================================

test "zaif web store parses token json" {
    const alloc = std.testing.allocator;
    const token = try parseTokenJson(alloc, "{\"token\":\"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\"," ++
        "\"created_at\":1700000000,\"read_only\":true,\"future\":1}");
    try std.testing.expectEqualStrings(
        "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
        token.slice(),
    );
    try std.testing.expect(token.read_only);
    try std.testing.expectEqual(@as(i64, 1700000000), token.created_at);

    try std.testing.expectError(error.InvalidToken, parseTokenJson(alloc, "{\"token\":\"abc\"}"));
    try std.testing.expectError(error.InvalidJson, parseTokenJson(alloc, "not json"));
}

test "zaif web store roundtrips a session token with 0600" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "tokens");
    const base = try tmp.dir.realPathFileAlloc(io, "tokens", std.testing.allocator);
    defer std.testing.allocator.free(base);

    const token = try loadOrCreateSessionToken(io, std.testing.allocator, base, "work");
    const again = try loadOrCreateSessionToken(io, std.testing.allocator, base, "work");
    try std.testing.expectEqualStrings(token.slice(), again.slice());

    const path = try sessionTokenPath(std.testing.allocator, base, "work");
    defer std.testing.allocator.free(path);
    const stat = try std.Io.Dir.cwd().statFile(io, path, .{});
    try std.testing.expectEqual(@as(u32, 0o600), stat.permissions.toMode() & 0o777);

    try saveSessionPort(io, std.testing.allocator, base, "work", 2010);
    try std.testing.expectEqual(@as(?u16, 2010), readSessionPort(io, std.testing.allocator, base, "work"));
    try std.testing.expect(sessionChannelOn(io, std.testing.allocator, base, "work"));

    try deleteSessionToken(io, std.testing.allocator, base, "work");
    try std.testing.expect(!sessionChannelOn(io, std.testing.allocator, base, "work"));
}

test "zaif web store flips a session token to read-only" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "tokens");
    const base = try tmp.dir.realPathFileAlloc(io, "tokens", std.testing.allocator);
    defer std.testing.allocator.free(base);

    var token = try loadOrCreateSessionToken(io, std.testing.allocator, base, "work");
    try std.testing.expect(!token.read_only);
    token.read_only = true;
    try writeSessionToken(io, std.testing.allocator, base, "work", token);

    const reread = readSessionToken(io, std.testing.allocator, base, "work").?;
    try std.testing.expect(reread.read_only);
    try std.testing.expectEqualStrings(token.slice(), reread.slice());

    // The rewritten file stays private.
    const path = try sessionTokenPath(std.testing.allocator, base, "work");
    defer std.testing.allocator.free(path);
    const stat = try std.Io.Dir.cwd().statFile(io, path, .{});
    try std.testing.expectEqual(@as(u32, 0o600), stat.permissions.toMode() & 0o777);
}

test "zaif web store keeps the token directory private" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const base = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(base);

    // A directory an older build or a restore left readable by everyone.
    const loose = try std.fmt.allocPrint(std.testing.allocator, "{s}/loose", .{base});
    defer std.testing.allocator.free(loose);
    try tmp.dir.createDirPath(io, "loose");
    // Path based on purpose: a directory handle can be O_PATH on Linux, where
    // fchmod fails with EBADF.
    const loose_z = try std.testing.allocator.dupeSentinel(u8, loose, 0);
    defer std.testing.allocator.free(loose_z);
    try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(loose_z.ptr, 0o755));

    _ = try loadOrCreateSessionToken(io, std.testing.allocator, loose, "work");
    const stat = try std.Io.Dir.cwd().statFile(io, loose, .{});
    try std.testing.expectEqual(@as(u32, 0o700), stat.permissions.toMode() & 0o777);

    // A directory that does not exist yet, parents included.
    const nested = try std.fmt.allocPrint(std.testing.allocator, "{s}/a/b/tokens", .{base});
    defer std.testing.allocator.free(nested);
    _ = try loadOrCreateSessionToken(io, std.testing.allocator, nested, "work");
    const nested_stat = try std.Io.Dir.cwd().statFile(io, nested, .{});
    try std.testing.expectEqual(@as(u32, 0o700), nested_stat.permissions.toMode() & 0o777);
}

test "zaif web store rejects path-like session names" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.InvalidSession, sessionTokenPath(alloc, "/tmp/x", "../evil"));
    try std.testing.expectError(error.InvalidSession, sessionTokenPath(alloc, "/tmp/x", "a/b"));
}

test "zaif web store roundtrips gateway state" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const base = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(base);

    const state = GatewayState{ .ip = "127.0.0.1", .port = 2010, .public_url = null, .pid = 61490 };
    try writeGatewayState(io, alloc, base, state);
    var got = readGatewayState(io, alloc, base) orelse return error.TestUnexpectedResult;
    defer got.deinit(alloc);
    try std.testing.expectEqualStrings("127.0.0.1", got.ip);
    try std.testing.expectEqual(@as(u16, 2010), got.port);
    try std.testing.expect(got.public_url == null);
    try std.testing.expectEqual(@as(?u32, 61490), got.pid);

    try std.testing.expect(parseGatewayState(alloc, "127.0.0.1 2010 -") == null);
}

test "zaif web store reads files the prebuilt gateway wrote" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const base = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(base);

    // A session token serialised by libzeg_web_gateway.a: token, created_at
    // and read_only, in that order, with no other fields.
    try tmp.dir.writeFile(io, .{
        .sub_path = "legacy.json",
        .data = "{\"token\":\"" ++ "0123456789abcdef" ++ "0123456789abcdef" ++
            "0123456789abcdef" ++ "0123456789abcdef" ++ "\",\"created_at\":1733932800,\"read_only\":false}",
    });
    const token = readSessionToken(io, alloc, base, "legacy") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 64), token.slice().len);
    try std.testing.expectEqualStrings("0123456789abcdef" ++ "0123456789abcdef" ++ "0123456789abcdef" ++ "0123456789abcdef", token.slice());
    try std.testing.expect(!token.read_only);
    try std.testing.expectEqual(@as(i64, 1733932800), token.created_at);

    // The gateway state line: "<ip> <port> <public-url|-> <pid|->".
    try tmp.dir.writeFile(io, .{ .sub_path = "gateway.state", .data = "127.0.0.1 2010 - 61490\n" });
    var state = readGatewayState(io, alloc, base) orelse return error.TestUnexpectedResult;
    defer state.deinit(alloc);
    try std.testing.expectEqualStrings("127.0.0.1", state.ip);
    try std.testing.expectEqual(@as(u16, 2010), state.port);
    try std.testing.expectEqual(@as(?u32, 61490), state.pid);

    // Live counts: "<session> <count>" lines, blank lines and zero counts
    // dropped.
    try tmp.dir.writeFile(io, .{
        .sub_path = "live-2010.state",
        .data = "work 2\nidle 0\n\nbroken\n",
    });
    const live = try readLiveState(io, alloc, base, 2010);
    defer freeLiveState(alloc, live);
    try std.testing.expectEqual(@as(usize, 1), live.len);
    try std.testing.expectEqualStrings("work", live[0].name);
    try std.testing.expectEqual(@as(u32, 2), live[0].count);
}

test "zaif web store mirrors live counts" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const base = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(base);

    const sessions = [_]LiveSession{
        .{ .name = @constCast("work"), .count = 2 },
        .{ .name = @constCast("idle"), .count = 0 },
    };
    try writeLiveState(io, alloc, base, 2010, &sessions);
    const got = try readLiveState(io, alloc, base, 2010);
    defer freeLiveState(alloc, got);
    try std.testing.expectEqual(@as(usize, 1), got.len);
    try std.testing.expectEqualStrings("work", got[0].name);
    try std.testing.expectEqual(@as(u32, 2), got[0].count);
}
