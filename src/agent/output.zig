//! Terminal output for the agent core: stdout and stderr (also published to an
//! attached terminal) and the pane frame title.

const std = @import("std");
const host = @import("../host.zig");
const attach = @import("../attach.zig");
const types = @import("ctx.zig");

const Ctx = types.Ctx;

/// Compact meter summary for the pane frame title (a host terminal can show pane
/// titles; the full [harness] line lives in the transcript and result file).
pub fn meterTitle(buf: []u8, turn: u32, last_ctx: i64, cost: f64, cost_known: bool, done: bool) []const u8 {
    const kctx = @as(f64, @floatFromInt(last_ctx)) / 1000.0;
    const label: []const u8 = if (done) "AI done t" else "AI t";
    if (cost_known) {
        return std.fmt.bufPrint(buf, "{s}{d} {d:.1}k ${d:.2}", .{ label, turn, kctx, cost }) catch buf[0..0];
    }
    return std.fmt.bufPrint(buf, "{s}{d} {d:.1}k", .{ label, turn, kctx }) catch buf[0..0];
}

/// Push the meter title into this pane's frame title so AI progress is
/// visible in the host terminal while the agent runs. An embedding host
/// supplies `title_fn`; otherwise host.zig picks the pane from the
/// environment (a host pane via ZAIF_PANE_ID, or tmux via TMUX/TMUX_PANE) and spawns
/// its title command. No-op outside a pane.
pub fn pushPaneTitle(ctx: *Ctx, text: []const u8) void {
    if (ctx.title_fn) |f| {
        f(ctx.title_ctx, text);
        return;
    }
    host.pushTitle(ctx.alloc, ctx.io, text);
}

pub fn stdoutWriteAll(bytes: []const u8) void {
    const Cw = struct {
        extern "c" fn write(fd: i32, buf: [*]const u8, count: usize) isize;
    };
    var written: usize = 0;
    while (written < bytes.len) {
        const n = Cw.write(1, bytes.ptr + written, bytes.len - written);
        if (n <= 0) break;
        written += @as(usize, @intCast(n));
    }
    // An attached terminal sees the same output (a no-op when nobody is attached).
    attach.publish(bytes);
}

pub fn stderrPrint(comptime fmt: []const u8, args: anytype) void {
    const Cw = struct {
        extern "c" fn write(fd: i32, buf: [*]const u8, count: usize) isize;
    };
    var buf: [8192]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch return;
    var written: usize = 0;
    while (written < s.len) {
        const n = Cw.write(2, s.ptr + written, s.len - written);
        if (n <= 0) break;
        written += @as(usize, @intCast(n));
    }
    attach.publish(s);
}
