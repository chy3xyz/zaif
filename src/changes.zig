//! Which files a task changed in its working directory.
//!
//! A run leaves a transcript of every command it ran, but no answer to the
//! question a person asks first: what did it actually touch? This module takes a
//! cheap snapshot of the tree before and after the run and diffs the two.
//!
//! A snapshot is relative path -> (size, mtime). That is not content: a rewrite
//! that lands on the same size and the same nanosecond is invisible, which is
//! fine for a summary and keeps the walk to one stat per file.

const std = @import("std");
const Io = std.Io;

pub const FileState = struct {
    size: u64,
    mtime_ns: i96,
};

pub const Snapshot = struct {
    files: std.StringHashMapUnmanaged(FileState) = .empty,
    /// The tree had more files than the cap, so the report is partial.
    truncated: bool = false,
    /// The root could not be opened at all.
    failed: bool = false,
};

pub const Diff = struct {
    added: []const []const u8 = &.{},
    modified: []const []const u8 = &.{},
    removed: []const []const u8 = &.{},
    truncated: bool = false,

    pub fn count(self: Diff) usize {
        return self.added.len + self.modified.len + self.removed.len;
    }
};

/// One task's worth of files. The walk stops here and says it did, rather than
/// spending seconds on a home directory.
pub const MAX_ENTRIES: usize = 20_000;
const MAX_DEPTH: usize = 12;

/// Directories that hold build output or dependencies rather than the project's
/// own files: listing them would bury the three lines that matter.
const SKIP_DIRS = [_][]const u8{ ".git", ".zig-cache", "zig-out", "node_modules", "__pycache__", ".venv" };

fn skippedDir(name: []const u8) bool {
    for (SKIP_DIRS) |skip| {
        if (std.mem.eql(u8, name, skip)) return true;
    }
    return false;
}

pub fn take(alloc: std.mem.Allocator, io: Io, root: []const u8, max_entries: usize) Snapshot {
    var snap: Snapshot = .{};
    const dir = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch {
        snap.failed = true;
        return snap;
    };
    defer dir.close(io);
    walk(alloc, io, dir, "", &snap, max_entries, 0) catch {
        snap.failed = true;
    };
    return snap;
}

fn walk(alloc: std.mem.Allocator, io: Io, dir: Io.Dir, prefix: []const u8, snap: *Snapshot, max_entries: usize, depth: usize) !void {
    if (depth > MAX_DEPTH) {
        snap.truncated = true;
        return;
    }
    var it = dir.iterate();
    while (true) {
        const entry = (it.next(io) catch break) orelse break;
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
        const rel = if (prefix.len == 0)
            try alloc.dupe(u8, entry.name)
        else
            try std.fmt.allocPrint(alloc, "{s}/{s}", .{ prefix, entry.name });
        // The snapshot takes the path only when it records the file; children of
        // a directory make their own strings, so the parent's is free here.
        var owned = false;
        defer if (!owned) alloc.free(rel);

        switch (entry.kind) {
            .directory => {
                if (skippedDir(entry.name)) continue;
                const sub = dir.openDir(io, entry.name, .{ .iterate = true }) catch continue;
                defer sub.close(io);
                try walk(alloc, io, sub, rel, snap, max_entries, depth + 1);
            },
            .file => {
                owned = try record(alloc, io, dir, entry.name, rel, snap, max_entries);
            },
            // A link points at something the walk is not responsible for, and a
            // dangling one would fail the stat anyway.
            .sym_link => continue,
            else => {
                // Some filesystems report .unknown; the stat settles it.
                const st = dir.statFile(io, entry.name, .{}) catch continue;
                if (st.kind == .directory) {
                    if (skippedDir(entry.name)) continue;
                    const sub = dir.openDir(io, entry.name, .{ .iterate = true }) catch continue;
                    defer sub.close(io);
                    try walk(alloc, io, sub, rel, snap, max_entries, depth + 1);
                } else if (st.kind == .file) {
                    owned = try putState(alloc, snap, rel, st.size, st.mtime.nanoseconds, max_entries);
                }
            },
        }
    }
}

fn record(alloc: std.mem.Allocator, io: Io, dir: Io.Dir, name: []const u8, rel: []const u8, snap: *Snapshot, max_entries: usize) !bool {
    const st = dir.statFile(io, name, .{}) catch return false;
    return try putState(alloc, snap, rel, st.size, st.mtime.nanoseconds, max_entries);
}

