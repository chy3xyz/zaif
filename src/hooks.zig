//! Hooks: the user's shell commands run around the bash tool.
//!
//! A hook is the user's own code, run in the same `bash -lc` shell and with
//! the same authority as the bash tool. pre_bash can block the command (its
//! output becomes the tool result); post_bash sees the exit code and elapsed
//! time and its output is appended to the tool result. Every hook has a
//! timeout and its output is bounded.

const std = @import("std");
const Io = std.Io;
const bash_tool = @import("bash_tool.zig");
const config = @import("config.zig");

/// How many bytes of hook output reach a tool result. Longer output is cut at
/// a UTF-8 boundary and a note says how much was dropped.
pub const max_output_chars: usize = 2000;

pub const Event = enum { pre_bash, post_bash };

pub fn eventName(event: Event) []const u8 {
    return switch (event) {
        .pre_bash => "pre_bash",
        .post_bash => "post_bash",
    };
}

/// The command line a hook runs under: the same `bash -lc` as the bash tool.
pub fn argv(command: []const u8) [3][]const u8 {
    return .{ "bash", "-lc", command };
}

pub const Call = struct {
    /// The bash tool command this hook surrounds.
    command: []const u8,
    workdir: []const u8,
    session: []const u8,
    /// The bash tool's environment, already filtered for secret-looking names.
    base_env: *const std.process.Environ.Map,
    /// Directory of this bash call's hook logs: <session>/log/hooks/<seq>.
    log_dir: []const u8,
    /// post_bash only: the command's exit code (null when it was signalled or
    /// timed out) and how long it took.
    exit_code: ?i32 = null,
    elapsed_ms: i64 = 0,
};

/// A copy of the bash tool's environment with the hook variables added. Each
/// hook gets its own map, so ZAIF_HOOK and ZAIF_COMMAND never leak into the
/// command's own environment.
pub fn buildEnv(alloc: std.mem.Allocator, base: *const std.process.Environ.Map, event: Event, call: Call) !std.process.Environ.Map {
    var map = std.process.Environ.Map.init(alloc);
    errdefer map.deinit();
    for (base.keys(), base.values()) |key, value| try map.put(key, value);
    try map.put("ZAIF_HOOK", eventName(event));
    try map.put("ZAIF_COMMAND", call.command);
    try map.put("ZAIF_WORKDIR", call.workdir);
    try map.put("ZAIF_SESSION", call.session);
    if (event == .post_bash) {
        var exit_buf: [32]u8 = undefined;
        const exit_text = if (call.exit_code) |code|
            std.fmt.bufPrint(&exit_buf, "{d}", .{code}) catch ""
        else
            "";
        try map.put("ZAIF_EXIT", exit_text);
        var ms_buf: [32]u8 = undefined;
        const ms_text = std.fmt.bufPrint(&ms_buf, "{d}", .{call.elapsed_ms}) catch "";
        try map.put("ZAIF_ELAPSED_MS", ms_text);
    }
    return map;
}

/// Clip text to at most max_chars bytes without splitting a UTF-8 sequence,
/// and say how much was shown when it was cut. The caller owns the result.
pub fn bound(alloc: std.mem.Allocator, text: []const u8, max_chars: usize) ![]u8 {
    if (text.len <= max_chars) return try alloc.dupe(u8, text);
    var cut = max_chars;
    while (cut > 0 and (text[cut] & 0xC0) == 0x80) cut -= 1;
    return try std.fmt.allocPrint(alloc, "{s}\n[hook output truncated: {d} of {d} chars shown]", .{ text[0..cut], cut, text.len });
}

fn runHook(
    alloc: std.mem.Allocator,
    io: Io,
    hook_command: []const u8,
    timeout_s: u32,
    event: Event,
    call: Call,
    seq: u32,
) !bash_tool.RunResult {
    var env = try buildEnv(alloc, call.base_env, event, call);
    defer env.deinit();
    return bash_tool.run(alloc, io, .{
        .command = hook_command,
        .timeout_s = timeout_s,
        .workdir = call.workdir,
        .log_dir = call.log_dir,
        .seq = seq,
        .max_chars = max_output_chars,
        .environ = &env,
    });
}

