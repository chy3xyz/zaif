//! The single `bash` tool: run a command with stdout+stderr merged into an
//! output file, kill the whole process group on timeout (FreeHand semantics),
//! then return a size-trimmed result text.

const std = @import("std");
const interrupt = @import("interrupt.zig");
const sandbox = @import("sandbox.zig");
const Io = std.Io;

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

fn truncateMiddle(alloc: std.mem.Allocator, text: []const u8, max_chars: usize, full_path: []const u8) ![]u8 {
    if (text.len <= max_chars) return try alloc.dupe(u8, text);
    const head = max_chars / 2;
    const tail = max_chars - head;
    var w: std.Io.Writer.Allocating = .init(alloc);
    errdefer w.deinit();
    try w.writer.writeAll(text[0..head]);
    const removed = text.len - max_chars;
    try w.writer.print("\n...[{d} chars truncated; full output: {s}]...\n", .{ removed, full_path });
    try w.writer.writeAll(text[text.len - tail ..]);
    return try w.toOwnedSlice();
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
    const keep_head = @min(body.len, max_chars / 2);
    const keep_tail = @min(tail_n, max_chars - keep_head);
    const tail_start = tail_n - keep_tail;

    var w: std.Io.Writer.Allocating = .init(alloc);
    errdefer w.deinit();
    try w.writer.writeAll(body[0..keep_head]);
    try w.writer.print("\n...[{d} bytes truncated; full output: {s}]...\n", .{ size - keep_head - keep_tail, path });
    try w.writer.writeAll(tail[tail_start..tail_n]);
    return try w.toOwnedSlice();
}

pub fn nowMs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divFloor(@as(i64, @intCast(ts.nsec)), std.time.ns_per_ms);
}

fn nanosleep(ns: u64) void {
    var req: std.c.timespec = .{ .sec = @intCast(ns / std.time.ns_per_s), .nsec = @intCast(ns % std.time.ns_per_s) };
    var rem: std.c.timespec = undefined;
    _ = std.c.nanosleep(&req, &rem);
}

/// Resolve "bash" (or any bare command) to an absolute path: posix_spawn
/// does no PATH lookup of its own when a custom environ map is given, so a
/// bare "bash" can fail with FileNotFound. Search PATH ourselves.
pub fn resolveExecutable(alloc: std.mem.Allocator, io: Io, name: []const u8, environ: ?*const std.process.Environ.Map) !?[]u8 {
    if (std.mem.indexOfScalar(u8, name, '/') != null) return null; // absolute/relative as-is
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var path: []const u8 = blk: {
        if (environ) |env| {
            if (env.get("PATH")) |p| break :blk p;
            break :blk "/usr/bin:/bin:/usr/sbin:/sbin";
        }
        break :blk if (std.c.getenv("PATH")) |p| std.mem.span(p) else "/usr/bin:/bin:/usr/sbin:/sbin";
    };
    _ = &path_buf;
    _ = &path;
    var it = std.mem.tokenizeScalar(u8, path, ':');
    while (it.next()) |dir_p| {
        const cand = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir_p, name });
        Io.Dir.accessAbsolute(io, cand, .{}) catch {
            alloc.free(cand);
            continue;
        };
        return cand;
    }
    return null;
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
    const t0 = nowMs();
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

    const bash_path: []const u8 = (try resolveExecutable(alloc, io, "bash", opts.environ)) orelse "bash";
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
        helper_path = (try resolveExecutable(alloc, io, sandbox.helperName(), opts.environ)) orelse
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

    const dur_s = @as(f64, @floatFromInt(nowMs() - t0)) / 1000.0;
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
    if (killed_by_timeout) {
        try w.writer.print("[killed after {d}s timeout]", .{opts.timeout_s});
    } else if (term == .signal) {
        try w.writer.print("[signalled: {s}]", .{@tagName(term.signal)});
    } else if (term == .exited) {
        try w.writer.print("[exit {d}, {d:.1}s]", .{ term.exited, dur_s });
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

test "the command header is dropped from the reported output" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const path = "/tmp/zaif-bash-tool-header.out";
    defer Io.Dir.cwd().deleteFile(io, path) catch {};
    try writeTestFile(io, path, "$ printf hi\nhi\n", 1);
    const out = try readBodyTrimmed(std.testing.allocator, io, path, 40_000);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("hi\n", out);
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
