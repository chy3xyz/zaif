//! The life log: one JSON line per finished task.
//!
//! It answers "what was done, for which project, with which outcome" for the
//! whole AI directory: <root>/life.log. A line carries the task's first line,
//! its session and workdir, the outcome, the per-task turn/token/cost delta
//! and the model. `zaif log [--json] [--limit N] [--session NAME]` reads it.

const std = @import("std");
const Io = std.Io;
const config = @import("config.zig");
const session_mod = @import("session.zig");

/// Longest task text a line keeps.
pub const max_task_chars: usize = 200;

pub const Entry = struct {
    ts: []const u8,
    session: []const u8,
    workdir: []const u8,
    outcome: []const u8,
    turns: u32,
    input_tokens: u64,
    cached_tokens: u64,
    output_tokens: u64,
    cost_usd: f64,
    cost_known: bool,
    model: []const u8,
    task: []const u8,
    /// Instruction-source paths the guard saw change during this task.
    /// Written as instruction_changes only when it is not empty.
    instruction_changes: []const []const u8 = &.{},
};

pub fn logPath(alloc: std.mem.Allocator, base: []const u8) ![]const u8 {
    return std.fmt.allocPrint(alloc, "{s}/life.log", .{base});
}

/// ISO-8601 UTC from a nanosecond epoch stamp: "2026-12-17T08:15:00Z".
pub fn isoTimestamp(buf: []u8, ns: i96) []const u8 {
    const secs: u64 = @intCast(@max(0, @divFloor(ns, std.time.ns_per_s)));
    const es = std.time.epoch.EpochSeconds{ .secs = secs };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        yd.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
    }) catch "";
}

/// The task as one clipped line: text before the first newline, trimmed, and
/// at most max_task_chars long.
pub fn taskLine(alloc: std.mem.Allocator, text: []const u8) ![]const u8 {
    var end: usize = text.len;
    if (std.mem.indexOfScalar(u8, text, '\n')) |i| end = i;
    const line = std.mem.trim(u8, text[0..end], " \t\r");
    if (line.len <= max_task_chars) return alloc.dupe(u8, line);
    return std.fmt.allocPrint(alloc, "{s}...", .{line[0..max_task_chars]});
}

/// Append one line to the life log. The file is created owner-only; an
/// exclusive lock and a write at the current length keep concurrent zaif
/// processes from overwriting each other's lines.
pub fn append(alloc: std.mem.Allocator, io: Io, path: []const u8, e: Entry) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var om: std.json.ObjectMap = .{};
    try om.put(a, "ts", .{ .string = e.ts });
    try om.put(a, "session", .{ .string = e.session });
    try om.put(a, "workdir", .{ .string = e.workdir });
    try om.put(a, "outcome", .{ .string = e.outcome });
    try om.put(a, "turns", .{ .integer = @intCast(e.turns) });
    try om.put(a, "input_tokens", .{ .integer = @intCast(e.input_tokens) });
    try om.put(a, "cached_tokens", .{ .integer = @intCast(e.cached_tokens) });
    try om.put(a, "output_tokens", .{ .integer = @intCast(e.output_tokens) });
    try om.put(a, "cost_usd", .{ .float = e.cost_usd });
    try om.put(a, "cost_known", .{ .bool = e.cost_known });
    try om.put(a, "model", .{ .string = e.model });
    try om.put(a, "task", .{ .string = e.task });
    if (e.instruction_changes.len > 0) {
        var arr = std.json.Array.init(a);
        for (e.instruction_changes) |p| try arr.append(.{ .string = p });
        try om.put(a, "instruction_changes", .{ .array = arr });
    }
    var aw: std.Io.Writer.Allocating = .init(a);
    try std.json.Stringify.value(std.json.Value{ .object = om }, .{}, &aw.writer);
    try aw.writer.writeByte('\n');

    const f = try Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .read = true, .permissions = config.file_permissions });
    defer f.close(io);
    try f.lock(io, .exclusive);
    defer f.unlock(io);
    const end = try f.length(io);
    try f.writePositionalAll(io, aw.written(), end);
}

pub const Options = struct { session: ?[]const u8 = null, json: bool = false, limit: ?u32 = null };

fn strField(v: std.json.Value, key: []const u8) []const u8 {
    if (v != .object) return "";
    const f = v.object.get(key) orelse return "";
    return switch (f) {
        .string => |s| s,
        else => "",
    };
}

fn intField(v: std.json.Value, key: []const u8) i64 {
    if (v != .object) return 0;
    const f = v.object.get(key) orelse return 0;
    return switch (f) {
        .integer => |i| i,
        else => 0,
    };
}