fn preFailureNote(alloc: std.mem.Allocator, index: usize, total: usize, timeout_s: u32, rr: bash_tool.RunResult) ![]u8 {
    if (rr.killed_by_timeout) return try std.fmt.allocPrint(alloc, "[harness] pre_bash hook {d}/{d} timed out after {d}s; the command was blocked", .{ index + 1, total, timeout_s });
    if (rr.exit_code) |code| return try std.fmt.allocPrint(alloc, "[harness] pre_bash hook {d}/{d} exited {d}; the command was blocked", .{ index + 1, total, code });
    return try std.fmt.allocPrint(alloc, "[harness] pre_bash hook {d}/{d} was signalled; the command was blocked", .{ index + 1, total });
}

/// Run the pre_bash hooks in order. Returns null when every hook exited 0 and
/// the bash command may run; otherwise returns the tool result that blocks it,
/// with the hook's own (bounded) output.
pub fn runPre(alloc: std.mem.Allocator, io: Io, hooks: config.Hooks, call: Call) !?[]u8 {
    if (hooks.pre_bash.len == 0) return null;
    for (hooks.pre_bash, 0..) |hook_command, i| {
        const rr = runHook(alloc, io, hook_command, hooks.timeout_s, .pre_bash, call, @intCast(i)) catch |err| {
            return try std.fmt.allocPrint(alloc, "[harness] pre_bash hook {d}/{d} could not run: {s}; the command was blocked", .{ i + 1, hooks.pre_bash.len, @errorName(err) });
        };
        defer {
            alloc.free(rr.text);
            alloc.free(rr.outfile);
        }
        if (rr.exit_code != null and rr.exit_code.? == 0) continue;
        const head = try preFailureNote(alloc, i, hooks.pre_bash.len, hooks.timeout_s, rr);
        defer alloc.free(head);
        const clipped = try bound(alloc, rr.text, max_output_chars);
        defer alloc.free(clipped);
        return try std.fmt.allocPrint(alloc, "{s}\n{s}", .{ head, clipped });
    }
    return null;
}

/// Run the post_bash hooks. Returns the block appended to the tool result, or
/// null when there is nothing to add. The combined output is bounded.
pub fn runPost(alloc: std.mem.Allocator, io: Io, hooks: config.Hooks, call: Call) !?[]u8 {
    if (hooks.post_bash.len == 0) return null;
    var w: std.Io.Writer.Allocating = .init(alloc);
    errdefer w.deinit();
    var any = false;
    for (hooks.post_bash, 0..) |hook_command, i| {
        const rr = runHook(alloc, io, hook_command, hooks.timeout_s, .post_bash, call, @intCast(hooks.pre_bash.len + i)) catch |err| {
            try w.writer.print("[harness] post_bash hook {d} could not run: {s}\n", .{ i + 1, @errorName(err) });
            any = true;
            continue;
        };
        defer {
            alloc.free(rr.text);
            alloc.free(rr.outfile);
        }
        if (rr.killed_by_timeout) {
            try w.writer.print("[post_bash hook {d} timed out]\n{s}\n", .{ i + 1, rr.text });
        } else if (rr.exit_code) |code| {
            try w.writer.print("[post_bash hook {d}, exit {d}]\n{s}\n", .{ i + 1, code, rr.text });
        } else {
            try w.writer.print("[post_bash hook {d}, signalled]\n{s}\n", .{ i + 1, rr.text });
        }
        any = true;
    }
    if (!any) {
        w.deinit();
        return null;
    }
    const raw = try w.toOwnedSlice();
    defer alloc.free(raw);
    return try bound(alloc, raw, max_output_chars);
}

