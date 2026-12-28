//! The single `bash` tool: run a command with stdout+stderr merged into an
//! output file, kill the whole process group on timeout (FreeHand semantics),
//! then return a size-trimmed result text.

const std = @import("std");
const builtin = @import("builtin");
const interrupt = @import("interrupt.zig");
const sandbox = @import("sandbox.zig");
const Io = std.Io;
const util = @import("util.zig");

pub const RunResult = struct {
    /// Result text exactly as it goes into the transcript (never empty).
    text: []u8,
    killed_by_timeout: bool,
    duration_s: f64,
    /// Full untrimmed output file path.
    outfile: []const u8,
    /// Process exit status, null when it was signalled, timed out or stopped.
    exit_code: ?i32 = null,
};

pub const Opts = struct {
    command: []const u8,
    timeout_s: u32 = 120,
    workdir: ?[]const u8 = null,
    /// Directory that receives outputs/N.out (created if missing).
    log_dir: []const u8,
    /// Sequence number for the output file name.
    seq: u32 = 0,
    max_chars: usize = 40_000,
    environ: ?*const std.process.Environ.Map = null,
    /// The OS sandbox mode from the config: "off", "read-only" or "workspace".
    /// A configured sandbox always uses its helper; it never falls back to an
    /// unsandboxed shell.
    sandbox: []const u8 = "off",
    /// Allow network access inside the sandbox (ignored when sandbox is off).
    sandbox_network: bool = false,
};

/// Head byte count <= max_len that does not cut inside a multi-byte UTF-8
/// sequence. On ASCII text this equals @min(text.len, max_len).
fn utf8HeadLen(text: []const u8, max_len: usize) usize {
    var cut = @min(text.len, max_len);
    while (cut > 0 and cut < text.len and (text[cut] & 0xC0) == 0x80) cut -= 1;
    return cut;
}

/// Tail start index >= min_start that does not start inside a multi-byte UTF-8
/// sequence. On ASCII text this equals @min(text.len, min_start).
fn utf8TailStart(text: []const u8, min_start: usize) usize {
    var start = @min(text.len, min_start);
    while (start < text.len and (text[start] & 0xC0) == 0x80) start += 1;
    return start;
}

fn truncateMiddle(alloc: std.mem.Allocator, text: []const u8, max_chars: usize, full_path: []const u8) ![]u8 {
    if (text.len <= max_chars) return try alloc.dupe(u8, text);
    const head = utf8HeadLen(text, max_chars / 2);
    const tail_start = utf8TailStart(text, text.len - (max_chars - max_chars / 2));
    const keep_tail = text.len - tail_start;
    var w: std.Io.Writer.Allocating = .init(alloc);
    errdefer w.deinit();
    try w.writer.writeAll(text[0..head]);
    const removed = text.len - head - keep_tail;
    try w.writer.print("\n...[{d} chars truncated; full output: {s}]...\n", .{ removed, full_path });
    try w.writer.writeAll(text[tail_start..]);
    return try w.toOwnedSlice();
}

/// macOS BSD sed treats `\b` as a literal character rather than a GNU word
/// boundary, so `sed -i 's/\bFOO\b/BAR/'` can exit 0 without changing a byte.
/// Warn only on macOS and only when both `sed` and `\b` appear, keeping normal
/// tool results untouched.
fn needsBsdSedHint(command: []const u8, is_macos: bool) bool {
    return is_macos and
        std.mem.indexOf(u8, command, "sed") != null and
        std.mem.indexOf(u8, command, "\\b") != null;
}

/// Strip the "$ command" header line written before the child ran.
fn stripHeader(raw: []const u8) []const u8 {
    if (raw.len > 0 and raw[0] == '$') {
        if (std.mem.indexOfScalar(u8, raw, '\n')) |nl| return raw[nl + 1 ..];
        return &.{};
    }
    return raw;
}