/// The cost column, or n/a when the model had no price.
fn fmtCost(buf: []u8, v: std.json.Value) []const u8 {
    if (v != .object) return "n/a";
    if (v.object.get("cost_known")) |f| if (f == .bool and !f.bool) return "n/a";
    const f = v.object.get("cost_usd") orelse return "n/a";
    const num: f64 = switch (f) {
        .float => |x| x,
        .integer => |i| @floatFromInt(i),
        else => return "n/a",
    };
    return std.fmt.bufPrint(buf, "${d:.4}", .{num}) catch "n/a";
}

/// `zaif log [--json] [--limit N] [--session NAME]`: the newest entries of the
/// life log, in the order they were written (last N, default 20; 0 = all).
pub fn run(alloc: std.mem.Allocator, io: Io, opts: Options) !u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const base = try session_mod.resolveBase(a);
    const path = try logPath(a, base);
    const raw = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 << 20)) catch |err| switch (err) {
        error.FileNotFound => {
            std.debug.print("zaif: no life log yet at {s}\n", .{path});
            return 0;
        },
        else => return err,
    };

    var vals: std.ArrayList(std.json.Value) = .empty;
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |line| {
        if (std.mem.trim(u8, line, " \t\r").len == 0) continue;
        const v = std.json.parseFromSliceLeaky(std.json.Value, a, line, .{}) catch continue;
        if (v != .object) continue;
        if (opts.session) |s| {
            const sv = v.object.get("session") orelse continue;
            if (sv != .string or !std.mem.eql(u8, sv.string, s)) continue;
        }
        try vals.append(a, v);
    }

    const limit: usize = if (opts.limit) |l| @intCast(l) else 20;
    const start = if (limit == 0 or vals.items.len <= limit) 0 else vals.items.len - limit;
    const shown = vals.items[start..];

    var aw: std.Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    if (opts.json) {
        var arr = std.json.Array.init(a);
        for (shown) |v| try arr.append(v);
        try std.json.Stringify.value(std.json.Value{ .array = arr }, .{ .whitespace = .indent_2 }, w);
        try w.writeAll("\n");
    } else if (shown.len == 0) {
        try w.print("no life log entries{s}\n", .{if (opts.session != null) " for that session" else ""});
    } else {
        for (shown) |v| {
            var cbuf: [32]u8 = undefined;
            try w.print("{s}  {s}  {s}  {d}t  {s}  {s}  {s}  {s}\n", .{
                strField(v, "ts"),
                strField(v, "session"),
                strField(v, "outcome"),
                intField(v, "turns"),
                fmtCost(&cbuf, v),
                strField(v, "model"),
                strField(v, "workdir"),
                strField(v, "task"),
            });
        }
    }
    stdoutWrite(aw.written());
    return 0;
}

fn stdoutWrite(text: []const u8) void {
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

test "isoTimestamp formats UTC" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("1970-01-01T00:00:00Z", isoTimestamp(&buf, 0));
    try std.testing.expectEqualStrings("2021-07-01T17:11:13Z", isoTimestamp(&buf, 1625159473 * std.time.ns_per_s));
}

test "taskLine keeps only the first line and clips a long one" {
    const gpa = std.testing.allocator;
    const one = try taskLine(gpa, "  fix the test\nalso the docs\n");
    defer gpa.free(one);
    try std.testing.expectEqualStrings("fix the test", one);
    var long: [300]u8 = undefined;
    @memset(&long, 'x');
    const clipped = try taskLine(gpa, &long);
    defer gpa.free(clipped);
    try std.testing.expectEqual(max_task_chars + 3, clipped.len);
    try std.testing.expect(std.mem.endsWith(u8, clipped, "..."));
}

test "append adds a JSON line and keeps what is already there" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dir = ".zig-cache/zaif-lifelog-test";
    try Io.Dir.cwd().createDirPath(io, dir);
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    const path = dir ++ "/life.log";

    const e: Entry = .{ .ts = "2026-12-17T08:15:00Z", .session = "work", .workdir = "/w", .outcome = "done", .turns = 3, .input_tokens = 10, .cached_tokens = 2, .output_tokens = 5, .cost_usd = 0.01, .cost_known = true, .model = "m", .task = "fix it" };
    try append(gpa, io, path, e);
    try append(gpa, io, path, e);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const raw = try Io.Dir.cwd().readFileAlloc(io, path, arena.allocator(), .limited(1 << 20));
    var lines: usize = 0;
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        const v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), line, .{});
        try std.testing.expectEqualStrings("work", strField(v, "session"));
        try std.testing.expectEqual(@as(i64, 3), intField(v, "turns"));
        lines += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), lines);
}