test "hook argv is the bash tool's login shell with the hook command" {
    const a = argv("exit 1");
    try std.testing.expectEqualStrings("bash", a[0]);
    try std.testing.expectEqualStrings("-lc", a[1]);
    try std.testing.expectEqualStrings("exit 1", a[2]);
}

test "the hook environment carries the event, command, workdir, session and post exit" {
    const alloc = std.testing.allocator;
    var base = std.process.Environ.Map.init(alloc);
    defer base.deinit();
    try base.put("PATH", "/usr/bin");
    try base.put("ZAIF_AI_SESSION", "/tmp/zaif-test-session");

    const call: Call = .{
        .command = "echo hello",
        .workdir = "/tmp/work",
        .session = "default",
        .base_env = &base,
        .log_dir = "/tmp/log",
        .exit_code = 3,
        .elapsed_ms = 17,
    };

    var pre = try buildEnv(alloc, &base, .pre_bash, call);
    defer pre.deinit();
    try std.testing.expectEqualStrings("pre_bash", pre.get("ZAIF_HOOK").?);
    try std.testing.expectEqualStrings("echo hello", pre.get("ZAIF_COMMAND").?);
    try std.testing.expectEqualStrings("/tmp/work", pre.get("ZAIF_WORKDIR").?);
    try std.testing.expectEqualStrings("default", pre.get("ZAIF_SESSION").?);
    try std.testing.expectEqualStrings("/usr/bin", pre.get("PATH").?);
    try std.testing.expectEqualStrings("/tmp/zaif-test-session", pre.get("ZAIF_AI_SESSION").?);
    // pre_bash does not carry the post-only values.
    try std.testing.expect(pre.get("ZAIF_EXIT") == null);
    try std.testing.expect(pre.get("ZAIF_ELAPSED_MS") == null);

    var post = try buildEnv(alloc, &base, .post_bash, call);
    defer post.deinit();
    try std.testing.expectEqualStrings("post_bash", post.get("ZAIF_HOOK").?);
    try std.testing.expectEqualStrings("3", post.get("ZAIF_EXIT").?);
    try std.testing.expectEqualStrings("17", post.get("ZAIF_ELAPSED_MS").?);

    // A signalled or timed-out command has no exit code: the variable is empty.
    var signal_call = call;
    signal_call.exit_code = null;
    var post_signal = try buildEnv(alloc, &base, .post_bash, signal_call);
    defer post_signal.deinit();
    try std.testing.expectEqualStrings("", post_signal.get("ZAIF_EXIT").?);
    try std.testing.expectEqualStrings("17", post_signal.get("ZAIF_ELAPSED_MS").?);
}

test "hook output bounding keeps a UTF-8 boundary and says how much was shown" {
    const alloc = std.testing.allocator;
    const short = try bound(alloc, "hello", 20);
    defer alloc.free(short);
    try std.testing.expectEqualStrings("hello", short);

    var long_buf: [100]u8 = @splat('a');
    const long: []const u8 = &long_buf;
    const cut = try bound(alloc, long, 10);
    defer alloc.free(cut);
    try std.testing.expect(std.mem.startsWith(u8, cut, "aaaaaaaaaa"));
    try std.testing.expect(std.mem.indexOf(u8, cut, "truncated: 10 of 100 chars shown") != null);
    try std.testing.expect(cut.len < long.len);

    // Cutting inside a multi-byte character would make invalid UTF-8.
    var accented: [40]u8 = undefined;
    for (0..20) |i| {
        accented[i * 2] = 0xC3;
        accented[i * 2 + 1] = 0xA9;
    }
    const cut_utf8 = try bound(alloc, &accented, 9);
    defer alloc.free(cut_utf8);
    const shown = cut_utf8[0..std.mem.indexOf(u8, cut_utf8, "\n").?];
    try std.testing.expectEqual(@as(usize, 8), shown.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(shown));
}