/// Read the output file without trusting its size. A command such as yes can
/// write hundreds of megabytes inside one timeout window; the transcript only
/// needs the head and the tail, so read two bounded windows instead of
/// allocating a buffer as large as the file.
fn readBodyTrimmed(alloc: std.mem.Allocator, io: Io, path: []const u8, max_chars: usize) ![]u8 {
    const dir = Io.Dir.cwd();
    const file = try dir.openFile(io, path, .{});
    defer file.close(io);
    const size = (try file.stat(io)).size;
    // Four bytes per character is the UTF-8 worst case; the extra page covers
    // the header, which is written before the child starts.
    const window: u64 = @as(u64, @intCast(max_chars)) * 4 + 4096;

    if (size <= window * 2) {
        const raw = try alloc.alloc(u8, @intCast(size));
        defer alloc.free(raw);
        const n = try file.readPositionalAll(io, raw, 0);
        return try truncateMiddle(alloc, stripHeader(raw[0..n]), max_chars, path);
    }

    const head = try alloc.alloc(u8, @intCast(window));
    defer alloc.free(head);
    const head_n = try file.readPositionalAll(io, head, 0);
    const tail = try alloc.alloc(u8, @intCast(window));
    defer alloc.free(tail);
    const tail_n = try file.readPositionalAll(io, tail, size - window);

    const body = stripHeader(head[0..head_n]);
    const keep_head = utf8HeadLen(body, @min(body.len, max_chars / 2));
    const tail_start = utf8TailStart(tail, tail_n - @min(tail_n, max_chars - keep_head));
    const keep_tail = tail_n - tail_start;

    var w: std.Io.Writer.Allocating = .init(alloc);
    errdefer w.deinit();
    try w.writer.writeAll(body[0..keep_head]);
    try w.writer.print("\n...[{d} bytes truncated; full output: {s}]...\n", .{ size - keep_head - keep_tail, path });
    try w.writer.writeAll(tail[tail_start..tail_n]);
    return try w.toOwnedSlice();
}

fn nanosleep(ns: u64) void {
    var req: std.c.timespec = .{ .sec = @intCast(ns / std.time.ns_per_s), .nsec = @intCast(ns % std.time.ns_per_s) };
    var rem: std.c.timespec = undefined;
    _ = std.c.nanosleep(&req, &rem);
}

/// mkdir -p for the outputs directory (no makePath in Io.Dir 0.17).
fn ensureDirAll(path: []const u8) void {
    var i: usize = 0;
    while (i < path.len) : (i += 1) {
        if (path[i] == '/' and i > 0) {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            if (i < buf.len) {
                @memcpy(buf[0..i], path[0..i]);
                buf[i] = 0;
                _ = std.c.mkdir(buf[0..i :0], 0o700); // ignore errors (EEXIST etc.)
            }
        }
    }
    var tail_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (path.len < tail_buf.len) {
        @memcpy(tail_buf[0..path.len], path);
        tail_buf[path.len] = 0;
        _ = std.c.mkdir(tail_buf[0..path.len :0], 0o700);
    }
}

/// A path for a sandbox rule: resolved (both kernels match the real path) or,
/// when resolution fails, the path as given (the spawn then reports why).
fn canonicalPath(alloc: std.mem.Allocator, io: Io, path: []const u8) ![]const u8 {
    return Io.Dir.cwd().realPathFileAlloc(io, path, alloc) catch |err| switch (err) {
        else => try alloc.dupe(u8, path),
    };
}

