//! Small shared helpers used by the CLI subcommands and the agent core:
//! stdout writes, wall-clock milliseconds, owner-only chmod, absolute paths,
//! PATH lookup and sha256 hex digests. This module imports only std.
//!
//! Domain helpers that merely share a name (the several JSON writers, for
//! example) stay with their own data types in their own modules.

const std = @import("std");

/// Best-effort write to fd 1, retrying short writes. A failed write is
/// ignored: callers print CLI output and have no error path to report it.
pub fn stdoutWrite(text: []const u8) void {
    const Cw = struct {
        extern "c" fn write(fd: i32, buf: [*]const u8, count: usize) isize;
    };
    var written: usize = 0;
    while (written < text.len) {
        const n = Cw.write(1, text.ptr + written, text.len - written);
        if (n <= 0) return;
        written += @intCast(n);
    }
}

/// Wall-clock milliseconds since the Unix epoch.
pub fn nowMs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divFloor(@as(i64, @intCast(ts.nsec)), std.time.ns_per_ms);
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

/// Resolve a workdir against the process cwd; the result is allocated. A
/// failed realPath falls back to the input as given.
pub fn absoluteDir(alloc: std.mem.Allocator, io: std.Io, dir: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(dir)) return try alloc.dupe(u8, dir);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = std.Io.Dir.cwd().realPath(io, &buf) catch return try alloc.dupe(u8, dir);
    if (dir.len == 0 or std.mem.eql(u8, dir, ".")) return try alloc.dupe(u8, buf[0..n]);
    return try std.fmt.allocPrint(alloc, "{s}/{s}", .{ buf[0..n], dir });
}

/// Resolve a bare command against PATH: posix_spawn does no PATH lookup of
/// its own when a custom environ map is given, so a bare command can fail
/// with FileNotFound. A name containing '/' is returned as null and used as
/// given by the caller. Returns null when no PATH entry contains the name.
pub fn resolveExecutable(alloc: std.mem.Allocator, io: std.Io, name: []const u8, environ: ?*const std.process.Environ.Map) !?[]u8 {
    if (std.mem.indexOfScalar(u8, name, '/') != null) return null;
    const path: []const u8 = blk: {
        if (environ) |env| {
            if (env.get("PATH")) |p| break :blk p;
            break :blk "/usr/bin:/bin:/usr/sbin:/sbin";
        }
        break :blk if (std.c.getenv("PATH")) |p| std.mem.span(p) else "/usr/bin:/bin:/usr/sbin:/sbin";
    };
    var it = std.mem.tokenizeScalar(u8, path, ':');
    while (it.next()) |dir_p| {
        const cand = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir_p, name });
        std.Io.Dir.accessAbsolute(io, cand, .{}) catch {
            alloc.free(cand);
            continue;
        };
        return cand;
    }
    return null;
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

test "sha256Hex hashes bytes as lowercase hex" {
    const alloc = std.testing.allocator;
    const got = try sha256Hex(alloc, "abc");
    defer alloc.free(got);
    try std.testing.expectEqualStrings("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", got);
}

test "chmodOwnerOnly tightens an existing directory" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(base);
    const path = try std.fmt.allocPrint(alloc, "{s}/loose", .{base});
    defer alloc.free(path);
    try tmp.dir.createDirPath(io, "loose");
    const z = try alloc.dupeSentinel(u8, path, 0);
    defer alloc.free(z);
    try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(z.ptr, 0o755));
    chmodOwnerOnly(alloc, path);
    const st = try std.Io.Dir.cwd().statFile(io, path, .{});
    try std.testing.expectEqual(@as(u32, 0o700), st.permissions.toMode() & 0o777);
}

test "absoluteDir keeps an absolute path and resolves a relative one against cwd" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const kept = try absoluteDir(alloc, io, "/tmp/zaif-helper-abs");
    defer alloc.free(kept);
    try std.testing.expectEqualStrings("/tmp/zaif-helper-abs", kept);

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = std.Io.Dir.cwd().realPath(io, &buf) catch return error.CwdUnavailable;
    const dot = try absoluteDir(alloc, io, ".");
    defer alloc.free(dot);
    try std.testing.expectEqualStrings(buf[0..n], dot);
    const sub = try absoluteDir(alloc, io, "sub");
    defer alloc.free(sub);
    const expected = try std.fmt.allocPrint(alloc, "{s}/sub", .{buf[0..n]});
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, sub);
}

test "resolveExecutable searches the given PATH" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "tool", .data = "#!/bin/sh\n", .flags = .{ .permissions = .fromMode(0o700) } });
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(root);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("PATH", root);
    const found = try resolveExecutable(alloc, io, "tool", &env);
    defer if (found) |p| alloc.free(p);
    const expected = try std.fmt.allocPrint(alloc, "{s}/tool", .{root});
    defer alloc.free(expected);
    try std.testing.expect(found != null);
    try std.testing.expectEqualStrings(expected, found.?);
    try std.testing.expect((try resolveExecutable(alloc, io, "no-such-zaif-helper", &env)) == null);
    try std.testing.expect((try resolveExecutable(alloc, io, "/bin/sh", &env)) == null);
}

test "currentDirAlloc returns an absolute path" {
    const alloc = std.testing.allocator;
    const got = currentDirAlloc(alloc) orelse return error.CwdUnavailable;
    defer alloc.free(got);
    try std.testing.expect(std.fs.path.isAbsolute(got));
    try std.testing.expect(nowMs() > 0);
}
