//! Small OS helpers for the agent core: owner-only directories, wall-clock
//! milliseconds, a sha256 hex digest and the current working directory.

const std = @import("std");

/// Local copies of the two utils/home.zig helpers this module needs, so
/// src/ai stays a self-contained module (utils/home.zig belongs to the
/// `utils` module and cannot be imported from here in Zig 0.17).
pub fn ensureDirAll(alloc: std.mem.Allocator, path: []const u8) void {
    if (path.len == 0) return;
    var i: usize = if (path[0] == '/') 1 else 0;
    while (i <= path.len) : (i += 1) {
        if (i != path.len and path[i] != '/') continue;
        const prefix = path[0..i];
        const z = alloc.dupeSentinel(u8, prefix, 0) catch return;
        defer alloc.free(z);
        _ = std.c.mkdir(z.ptr, 0o700);
    }
}

/// mkdir keeps the mode of a directory that already exists, so a session made
/// before this change would stay world-readable; zaif owns these paths, so set
/// them owner-only explicitly.
pub fn chmodOwnerOnly(alloc: std.mem.Allocator, path: []const u8) void {
    if (path.len == 0) return;
    const z = alloc.dupeSentinel(u8, path, 0) catch return;
    defer alloc.free(z);
    _ = std.c.chmod(z.ptr, 0o700);
}

pub fn nowMs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divFloor(@as(i64, @intCast(ts.nsec)), std.time.ns_per_ms);
}

pub fn sha256Hex(alloc: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return try alloc.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
}

pub fn currentDirAlloc(alloc: std.mem.Allocator) ?[]const u8 {
    const Cwd = struct {
        extern "c" fn getcwd(buf: [*]u8, size: usize) ?[*:0]u8;
    };
    var buf: [4096]u8 = undefined;
    const p = Cwd.getcwd(&buf, buf.len) orelse return null;
    return alloc.dupe(u8, std.mem.span(p)) catch null;
}