pub fn run(alloc: std.mem.Allocator, io: Io, opts: Opts) !RunResult {
    const t0 = util.nowMs();
    var killed_by_timeout = false;
    const dir = Io.Dir.cwd();

    const outputs_dir = try std.fmt.allocPrint(alloc, "{s}/outputs", .{opts.log_dir});
    defer alloc.free(outputs_dir);
    const outfile_path = try std.fmt.allocPrint(alloc, "{s}/{d}.out", .{ outputs_dir, opts.seq });
    // Caller owns the dir tree; the file is created fresh per call.
    dir.deleteFile(io, outfile_path) catch {};

    // One shared open file description for stdout+stderr (merged like
    // subprocess.STDOUT) and pre-seeded with the "$ command" header; the
    // child inherits the file offset, so its output starts right after it.
    ensureDirAll(outputs_dir);

    const bash_path: []const u8 = (try util.resolveExecutable(alloc, io, "bash", opts.environ)) orelse "bash";
    defer if (bash_path.ptr != "bash".ptr) alloc.free(bash_path);

    // The optional OS sandbox wraps the shell; it never replaces it. A mode
    // that cannot be enforced is an error, not a reason to run unsandboxed.
    const sandbox_mode = sandbox.parseMode(opts.sandbox) orelse return error.InvalidSandboxMode;
    var helper_path: ?[]u8 = null;
    defer if (helper_path) |h| alloc.free(h);
    var sandbox_arena = std.heap.ArenaAllocator.init(alloc);
    defer sandbox_arena.deinit();
    var argv: []const []const u8 = &.{ bash_path, "-lc", opts.command };
    if (sandbox_mode != .off) {
        helper_path = (try util.resolveExecutable(alloc, io, sandbox.helperName(), opts.environ)) orelse
            return error.SandboxHelperMissing;
        const sa = sandbox_arena.allocator();
        argv = try sandbox.wrapArgv(sa, helper_path.?, bash_path, opts.command, sandbox_mode, opts.sandbox_network, .{
            .workdir = try canonicalPath(sa, io, opts.workdir orelse "."),
            .outputs = try canonicalPath(sa, io, outputs_dir),
            .tmp = try canonicalPath(sa, io, "/tmp"),
        });
    }

    // Command output can contain secrets, so the log is owner-only too.
    const out_file = try dir.createFile(io, outfile_path, .{ .permissions = .fromMode(0o600) });
    {
        var hdr_buf: [4096 + 1024]u8 = undefined;
        var hw: std.Io.Writer = .fixed(&hdr_buf);
        hw.print("$ {s}\n", .{opts.command}) catch {};
        out_file.writeStreamingAll(io, hw.buffered()) catch {};
    }

    var child = std.process.spawn(io, .{
        .argv = argv,
        .environ_map = opts.environ,
        .stdin = .ignore,
        .stdout = .{ .file = out_file },
        .stderr = .{ .file = out_file },
        .cwd = if (opts.workdir) |wd| .{ .path = wd } else .inherit,
        // Child becomes its own process-group leader, like FreeHand
        // start_new_session=True, so the watchdog can kill the whole group.
        .pgid = 0,
    }) catch |err| {
        out_file.close(io);
        return err;
    };
    out_file.close(io);

    // Watchdog: after timeout_s, SIGKILL the child's whole process group.
    const Watchdog = struct {
        fn watch(pid: std.posix.pid_t, timeout_ms: u64, done: *std.atomic.Value(bool)) void {
            var slept: u64 = 0;
            while (slept < timeout_ms) : (slept += 250) {
                if (done.load(.acquire)) return;
                nanosleep(250 * std.time.ns_per_ms);
            }
            if (!done.load(.acquire)) {
                std.posix.kill(-pid, .KILL) catch {};
            }
        }
    };
    const pid: std.posix.pid_t = child.id orelse return error.NoPid;
    // Ctrl+C kills this group from the signal handler, so a command that blocks
    // for minutes stops at the keypress rather than at the next turn.
    interrupt.watch(pid);
    defer interrupt.unwatch();
    var done = std.atomic.Value(bool).init(false);
    const wd_thread = try std.Thread.spawn(.{}, Watchdog.watch, .{ pid, @as(u64, opts.timeout_s) * 1000, &done });
    defer wd_thread.join();

    const term = child.wait(io) catch |err| {
        done.store(true, .release);
        return err;
    };
    done.store(true, .release);

    const dur_s = @as(f64, @floatFromInt(util.nowMs() - t0)) / 1000.0;
    if (term == .signal and term.signal == .KILL and dur_s >= @as(f64, @floatFromInt(opts.timeout_s)) * 0.9) {
        killed_by_timeout = true;
    }

    const shown = try readBodyTrimmed(alloc, io, outfile_path, opts.max_chars);
    defer alloc.free(shown);

    var w: std.Io.Writer.Allocating = .init(alloc);
    errdefer w.deinit();
    const trimmed = std.mem.trimEnd(u8, shown, " \t\r\n");
    if (trimmed.len > 0) {
        try w.writer.writeAll(trimmed);
        try w.writer.writeAll("\n");
    }
    if (needsBsdSedHint(opts.command, builtin.os.tag == .macos)) {
        try w.writer.writeAll("[hint] BSD sed does not treat \\b as a word boundary and may exit 0 without changing files; use Python or plain text replacement.\n");
    }
    if (killed_by_timeout) {
        try w.writer.print("[killed after {d}s timeout]", .{opts.timeout_s});
    } else if (term == .signal) {
        try w.writer.print("[signalled: {s}]", .{@tagName(term.signal)});
    } else if (term == .exited) {
        try w.writer.print("[exit {d}]", .{term.exited});
    } else {
        try w.writer.print("[stopped: {s}, {d:.1}s]", .{ @tagName(term), dur_s });
    }
    const text = try w.toOwnedSlice();
    const exit_code: ?i32 = if (term == .exited) @intCast(term.exited) else null;
    return .{ .text = text, .killed_by_timeout = killed_by_timeout, .duration_s = dur_s, .outfile = outfile_path, .exit_code = exit_code };
}

fn writeTestFile(io: Io, path: []const u8, chunk: []const u8, times: usize) !void {
    const dir = Io.Dir.cwd();
    dir.deleteFile(io, path) catch {};
    const f = try dir.createFile(io, path, .{});
    defer f.close(io);
    var i: usize = 0;
    while (i < times) : (i += 1) try f.writeStreamingAll(io, chunk);
}

