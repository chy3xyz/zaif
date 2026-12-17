//! zcli bridge: detection for the zcli meta-CLI and the checks the prompt uses
//! to decide whether the workdir is a zcli project.

const std = @import("std");
const Io = std.Io;
const bash_tool = @import("bash_tool.zig");

/// A build.zig.zon is small; one bounded read per directory is cheap.
const max_zon_bytes: usize = 512 * 1024;
const max_walk_depth: usize = 8;

/// True when the `zcli` meta-CLI is on PATH.
pub fn onPath(alloc: std.mem.Allocator, io: Io) !bool {
    const found = try bash_tool.resolveExecutable(alloc, io, "zcli", null);
    if (found) |path| alloc.free(path);
    return found != null;
}

fn absoluteDir(alloc: std.mem.Allocator, io: Io, dir: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(dir)) return try alloc.dupe(u8, dir);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = Io.Dir.cwd().realPath(io, &buf) catch return try alloc.dupe(u8, dir);
    if (dir.len == 0 or std.mem.eql(u8, dir, ".")) return try alloc.dupe(u8, buf[0..n]);
    return try std.fmt.allocPrint(alloc, "{s}/{s}", .{ buf[0..n], dir });
}

/// A zcli project has a build.zig.zon naming zcli, or a src/commands
/// directory (files are commands, folders are groups). Either signal is enough:
/// a project that has not added a dependency yet still has commands on disk.
fn looksLikeZcli(alloc: std.mem.Allocator, io: Io, dir: []const u8) !bool {
    const zon_path = try std.fmt.allocPrint(alloc, "{s}/build.zig.zon", .{dir});
    defer alloc.free(zon_path);
    if (Io.Dir.cwd().readFileAlloc(io, zon_path, alloc, .limited(max_zon_bytes))) |text| {
        defer alloc.free(text);
        if (std.mem.indexOf(u8, text, "zcli") != null) return true;
    } else |_| {}

    const commands_path = try std.fmt.allocPrint(alloc, "{s}/src/commands", .{dir});
    defer alloc.free(commands_path);
    if (Io.Dir.cwd().openDir(io, commands_path, .{})) |commands| {
        commands.close(io);
        return true;
    } else |_| {}
    return false;
}

/// True when the workdir, or one of its parents, looks like a zcli project.
/// The walk stops at the checkout root (a .git entry) so a parent checkout
/// cannot claim the task.
pub fn isProject(alloc: std.mem.Allocator, io: Io, workdir: []const u8) !bool {
    const start = try absoluteDir(alloc, io, workdir);
    defer alloc.free(start);

    var dir: []const u8 = start;
    var depth: usize = 0;
    while (depth < max_walk_depth) : (depth += 1) {
        if (try looksLikeZcli(alloc, io, dir)) return true;

        const git_path = try std.fmt.allocPrint(alloc, "{s}/.git", .{dir});
        defer alloc.free(git_path);
        if (Io.Dir.cwd().access(io, git_path, .{})) |_| return false else |_| {}

        const parent = std.fs.path.dirname(dir) orelse break;
        if (parent.len == 0 or std.mem.eql(u8, parent, dir)) break;
        dir = parent;
    }
    return false;
}

test "a build.zig.zon naming zcli makes a project, also from a subdirectory" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = ".{ .dependencies = .{ .zcli = .{ .url = \"https://example.invalid/zcli\" } } }\n" });
    try tmp.dir.createDirPath(io, "src/lib/deep");
    const nested = try tmp.dir.realPathFileAlloc(io, "src/lib/deep", alloc);
    defer alloc.free(nested);
    try std.testing.expect(try isProject(alloc, io, nested));

    // A build.zig.zon of somebody else is not a zcli project.
    var plain = std.testing.tmpDir(.{});
    defer plain.cleanup();
    try plain.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = ".{ .name = .other }\n" });
    try plain.dir.writeFile(io, .{ .sub_path = "build.zig", .data = "" });
    const plain_path = try plain.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(plain_path);
    try std.testing.expect(!try isProject(alloc, io, plain_path));
}

test "a src/commands directory alone makes a zcli project" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/commands");
    const base = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(base);
    try std.testing.expect(try isProject(alloc, io, base));
}

test "the zcli project walk stops at the checkout root" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = "zcli\n" });
    try tmp.dir.createDirPath(io, "child/.git");
    try tmp.dir.createDirPath(io, "child/src");
    const child = try tmp.dir.realPathFileAlloc(io, "child/src", alloc);
    defer alloc.free(child);
    try std.testing.expect(!try isProject(alloc, io, child));

    // Without the checkout boundary the same subdirectory sees the parent.
    try tmp.dir.deleteTree(io, "child/.git");
    try std.testing.expect(try isProject(alloc, io, child));
}

test "onPath finds a zcli stub on PATH" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir);

    const Env = struct {
        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };
    const old = std.c.getenv("PATH");
    const saved: [:0]u8 = try alloc.dupeSentinel(u8, if (old) |p| std.mem.span(p) else "", 0);
    defer alloc.free(saved);
    defer {
        if (old != null) _ = Env.setenv("PATH", saved.ptr, 1) else _ = Env.unsetenv("PATH");
    }

    const path_z = try alloc.dupeSentinel(u8, dir, 0);
    defer alloc.free(path_z);
    _ = Env.setenv("PATH", path_z.ptr, 1);
    try std.testing.expect(!try onPath(alloc, io));

    const stub_path = try std.fmt.allocPrint(alloc, "{s}/zcli", .{dir});
    defer alloc.free(stub_path);
    try tmp.dir.writeFile(io, .{ .sub_path = "zcli", .data = "#!/bin/sh\nexit 0\n" });
    const stub_z = try alloc.dupeSentinel(u8, stub_path, 0);
    defer alloc.free(stub_z);
    _ = std.c.chmod(stub_z.ptr, 0o755);
    try std.testing.expect(try onPath(alloc, io));
}
