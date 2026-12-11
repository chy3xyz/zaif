//! A pseudo terminal with a child process in it.
//!
//! The browser terminal is a real terminal: the page runs xterm.js, and what
//! it shows has to come from a PTY so the program inside sees a tty (job
//! control, window size, echo). forkpty() does the hard part (open the pair,
//! fork, make the slave the child's controlling terminal); this module wraps
//! it and adds the three operations a browser session needs: write, read and
//! resize.

const std = @import("std");
const builtin = @import("builtin");

const C = struct {
    extern "c" fn forkpty(amaster: *i32, name: ?[*:0]u8, termp: ?*const anyopaque, winp: ?*const anyopaque) i32;
    extern "c" fn close(fd: i32) i32;
    extern "c" fn read(fd: i32, buf: [*]u8, count: usize) isize;
    extern "c" fn write(fd: i32, buf: [*]const u8, count: usize) isize;
    extern "c" fn kill(pid: i32, sig: i32) i32;
    extern "c" fn ioctl(fd: i32, request: u64, ...) i32;
    extern "c" fn execve(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) i32;
    extern "c" fn access(path: [*:0]const u8, mode: c_uint) c_int;
    extern "c" fn waitpid(pid: i32, status: *i32, options: i32) i32;
    extern "c" fn sigfillset(set: *std.c.sigset_t) i32;
    extern "c" fn pthread_sigmask(how: i32, set: ?*const std.c.sigset_t, old: ?*std.c.sigset_t) i32;
    extern "c" fn _exit(code: i32) noreturn;
};

const TIOCSWINSZ: u64 = switch (builtin.os.tag) {
    .linux => 0x5414,
    else => 0x80087467, // macOS _IOW('t', 103, struct winsize)
};
const WNOHANG: i32 = 1;
const SIGTERM: i32 = 15;
const SIGKILL: i32 = 9;
const SIG_UNBLOCK: i32 = 2;
const X_OK: c_uint = 1;

/// struct winsize: rows and columns, then the pixel size (unused).
pub const Winsize = extern struct {
    row: u16,
    col: u16,
    xpixel: u16 = 0,
    ypixel: u16 = 0,
};

/// Everything the child needs, built before the fork. After forkpty() the
/// child must not allocate: another thread of this process may be holding the
/// allocator lock at that moment, and the child would deadlock in it. So the
/// path lookup, the NUL terminated argv and the environment all happen here.
const Prepared = struct {
    path: [:0]u8,
    args_buf: []u8,
    argv: [:null]?[*:0]const u8,
    envp: [:null]?[*:0]const u8,
    term: [:0]u8,

    fn deinit(self: Prepared, alloc: std.mem.Allocator) void {
        alloc.free(self.path);
        alloc.free(self.args_buf);
        alloc.free(self.argv);
        alloc.free(self.envp);
        alloc.free(self.term);
    }
};

fn resolveExecutable(alloc: std.mem.Allocator, argv0: []const u8) ![:0]u8 {
    if (std.mem.indexOfScalar(u8, argv0, '/') != null) return alloc.dupeSentinel(u8, argv0, 0);

    const path_env = if (std.c.getenv("PATH")) |p| std.mem.span(p) else "/usr/bin:/bin";
    var dirs = std.mem.splitScalar(u8, path_env, ':');
    while (dirs.next()) |dir| {
        if (dir.len == 0) continue;
        const candidate = try std.fmt.allocPrintSentinel(alloc, "{s}/{s}", .{ dir, argv0 }, 0);
        if (C.access(candidate.ptr, X_OK) == 0) return candidate;
        alloc.free(candidate);
    }
    return error.CommandNotFound;
}

fn prepare(alloc: std.mem.Allocator, argv: []const []const u8) !Prepared {
    const path = try resolveExecutable(alloc, argv[0]);
    errdefer alloc.free(path);

    // argv: NUL terminated copies, plus the NULL the exec family wants.
    var total: usize = 0;
    for (argv) |arg| total += arg.len + 1;
    const args_buf = try alloc.alloc(u8, total);
    errdefer alloc.free(args_buf);
    const args = try alloc.allocSentinel(?[*:0]const u8, argv.len + 1, null);
    errdefer alloc.free(args);
    var offset: usize = 0;
    for (argv, 0..) |arg, i| {
        @memcpy(args_buf[offset..][0..arg.len], arg);
        args_buf[offset + arg.len] = 0;
        args[i] = @ptrCast(args_buf[offset..].ptr);
        offset += arg.len + 1;
    }
    args[argv.len] = null;

    // The environment, with TERM set for the page's terminal.
    const term = try alloc.dupeSentinel(u8, "TERM=xterm-256color", 0);
    errdefer alloc.free(term);

    var count: usize = 0;
    while (std.c.environ[count]) |_| count += 1;
    const envp = try alloc.allocSentinel(?[*:0]const u8, count + 2, null);
    errdefer alloc.free(envp);
    var used: usize = 0;
    var i: usize = 0;
    while (std.c.environ[i]) |entry| : (i += 1) {
        if (std.mem.startsWith(u8, std.mem.span(entry), "TERM=")) continue;
        envp[used] = entry;
        used += 1;
    }
    envp[used] = term.ptr;
    used += 1;
    envp[used] = null;

    return .{
        .path = path,
        .args_buf = args_buf,
        .argv = args,
        .envp = envp,
        .term = term,
    };
}