test "BSD sed hint triggers only on macOS sed commands containing \\b" {
    try std.testing.expect(needsBsdSedHint("sed -i 's/\\bFOO\\b/BAR/g' a.py", true));
    try std.testing.expect(!needsBsdSedHint("sed -i 's/\\bFOO\\b/BAR/g' a.py", false));
    try std.testing.expect(!needsBsdSedHint("sed -i 's/FOO/BAR/g' a.py", true));
    try std.testing.expect(!needsBsdSedHint("python3 -c 'import re; re.sub(r\"\\bFOO\", \"\", s)'", true));
}

test "the command header is dropped from the reported output" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const path = "/tmp/zaif-bash-tool-header.out";
    defer Io.Dir.cwd().deleteFile(io, path) catch {};
    try writeTestFile(io, path, "$ printf hi\nhi\n", 1);
    const out = try readBodyTrimmed(std.testing.allocator, io, path, 40_000);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("hi\n", out);
}

test "truncateMiddle never splits a multi-byte UTF-8 codepoint at either cut" {
    const alloc = std.testing.allocator;
    // 90 CJK characters = 270 bytes; max_chars = 81 puts head=40, tail=41,
    // neither a multiple of 3, so byte-exact cuts land inside codepoints.
    var text: std.Io.Writer.Allocating = .init(alloc);
    defer text.deinit();
    var i: usize = 0;
    while (i < 90) : (i += 1) try text.writer.writeAll("中");
    const src = try text.toOwnedSlice();
    defer alloc.free(src);
    const out = try truncateMiddle(alloc, src, 81, "/tmp/full.out");
    defer alloc.free(out);
    try std.testing.expect(std.unicode.utf8ValidateSlice(out));
    try std.testing.expect(std.mem.indexOf(u8, out, "chars truncated; full output: /tmp/full.out") != null);
}

test "readBodyTrimmed keeps UTF-8 boundaries on whole-file and windowed paths" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    // PID-qualified paths: agent and CLI test roots run concurrently.
    const small_path = try std.fmt.allocPrint(alloc, "/tmp/zaif-bash-tool-cjk-{d}-small.out", .{std.c.getpid()});
    defer alloc.free(small_path);
    defer Io.Dir.cwd().deleteFile(io, small_path) catch {};
    {
        const f = try Io.Dir.cwd().createFile(io, small_path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "$ cat cjk.txt\n");
        var i: usize = 0;
        while (i < 300) : (i += 1) try f.writeStreamingAll(io, "中");
    }
    const small_out = try readBodyTrimmed(alloc, io, small_path, 81);
    defer alloc.free(small_out);
    try std.testing.expect(std.unicode.utf8ValidateSlice(small_out));
    try std.testing.expect(std.mem.indexOf(u8, small_out, "chars truncated; full output:") != null);

    const big_path = try std.fmt.allocPrint(alloc, "/tmp/zaif-bash-tool-cjk-{d}-window.out", .{std.c.getpid()});
    defer alloc.free(big_path);
    defer Io.Dir.cwd().deleteFile(io, big_path) catch {};
    {
        const f = try Io.Dir.cwd().createFile(io, big_path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "$ cat cjk.txt\n");
        // 3,000 CJK characters = 9,000 bytes > window*2 for max_chars=100 (8,992).
        var i: usize = 0;
        while (i < 3000) : (i += 1) try f.writeStreamingAll(io, "测");
    }
    const big_out = try readBodyTrimmed(alloc, io, big_path, 100);
    defer alloc.free(big_out);
    try std.testing.expect(std.unicode.utf8ValidateSlice(big_out));
    try std.testing.expect(std.mem.indexOf(u8, big_out, "bytes truncated; full output:") != null);
}

test "a huge output is read as bounded windows, not as one file-sized buffer" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const path = "/tmp/zaif-bash-tool-big.out";
    defer Io.Dir.cwd().deleteFile(io, path) catch {};
    const dir = Io.Dir.cwd();
    dir.deleteFile(io, path) catch {};
    {
        const f = try dir.createFile(io, path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "$ big\nSTART-MARKER");
        var chunk: [64 * 1024]u8 = @splat('x');
        var i: usize = 0;
        while (i < 64) : (i += 1) try f.writeStreamingAll(io, &chunk); // 4 MiB
        try f.writeStreamingAll(io, "END-MARKER");
    }
    // 64 KiB cannot hold the file: a whole-file read fails with OutOfMemory,
    // which is exactly the regression this guards.
    var buf: [64 * 1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const out = try readBodyTrimmed(fba.allocator(), io, path, 1000);
    try std.testing.expect(std.mem.startsWith(u8, out, "START-MARKER"));
    try std.testing.expect(std.mem.endsWith(u8, out, "END-MARKER"));
    try std.testing.expect(std.mem.indexOf(u8, out, "bytes truncated") != null);
}
