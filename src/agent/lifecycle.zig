//! Task completion bookkeeping: instruction-guard change reports and the
//! life-log entry for a finished task.

const std = @import("std");
const guard = @import("../guard.zig");
const interrupt = @import("../interrupt.zig");
const lifelog = @import("../lifelog.zig");
const session = @import("../session.zig");
const types = @import("ctx.zig");
const output = @import("output.zig");

const Ctx = types.Ctx;
const TaskResult = types.TaskResult;
const Meta = session.Meta;
const stderrPrint = output.stderrPrint;

/// Print instruction-source changes the tracker has not reported yet and
/// remember how many it knows about, so the next poll only reports new ones.
pub fn reportGuardChanges(gt: *guard.Tracker, reported: *usize) void {
    gt.poll() catch |err| {
        stderrPrint("zaif: the instruction guard could not check for changes: {s}\n", .{@errorName(err)});
        return;
    };
    while (reported.* < gt.changes.items.len) : (reported.* += 1) {
        const ch = gt.changes.items[reported.*];
        stderrPrint("[harness] instruction file changed during this run: {s} ({s}, {s})\n", .{ ch.path, ch.kind, @tagName(ch.change) });
    }
}

/// The end of a task's guard: a last poll, the path list the life log entry
/// records, and the <session>/state/guard.json report zaif guard reads.
pub fn finishGuardTask(ctx: *Ctx, gt: *guard.Tracker, reported: *usize) void {
    reportGuardChanges(gt, reported);

    var paths: std.ArrayListUnmanaged([]const u8) = .empty;
    for (gt.changes.items) |ch| {
        var seen = false;
        for (paths.items) |prev| {
            if (std.mem.eql(u8, prev, ch.path)) {
                seen = true;
                break;
            }
        }
        if (seen) continue;
        const copy = ctx.alloc.dupe(u8, ch.path) catch return;
        paths.append(ctx.alloc, copy) catch {
            ctx.alloc.free(copy);
            return;
        };
    }
    if (paths.items.len > 0) {
        ctx.guard_changes = paths.toOwnedSlice(ctx.alloc) catch |err| blk: {
            stderrPrint("zaif: the instruction guard could not record its change list: {s}\n", .{@errorName(err)});
            break :blk &.{};
        };
    } else {
        paths.deinit(ctx.alloc);
    }

    var tsbuf: [32]u8 = undefined;
    const ts = lifelog.isoTimestamp(&tsbuf, std.Io.Timestamp.now(ctx.io, .real).nanoseconds);
    gt.writeReport(ctx.session_name, ts) catch |err| {
        stderrPrint("zaif: the instruction guard could not write its report: {s}\n", .{@errorName(err)});
    };
}

/// Record a finished task in the life log: one JSON line in the AI root,
/// with the per-task delta of the session counters. Best effort: a failure is
/// said on stderr and the task's result stands.
pub fn recordLifeLog(ctx: *Ctx, before: Meta, task_text: []const u8, outcome: TaskResult) void {
    if (!ctx.cfg.life_log) return;
    var arena = std.heap.ArenaAllocator.init(ctx.alloc);
    defer arena.deinit();
    const a = arena.allocator();

    var tsbuf: [32]u8 = undefined;
    const ts = lifelog.isoTimestamp(&tsbuf, std.Io.Timestamp.now(ctx.io, .real).nanoseconds);
    const first = lifelog.taskLine(a, task_text) catch return;
    const path = lifelog.logPath(a, ctx.paths.base) catch return;
    const after = ctx.ag.meta;
    const outcome_name: []const u8 = if (outcome != .done and interrupt.requested()) "interrupted" else @tagName(outcome);

    lifelog.append(a, ctx.io, path, .{
        .ts = ts,
        .session = ctx.session_name,
        .workdir = ctx.workdir,
        .outcome = outcome_name,
        .turns = after.turn - before.turn,
        .input_tokens = after.input_tokens - before.input_tokens,
        .cached_tokens = after.cached_tokens - before.cached_tokens,
        .output_tokens = after.output_tokens - before.output_tokens,
        .cost_usd = after.cost_usd - before.cost_usd,
        .cost_known = after.cost_known,
        .model = ctx.cfg.model,
        .task = first,
        .instruction_changes = ctx.guard_changes,
    }) catch |err| {
        stderrPrint("zaif: cannot write the life log {s}: {s}\n", .{ path, @errorName(err) });
    };
}