/// Returns whether the snapshot took ownership of `rel`.
fn putState(alloc: std.mem.Allocator, snap: *Snapshot, rel: []const u8, size: u64, mtime_ns: i96, max_entries: usize) !bool {
    if (snap.files.count() >= max_entries) {
        snap.truncated = true;
        return false;
    }
    try snap.files.put(alloc, rel, .{ .size = size, .mtime_ns = mtime_ns });
    return true;
}

pub fn deinit(snap: *Snapshot, alloc: std.mem.Allocator) void {
    var it = snap.files.keyIterator();
    while (it.next()) |key| alloc.free(key.*);
    snap.files.deinit(alloc);
    snap.* = .{};
}

fn lessThanStr(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// Both snapshots must be alive for the duration; the returned paths point into
/// them and into `alloc`.
pub fn diff(alloc: std.mem.Allocator, before: *const Snapshot, after: *const Snapshot) !Diff {
    var added: std.ArrayListUnmanaged([]const u8) = .empty;
    var modified: std.ArrayListUnmanaged([]const u8) = .empty;
    var removed: std.ArrayListUnmanaged([]const u8) = .empty;

    var ait = after.files.iterator();
    while (ait.next()) |entry| {
        if (before.files.get(entry.key_ptr.*)) |was| {
            if (was.size != entry.value_ptr.size or was.mtime_ns != entry.value_ptr.mtime_ns) {
                try modified.append(alloc, entry.key_ptr.*);
            }
        } else {
            try added.append(alloc, entry.key_ptr.*);
        }
    }
    var bit = before.files.iterator();
    while (bit.next()) |entry| {
        if (!after.files.contains(entry.key_ptr.*)) try removed.append(alloc, entry.key_ptr.*);
    }

    std.mem.sort([]const u8, added.items, {}, lessThanStr);
    std.mem.sort([]const u8, modified.items, {}, lessThanStr);
    std.mem.sort([]const u8, removed.items, {}, lessThanStr);

    return .{
        .added = try added.toOwnedSlice(alloc),
        .modified = try modified.toOwnedSlice(alloc),
        .removed = try removed.toOwnedSlice(alloc),
        .truncated = before.truncated or after.truncated,
    };
}

/// One line for the console: "3 files changed (1 added, 2 modified, 0 removed)".
pub fn summary(alloc: std.mem.Allocator, d: Diff) ![]const u8 {
    if (d.count() == 0) return try alloc.dupe(u8, "no files changed");
    const noun = if (d.count() == 1) "file" else "files";
    return try std.fmt.allocPrint(alloc, "{d} {s} changed ({d} added, {d} modified, {d} removed)", .{
        d.count(), noun, d.added.len, d.modified.len, d.removed.len,
    });
}

/// Markdown for result.md. Empty when nothing changed: a report that says only
/// "nothing" is not worth the line.
pub fn render(alloc: std.mem.Allocator, d: Diff, max_lines: usize) ![]const u8 {
    if (d.count() == 0) return "";
    var aw: std.Io.Writer.Allocating = .init(alloc);
    const w = &aw.writer;
    try w.writeAll("\n## Files changed\n\n");
    try w.print("{d} added, {d} modified, {d} removed\n\n", .{ d.added.len, d.modified.len, d.removed.len });

    var written: usize = 0;
    var hidden: usize = 0;
    const groups = [_]struct { label: []const u8, paths: []const []const u8 }{
        .{ .label = "added", .paths = d.added },
        .{ .label = "modified", .paths = d.modified },
        .{ .label = "removed", .paths = d.removed },
    };
    for (groups) |g| {
        for (g.paths) |p| {
            if (written >= max_lines) {
                hidden += 1;
                continue;
            }
            try w.print("- {s} `{s}`\n", .{ g.label, p });
            written += 1;
        }
    }
    if (hidden > 0) try w.print("- and {d} more\n", .{hidden});
    if (d.truncated) {
        try w.print("\n\n[harness] the tree passed {d} files, so this list is partial.\n", .{MAX_ENTRIES});
    }
    // The writer's buffer is usually larger than what was written; hand back an
    // exactly sized copy so the caller can free it like any other slice.
    var list = aw.toArrayList();
    defer list.deinit(alloc);
    return try alloc.dupe(u8, list.items);
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn testIo() Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn makeRoot(buf: []u8) []const u8 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
    const root = std.fmt.bufPrint(buf, "/tmp/zaif-changes-{d}-{d}", .{ ts.sec, ts.nsec }) catch return "/tmp";
    var zbuf: [128]u8 = undefined;
    if (root.len >= zbuf.len) return "/tmp";
    @memcpy(zbuf[0..root.len], root);
    zbuf[root.len] = 0;
    _ = std.c.mkdir(zbuf[0..root.len :0], 0o755);
    return root;
}

fn mkdirAt(alloc: std.mem.Allocator, root: []const u8, rel: []const u8) void {
    const p = std.fmt.allocPrint(alloc, "{s}/{s}", .{ root, rel }) catch return;
    defer alloc.free(p);
    var zbuf: [512]u8 = undefined;
    if (p.len >= zbuf.len) return;
    @memcpy(zbuf[0..p.len], p);
    zbuf[p.len] = 0;
    _ = std.c.mkdir(zbuf[0..p.len :0], 0o755);
}

fn writeAt(alloc: std.mem.Allocator, io: Io, root: []const u8, rel: []const u8, text: []const u8) !void {
    const p = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ root, rel });
    defer alloc.free(p);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = text });
}

