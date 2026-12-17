//! Ctrl+C, acted on only where it is safe.
//!
//! A signal handler may not allocate, take a lock or rewrite the transcript, so
//! this one records the request and kills the command that happens to be
//! running - stopping that command is the whole reason the key exists. The turn
//! loop then decides where to stop, always at a point where the transcript is
//! still a valid conversation that the next run can continue from.

const std = @import("std");

var requested_flag = std.atomic.Value(bool).init(false);
/// Process group of the running command, so Ctrl+C stops it immediately instead
/// of waiting for the next poll (one command may block for minutes).
var running_group = std.atomic.Value(i32).init(0);

/// Catch SIGINT/SIGTERM for the rest of the process. Reads are restarted, so a
/// press at the idle prompt does not leave the REPL with a half-read line; the
/// flag is cleared when the next task starts.
pub fn install() void {
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = handle },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESTART,
    };
    std.posix.sigaction(.INT, &act, null);
    std.posix.sigaction(.TERM, &act, null);
}

pub fn requested() bool {
    return requested_flag.load(.acquire);
}

pub fn clear() void {
    requested_flag.store(false, .release);
}

/// Remember the process group to kill on Ctrl+C.
pub fn watch(pgid: std.posix.pid_t) void {
    running_group.store(@intCast(pgid), .release);
}

pub fn unwatch() void {
    running_group.store(0, .release);
}

/// Ask for an interrupt from a caller that is not a signal: an attached
/// terminal sends Ctrl+C over the attach socket. Signal handlers may call
/// this too; it only stores a flag and kills the running command's group.
pub fn request() void {
    requested_flag.store(true, .release);
    const pg = running_group.load(.acquire);
    if (pg > 0) std.posix.kill(-pg, .KILL) catch {};
}

fn handle(_: std.posix.SIG) callconv(.c) void {
    request();
}

test "a signal sets the flag the loops read" {
    try std.testing.expect(!requested());
    install();
    defer requested_flag.store(false, .release);
    try std.posix.raise(.INT);
    try std.testing.expect(requested());
    clear();
    try std.testing.expect(!requested());
    try std.testing.expectEqual(@as(i32, 0), running_group.load(.acquire));
}
