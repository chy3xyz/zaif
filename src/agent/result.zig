//! result.md: the final answer, failure reason, meter line and the files-changed
//! report of a task.

const std = @import("std");
const Io = std.Io;
const changes = @import("../changes.zig");
const config = @import("../config.zig");
const meter = @import("../meter.zig");
const types = @import("ctx.zig");
const output = @import("output.zig");
const util = @import("util.zig");

const Agent = types.Agent;
const nowMs = util.nowMs;
const stderrPrint = output.stderrPrint;

pub fn writeResult(alloc: std.mem.Allocator, io: Io, path: []const u8, content: []const u8, ag: *Agent) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var aw: std.Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    try w.writeAll(content);
    if (content.len == 0 or content[content.len - 1] != '\n') try w.writeAll("\n");
    try w.writeAll(try reportChanges(a, io, ag));
    const elapsed_min = @as(f64, @floatFromInt(nowMs() - ag.run_t0)) / 60_000.0;
    var sbuf: [512]u8 = undefined;
    const line = meter.statusLine(&sbuf, ag.meta.turn, ag.meta.last_context_tokens, ag.meta.input_tokens, ag.meta.cached_tokens, ag.meta.output_tokens, ag.meta.cost_usd, ag.meta.cost_known, elapsed_min);
    try w.writeAll("\n");
    try w.writeAll(line);
    try w.writeAll("\n");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = aw.written(), .flags = .{ .permissions = config.file_permissions } });
}

/// How many paths the "Files changed" section lists before it says "and N more".
const CHANGES_LINES = 40;

/// One section for result.md: what the task changed in the working directory.
/// Empty when nothing changed or reporting is off. Runs once per task, so a
/// failure path that writes a second result file does not walk the tree again.
fn reportChanges(alloc: std.mem.Allocator, io: Io, ag: *Agent) ![]const u8 {
    if (ag.changes_reported) return "";
    ag.changes_reported = true;
    if (ag.changes_before == null) return "";
    var after = changes.take(alloc, io, ag.changes_root, changes.MAX_ENTRIES);
    if (ag.changes_before.?.failed or after.failed) return "";
    const d = try changes.diff(alloc, &ag.changes_before.?, &after);
    stderrPrint("zaif: {s}\n", .{try changes.summary(alloc, d)});
    return try changes.render(alloc, d, CHANGES_LINES);
}

/// Written when a run ends without a final answer, so a truncated or failed run
/// still leaves a result file that says why (and carries the meter line).
pub fn writeFailureResult(alloc: std.mem.Allocator, io: Io, path: []const u8, reason: []const u8, ag: *Agent) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const elapsed_min = @as(f64, @floatFromInt(nowMs() - ag.run_t0)) / 60_000.0;
    var sbuf: [512]u8 = undefined;
    const line = meter.statusLine(&sbuf, ag.meta.turn, ag.meta.last_context_tokens, ag.meta.input_tokens, ag.meta.cached_tokens, ag.meta.output_tokens, ag.meta.cost_usd, ag.meta.cost_known, elapsed_min);
    const extra = try reportChanges(a, io, ag);
    const content = try std.fmt.allocPrint(a, "[zaif] no final answer: {s}\n{s}\n{s}\n", .{ reason, extra, line });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = content, .flags = .{ .permissions = config.file_permissions } });
}