test "a snapshot notices added, modified and removed files" {
    const alloc = testing.allocator;
    const io = testIo();
    var buf: [96]u8 = undefined;
    const root = makeRoot(&buf);
    defer Io.Dir.cwd().deleteTree(io, root) catch {};

    try writeAt(alloc, io, root, "a.txt", "one");
    try writeAt(alloc, io, root, "gone.txt", "bye");
    var before = take(alloc, io, root, MAX_ENTRIES);
    defer deinit(&before, alloc);
    try testing.expect(!before.failed);
    try testing.expectEqual(@as(usize, 2), before.files.count());

    try writeAt(alloc, io, root, "a.txt", "one plus more");
    try writeAt(alloc, io, root, "new.txt", "hi");
    const gone = try std.fmt.allocPrint(alloc, "{s}/gone.txt", .{root});
    defer alloc.free(gone);
    try Io.Dir.cwd().deleteFile(io, gone);
    var after = take(alloc, io, root, MAX_ENTRIES);
    defer deinit(&after, alloc);

    const d = try diff(alloc, &before, &after);
    defer {
        alloc.free(d.added);
        alloc.free(d.modified);
        alloc.free(d.removed);
    }
    try testing.expectEqual(@as(usize, 1), d.added.len);
    try testing.expectEqualStrings("new.txt", d.added[0]);
    try testing.expectEqual(@as(usize, 1), d.modified.len);
    try testing.expectEqualStrings("a.txt", d.modified[0]);
    try testing.expectEqual(@as(usize, 1), d.removed.len);
    try testing.expectEqualStrings("gone.txt", d.removed[0]);

    const text = try render(alloc, d, 10);
    defer alloc.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "## Files changed") != null);
    try testing.expect(std.mem.indexOf(u8, text, "1 added, 1 modified, 1 removed") != null);
    try testing.expect(std.mem.indexOf(u8, text, "- added `new.txt`") != null);
}

test "nothing changed renders nothing" {
    const alloc = testing.allocator;
    var snap = Snapshot{};
    const d = try diff(alloc, &snap, &snap);
    defer {
        alloc.free(d.added);
        alloc.free(d.modified);
        alloc.free(d.removed);
    }
    try testing.expectEqual(@as(usize, 0), d.count());
    const text = try render(alloc, d, 10);
    defer alloc.free(text);
    try testing.expectEqualStrings("", text);
    const line = try summary(alloc, d);
    defer alloc.free(line);
    try testing.expectEqualStrings("no files changed", line);
}

test "build output is left out of the report" {
    const alloc = testing.allocator;
    const io = testIo();
    var buf: [96]u8 = undefined;
    const root = makeRoot(&buf);
    defer Io.Dir.cwd().deleteTree(io, root) catch {};

    try writeAt(alloc, io, root, "keep.txt", "k");
    mkdirAt(alloc, root, "zig-out");
    try writeAt(alloc, io, root, "zig-out/artifact", "binary");
    mkdirAt(alloc, root, ".git");
    try writeAt(alloc, io, root, ".git/HEAD", "ref: main");

    var snap = take(alloc, io, root, MAX_ENTRIES);
    defer deinit(&snap, alloc);
    try testing.expect(snap.files.contains("keep.txt"));
    try testing.expect(!snap.files.contains("zig-out/artifact"));
    try testing.expect(!snap.files.contains(".git/HEAD"));
}

test "a nested file reports its relative path" {
    const alloc = testing.allocator;
    const io = testIo();
    var buf: [96]u8 = undefined;
    const root = makeRoot(&buf);
    defer Io.Dir.cwd().deleteTree(io, root) catch {};

    mkdirAt(alloc, root, "src");
    try writeAt(alloc, io, root, "src/main.zig", "x");
    var snap = take(alloc, io, root, MAX_ENTRIES);
    defer deinit(&snap, alloc);
    try testing.expect(snap.files.contains("src/main.zig"));
}