pub const Pty = struct {
    /// The master side: read what the child wrote, write what the user typed.
    master: i32,
    pid: i32,

    /// Start "argv" on a new PTY of the given size.
    pub fn start(alloc: std.mem.Allocator, argv: []const []const u8, cols: u16, rows: u16) !Pty {
        if (argv.len == 0) return error.NoCommand;

        const prepared = try prepare(alloc, argv);
        defer prepared.deinit(alloc);

        var master: i32 = -1;
        const ws = Winsize{ .row = rows, .col = cols };
        const pid = C.forkpty(&master, null, null, &ws);
        if (pid < 0) return error.ForkFailed;

        if (pid == 0) {
            // Child: syscalls only, nothing that allocates.
            var all: std.c.sigset_t = undefined;
            _ = C.sigfillset(&all);
            _ = C.pthread_sigmask(SIG_UNBLOCK, &all, null);
            _ = C.execve(prepared.path.ptr, prepared.argv.ptr, prepared.envp.ptr);
            C._exit(127);
        }

        return .{ .master = master, .pid = pid };
    }

    /// Write to the terminal. A dead child makes this fail, which is fine:
    /// the session is ending anyway.
    pub fn write(self: Pty, bytes: []const u8) void {
        var written: usize = 0;
        while (written < bytes.len) {
            const n = C.write(self.master, bytes[written..].ptr, bytes.len - written);
            if (n <= 0) return;
            written += @intCast(n);
        }
    }

    /// Read what the child wrote. Returns 0 at the end of the stream, which
    /// is also what a closed child reports (EIO).
    pub fn read(self: Pty, buf: []u8) usize {
        const n = C.read(self.master, buf.ptr, buf.len);
        if (n <= 0) return 0;
        return @intCast(n);
    }

    pub fn resize(self: Pty, cols: u16, rows: u16) void {
        const ws = Winsize{ .row = rows, .col = cols };
        _ = C.ioctl(self.master, TIOCSWINSZ, &ws);
    }

    /// Ask the child to exit and reap it: SIGTERM, then SIGKILL if it is
    /// still there. Does not touch the master descriptor.
    pub fn signal(self: Pty) void {
        _ = C.kill(self.pid, SIGTERM);
        var status: i32 = 0;
        if (C.waitpid(self.pid, &status, WNOHANG) == 0) {
            _ = C.kill(self.pid, SIGKILL);
            _ = C.waitpid(self.pid, &status, 0);
        }
    }

    /// Close the master side. Only the thread that reads from it may call
    /// this: closing a descriptor another thread is blocked on is a race.
    pub fn closeMaster(self: Pty) void {
        _ = C.close(self.master);
    }
};

// ===========================================================================
// Tests
// ===========================================================================

/// Read until "needle" shows up, the stream ends, or a few reads produced
/// nothing new. Bounded on purpose: a test must fail, not hang, when the
/// output never arrives.
fn readUntil(pty: Pty, buf: []u8, needle: []const u8) usize {
    var used: usize = 0;
    var idle: usize = 0;
    while (used < buf.len and idle < 8) {
        const n = pty.read(buf[used..]);
        if (n == 0) break;
        used += n;
        if (std.mem.indexOf(u8, buf[0..used], needle) != null) break;
        idle += 1;
    }
    return used;
}

test "zaif web pty runs a command and reports its output" {
    const alloc = std.testing.allocator;
    const pty = try Pty.start(alloc, &.{ "/bin/sh", "-c", "printf PTY_OK" }, 80, 24);
    var buf: [256]u8 = undefined;
    const n = readUntil(pty, &buf, "PTY_OK");
    pty.closeMaster();
    pty.signal();
    try std.testing.expect(std.mem.indexOf(u8, buf[0..n], "PTY_OK") != null);
}

test "zaif web pty finds a command on PATH" {
    const alloc = std.testing.allocator;
    // No slash: the parent resolves it through PATH, so the child never has to.
    const pty = try Pty.start(alloc, &.{ "sh", "-c", "printf PATH_OK" }, 80, 24);
    var buf: [256]u8 = undefined;
    const n = readUntil(pty, &buf, "PATH_OK");
    pty.closeMaster();
    pty.signal();
    try std.testing.expect(std.mem.indexOf(u8, buf[0..n], "PATH_OK") != null);
}

test "zaif web pty gives the child a terminal environment" {
    const alloc = std.testing.allocator;
    const pty = try Pty.start(alloc, &.{ "/bin/sh", "-c", "printf '%s' \"$TERM\"" }, 80, 24);
    var buf: [256]u8 = undefined;
    const n = readUntil(pty, &buf, "xterm-256color");
    pty.closeMaster();
    pty.signal();
    try std.testing.expect(std.mem.indexOf(u8, buf[0..n], "xterm-256color") != null);
}

test "zaif web pty delivers what is written to the child" {
    const alloc = std.testing.allocator;
    // cat stays alive, so the read side must stop on the needle and not wait
    // for the end of the stream.
    const pty = try Pty.start(alloc, &.{"/bin/cat"}, 80, 24);
    pty.write("hello\n");

    // The terminal echoes the input and cat prints it back.
    var buf: [512]u8 = undefined;
    const n = readUntil(pty, &buf, "hello");
    pty.closeMaster();
    pty.signal();
    try std.testing.expect(std.mem.indexOf(u8, buf[0..n], "hello") != null);
}

test "zaif web pty survives a resize and stops when signalled" {
    const alloc = std.testing.allocator;
    const pty = try Pty.start(alloc, &.{ "/bin/sh", "-c", "sleep 30" }, 80, 24);
    pty.resize(120, 40);
    pty.signal();

    // The child is gone, so the master reports the end of the stream.
    var buf: [64]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), pty.read(&buf));
    pty.closeMaster();
}

test "zaif web pty refuses an empty command" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.NoCommand, Pty.start(alloc, &.{}, 80, 24));
}

test "zaif web pty reports a command that is not there" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.CommandNotFound, Pty.start(alloc, &.{"zaif-no-such-command"}, 80, 24));
}
