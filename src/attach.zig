//! Attach to a running REPL from another terminal.
//!
//! The REPL (zaif without -p) serves a per-session Unix-domain socket while it
//! is open. `zaif attach --session NAME` connects to it in a second terminal:
//! everything the REPL prints is copied there, and lines typed there join the
//! same input queue as stdin (so they run as the next task, after one that is
//! in flight). Ctrl+C in the attaching terminal asks the running task to stop;
//! Ctrl+D just detaches. A client that goes away is dropped and the REPL keeps
//! running.
//!
//! The socket lives next to the session files in the 0700 session directory,
//! is chmod 0600, and exists only while the REPL does. Attaching never takes
//! the session lock: a plain second `zaif --session NAME` still says busy.
//!
//! Threads: the REPL serves an accept thread, one reader per client and a
//! stdin pump, all feeding one line queue under `mutex`. Output is fanned out
//! from the REPL thread only (stdoutWriteAll calls publish), under
//! `clients_mutex`; a stalled client is bounded by a send timeout.
const std = @import("std");
const Io = std.Io;
const session = @import("session.zig");
const interrupt = @import("interrupt.zig");

/// Small libc declarations are kept local the way the rest of zaif does it.
const C = struct {
    extern "c" fn read(fd: i32, buf: [*]u8, count: usize) isize;
    extern "c" fn write(fd: i32, buf: [*]const u8, count: usize) isize;
    extern "c" fn close(fd: i32) c_int;
    extern "c" fn pipe(fds: *[2]i32) c_int;
};

pub const socket_name = "attach.sock";
/// sockaddr_un.sun_path is 104 bytes on macOS (including the terminator);
/// stay under it with a little room for the byte the kernel adds.
const max_socket_path = 100;
/// Longest line a client or stdin can submit; an overlong line is dropped.
const max_line = 64 * 1024;
/// Type-ahead limit: a client cannot grow the pending queue without bound.
const max_pending = 64;
/// A silent client must not block the REPL forever (same as the web terminal).
const send_timeout_seconds: i64 = 2;

/// The socket for a session: <session dir>/attach.sock, or, when that would
/// exceed the OS path limit, a short stable hash under <AI root>/attach/ (the
/// AI root is owner-only too). Both sides compute the same path from the
/// session directory, so attach works without any extra state on disk.
pub fn socketPath(alloc: std.mem.Allocator, base: []const u8, dir: []const u8) ![]u8 {
    const direct = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, socket_name });
    if (direct.len <= max_socket_path) return direct;
    alloc.free(direct);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(dir, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return std.fmt.allocPrint(alloc, "{s}/attach/{s}.sock", .{ base, hex[0..16] });
}

fn eprint(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch return;
    var off: usize = 0;
    while (off < s.len) {
        const n = C.write(2, s.ptr + off, s.len - off);
        if (n <= 0) return;
        off += @intCast(n);
    }
}

fn writeAllFd(fd: i32, bytes: []const u8) void {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = C.write(fd, bytes.ptr + off, bytes.len - off);
        if (n <= 0) return;
        off += @intCast(n);
    }
}

fn ensureDirOwnerOnly(alloc: std.mem.Allocator, path: []const u8) void {
    if (path.len == 0) return;
    var i: usize = if (path[0] == '/') 1 else 0;
    while (i <= path.len) : (i += 1) {
        if (i != path.len and path[i] != '/') continue;
        const prefix = path[0..i];
        const z = alloc.dupeSentinel(u8, prefix, 0) catch return;
        defer alloc.free(z);
        _ = std.c.mkdir(z.ptr, 0o700);
    }
    const z = alloc.dupeSentinel(u8, path, 0) catch return;
    defer alloc.free(z);
    _ = std.c.chmod(z.ptr, 0o700);
}

fn setSendTimeout(stream: *std.Io.net.Stream) void {
    const tv: std.posix.timeval = .{ .sec = send_timeout_seconds, .usec = 0 };
    std.posix.setsockopt(
        stream.socket.handle,
        std.posix.SOL.SOCKET,
        std.posix.SO.SNDTIMEO,
        std.mem.asBytes(&tv),
    ) catch {};
}

const Pending = struct { text: []u8 };

const Client = struct {
    server: *Server,
    stream: std.Io.net.Stream,
    thread: std.Thread = undefined,
    /// Set by the reader thread as it returns, so the accept thread can reap it
    /// (joining it and closing its stream) before its descriptor number is
    /// reused by a later client.
    done: std.atomic.Value(bool) = .init(false),
};

/// One running REPL's attach endpoint. Owned by runRepl; stop() frees it.
pub const Server = struct {
    alloc: std.mem.Allocator,
    io: Io,
    path: []u8,
    listener: std.Io.net.Server,
    accept_thread: ?std.Thread = null,
    stdin_thread: ?std.Thread = null,
    wake: [2]i32 = .{ -1, -1 },
    running: std.atomic.Value(bool) = .init(true),

    /// Guards pending, stdin_eof and cond.
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    pending: std.ArrayList(Pending) = .empty,
    stdin_eof: bool = false,

    /// Guards clients. Never held while joining a client thread.
    clients_mutex: std.Io.Mutex = .init,
    clients: std.ArrayList(*Client) = .empty,

    /// Start the socket plus the stdin pump the REPL reads from.
    pub fn start(
        alloc: std.mem.Allocator,
        io: Io,
        base: []const u8,
        session_dir: []const u8,
    ) !*Server {
        return startMode(alloc, io, base, session_dir, true);
    }

    /// with_stdin is false in tests, which drive the queue themselves.
    fn startMode(
        alloc: std.mem.Allocator,
        io: Io,
        base: []const u8,
        session_dir: []const u8,
        with_stdin: bool,
    ) !*Server {
        const path = try socketPath(alloc, base, session_dir);
        // Before the Server exists these two resources need their own cleanup;
        // once handed over, stop() releases everything (including path).
        var handed = false;
        errdefer if (!handed) alloc.free(path);

        if (std.fs.path.dirname(path)) |parent| ensureDirOwnerOnly(alloc, parent);

        // We hold the session lock, so anything already at this path is a
        // leftover of a crashed REPL and can be removed.
        Io.Dir.cwd().deleteFile(io, path) catch {};

        const address = try std.Io.net.UnixAddress.init(path);
        var listener = try address.listen(io, .{ .kernel_backlog = 16 });
        errdefer if (!handed) listener.deinit(io);

        // The directory is already 0700; set the socket itself owner-only too.
        {
            const z = try alloc.dupeSentinel(u8, path, 0);
            defer alloc.free(z);
            _ = std.c.chmod(z.ptr, 0o600);
        }

        const self = try alloc.create(Server);
        self.* = .{ .alloc = alloc, .io = io, .path = path, .listener = listener };
        handed = true;
        errdefer self.stop();

        // A failed pipe or thread spawn after this point is cleaned up by stop():
        // it turns running off and joins whatever was actually started.
        if (with_stdin) {
            if (C.pipe(&self.wake) != 0) return error.StdinPipeFailed;
            self.stdin_thread = try std.Thread.spawn(.{}, stdinMain, .{self});
        }
        self.accept_thread = try std.Thread.spawn(.{}, acceptMain, .{self});
        return self;
    }

    /// Broadcast output to every attached client. Called from the REPL thread
    /// (stdoutWriteAll/stderrPrint) only; a broken client is shut down so its
    /// reader thread can notice and exit.
    pub fn broadcast(self: *Server, bytes: []const u8) void {
        if (bytes.len == 0) return;
        self.clients_mutex.lock(self.io) catch return;
        defer self.clients_mutex.unlock(self.io);
        for (self.clients.items) |c| {
            var wbuf: [4096]u8 = undefined;
            var w = c.stream.writer(self.io, &wbuf);
            w.interface.writeAll(bytes) catch {
                c.stream.shutdown(self.io, .both) catch {};
                continue;
            };
            w.interface.flush() catch {
                c.stream.shutdown(self.io, .both) catch {};
            };
        }
    }

    /// Add one line to the queue the REPL consumes as its next prompt. A full
    /// queue drops the line: input is bounded like any other boundary.
    fn pushLine(self: *Server, text: []const u8) void {
        if (text.len == 0) return;
        const copy = self.alloc.dupe(u8, text) catch return;
        self.mutex.lock(self.io) catch {
            self.alloc.free(copy);
            return;
        };
        defer self.mutex.unlock(self.io);
        if (self.pending.items.len >= max_pending) {
            self.alloc.free(copy);
            return;
        }
        self.pending.append(self.alloc, .{ .text = copy }) catch {
            self.alloc.free(copy);
            return;
        };
        self.cond.signal(self.io);
    }

    fn pushEof(self: *Server) void {
        self.mutex.lock(self.io) catch return;
        defer self.mutex.unlock(self.io);
        self.stdin_eof = true;
        self.cond.broadcast(self.io);
    }

    /// The next input line from stdin or an attached client, owned by the
    /// caller; null means stdin reached EOF (the REPL then exits as before).
    /// A client disconnecting does not end the REPL.
    pub fn nextLine(self: *Server) ?[]u8 {
        self.mutex.lock(self.io) catch return null;
        defer self.mutex.unlock(self.io);
        while (self.pending.items.len == 0 and !self.stdin_eof) {
            self.cond.wait(self.io, &self.mutex) catch {};
        }
        if (self.pending.items.len == 0) return null;
        const p = self.pending.orderedRemove(0);
        return p.text;
    }

    /// Stop serving, drop clients, join every thread we started, unlink the
    /// socket and free this Server. Safe to call once.
    pub fn stop(self: *Server) void {
        if (!self.running.swap(false, .acq_rel)) return;

        // Wake the accept loop by connecting to ourselves, as the web listener does.
        if (std.Io.net.UnixAddress.init(self.path)) |address| {
            if (address.connect(self.io)) |s| {
                var st = s;
                st.close(self.io);
            } else |_| {}
        } else |_| {}
        if (self.accept_thread) |t| t.join();
        self.accept_thread = null;

        if (self.stdin_thread) |t| {
            if (self.wake[1] >= 0) _ = C.write(self.wake[1], "x", 1);
            t.join();
            self.stdin_thread = null;
        }
        if (self.wake[0] >= 0) _ = C.close(self.wake[0]);
        if (self.wake[1] >= 0) _ = C.close(self.wake[1]);
        self.wake = .{ -1, -1 };

        self.clients_mutex.lock(self.io) catch {};
        for (self.clients.items) |c| c.stream.shutdown(self.io, .both) catch {};
        self.clients_mutex.unlock(self.io);
        for (self.clients.items) |c| {
            c.thread.join();
            c.stream.close(self.io);
            self.alloc.destroy(c);
        }
        self.clients.deinit(self.alloc);

        for (self.pending.items) |p| self.alloc.free(p.text);
        self.pending.deinit(self.alloc);

        self.listener.deinit(self.io);
        Io.Dir.cwd().deleteFile(self.io, self.path) catch {};
        self.alloc.free(self.path);
        self.alloc.destroy(self);
    }
};

/// Reap clients whose reader thread has finished. Only the accept thread
/// calls this; a disconnected client's fd must be closed before the kernel can
/// hand its number to a new connection (otherwise a broadcast could reach the
/// wrong socket). Joining a thread that has just set done is immediate.
fn sweepClients(self: *Server) void {
    self.clients_mutex.lock(self.io) catch return;
    var i: usize = 0;
    while (i < self.clients.items.len) {
        if (self.clients.items[i].done.load(.acquire)) {
            const c = self.clients.swapRemove(i);
            c.thread.join();
            c.stream.close(self.io);
            self.alloc.destroy(c);
        } else {
            i += 1;
        }
    }
    self.clients_mutex.unlock(self.io);
}

fn acceptMain(self: *Server) void {
    while (self.running.load(.acquire)) {
        var stream = self.listener.accept(self.io) catch |err| switch (err) {
            error.SocketNotListening, error.Canceled => return,
            else => continue,
        };
        if (!self.running.load(.acquire)) {
            stream.close(self.io);
            return;
        }
        sweepClients(self);
        setSendTimeout(&stream);
        const client = self.alloc.create(Client) catch {
            stream.close(self.io);
            continue;
        };
        client.* = .{ .server = self, .stream = stream };
        client.thread = std.Thread.spawn(.{}, clientMain, .{client}) catch {
            stream.close(self.io);
            self.alloc.destroy(client);
            continue;
        };
        self.clients_mutex.lock(self.io) catch {
            stream.shutdown(self.io, .both) catch {};
            client.thread.join();
            stream.close(self.io);
            self.alloc.destroy(client);
            continue;
        };
        self.clients.append(self.alloc, client) catch {
            self.clients_mutex.unlock(self.io);
            stream.shutdown(self.io, .both) catch {};
            client.thread.join();
            stream.close(self.io);
            self.alloc.destroy(client);
            continue;
        };
        self.clients_mutex.unlock(self.io);
    }
}

/// One attached client: read its bytes, split them into lines for the queue.
/// A 0x03 (Ctrl+C from the attaching terminal) asks the running task to stop.
fn clientMain(client: *Client) void {
    defer client.done.store(true, .release);
    const srv = client.server;
    const io = srv.io;
    var buf: [4096]u8 = undefined;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(srv.alloc);
    var overflow = false;
    while (true) {
        var iov = [1][]u8{buf[0..]};
        const n = client.stream.read(io, &iov) catch return;
        if (n == 0) break;
        for (buf[0..n]) |c| {
            if (c == '\n') {
                if (!overflow) srv.pushLine(line.items);
                line.clearRetainingCapacity();
                overflow = false;
            } else if (c == 3) {
                interrupt.request();
            } else if (line.items.len < max_line) {
                line.append(srv.alloc, c) catch {};
            } else {
                overflow = true;
            }
        }
    }
    if (line.items.len > 0 and !overflow) srv.pushLine(line.items);
}

/// Stdin pump: unlike the old blocking reader it can be woken to stop, so the
/// server is joinable and freeable when the REPL quits.
fn stdinMain(self: *Server) void {
    var buf: [4096]u8 = undefined;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(self.alloc);
    var overflow = false;
    while (self.running.load(.acquire)) {
        var fds = [2]std.posix.pollfd{
            .{ .fd = 0, .events = std.posix.POLL.IN, .revents = 0 },
            .{ .fd = self.wake[0], .events = std.posix.POLL.IN, .revents = 0 },
        };
        _ = std.posix.poll(&fds, -1) catch break;
        if (fds[1].revents != 0) return;
        if (fds[0].revents == 0) continue;
        const n = C.read(0, &buf, buf.len);
        if (n < 0) {
            if (std.posix.errno(n) == .INTR) continue;
            break;
        }
        if (n == 0) {
            if (line.items.len > 0 and !overflow) self.pushLine(line.items);
            self.pushEof();
            return;
        }
        for (buf[0..@intCast(n)]) |c| {
            if (c == '\n') {
                if (!overflow) self.pushLine(line.items);
                line.clearRetainingCapacity();
                overflow = false;
            } else if (line.items.len < max_line) {
                line.append(self.alloc, c) catch {};
            } else {
                overflow = true;
            }
        }
    }
    self.pushEof();
}

// ------------------------------------------------------------ the client

/// The Server the REPL's stdout/stderr is copied to (null outside a REPL).
var active: ?*Server = null;

/// Install the server that stdoutWriteAll/stderrPrint publish to.
pub fn activate(srv: *Server) void {
    active = srv;
}

pub fn deactivate() void {
    active = null;
}

/// Called by stdoutWriteAll and stderrPrint: a no-op when no REPL is serving.
pub fn publish(bytes: []const u8) void {
    const srv = active orelse return;
    srv.broadcast(bytes);
}

/// The only state the SIGINT handler touches: the socket it should nudge.
var signal_fd = std.atomic.Value(i32).init(-1);

fn onSigint(_: std.posix.SIG) callconv(.c) void {
    const fd = signal_fd.load(.acquire);
    if (fd >= 0) {
        const byte = [_]u8{3};
        _ = C.write(fd, &byte, 1);
    }
}

fn installSigint(stream: *std.Io.net.Stream) void {
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = onSigint },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.INT, &act, null);
    signal_fd.store(stream.socket.handle, .release);
}

/// Connect to the session's socket and relay stdin/stdout until either side
/// ends. Returns the process exit code.
pub fn run(alloc: std.mem.Allocator, io: Io, session_name: []const u8) !u8 {
    const paths = session.resolvePaths(alloc, session_name) catch |err| switch (err) {
        error.InvalidSessionName => {
            eprint("zaif attach: invalid session name \"{s}\": use 1-64 letters, digits, dots, dashes or underscores\n", .{session_name});
            return 2;
        },
        else => return err,
    };
    const path = try socketPath(alloc, paths.base, paths.dir);

    const address = std.Io.net.UnixAddress.init(path) catch {
        eprint("zaif attach: the socket path for session \"{s}\" is too long ({d} bytes): set ZAIF_AI_DIR to a shorter path\n", .{ session_name, path.len });
        return 1;
    };
    var stream = address.connect(io) catch |err| switch (err) {
        error.FileNotFound, error.ConnectionRefused => {
            eprint("zaif attach: session \"{s}\" has no running interactive REPL (no attach socket at {s})\n", .{ session_name, path });
            eprint("zaif attach: start one with: zaif --session {s}\n", .{session_name});
            return 1;
        },
        else => {
            eprint("zaif attach: cannot connect to {s}: {s}\n", .{ path, @errorName(err) });
            return 1;
        },
    };
    defer stream.close(io);

    eprint("zaif attach: attached to session {s}; Ctrl+C interrupts, Ctrl+D detaches\n", .{session_name});
    installSigint(&stream);
    defer signal_fd.store(-1, .release);

    const code = relay(io, &stream);
    eprint("zaif attach: detached from session {s}\n", .{session_name});
    return code;
}

/// Poll stdin and the socket: socket bytes go to stdout, stdin bytes go to the
/// socket. EOF on either side ends the attach (the REPL stays up).
fn relay(io: Io, stream: *std.Io.net.Stream) u8 {
    var fds = [2]std.posix.pollfd{
        .{ .fd = 0, .events = std.posix.POLL.IN, .revents = 0 },
        .{ .fd = stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 },
    };
    var buf: [4096]u8 = undefined;
    while (true) {
        fds[0].revents = 0;
        fds[1].revents = 0;
        _ = std.posix.poll(&fds, -1) catch return 1;
        if ((fds[1].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0) {
            var iov = [1][]u8{buf[0..]};
            const n = stream.read(io, &iov) catch return 1;
            if (n == 0) return 0;
            writeAllFd(1, buf[0..n]);
        }
        if ((fds[0].revents & std.posix.POLL.IN) != 0) {
            const n = C.read(0, &buf, buf.len);
            if (n == 0) return 0;
            if (n > 0) {
                var wbuf: [4096]u8 = undefined;
                var w = stream.writer(io, &wbuf);
                w.interface.writeAll(buf[0..@intCast(n)]) catch return 0;
                w.interface.flush() catch return 0;
            }
        }
        if ((fds[0].revents & (std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0) return 0;
    }
}

test "an attach socket path stays short and is the same on both ends" {
    const alloc = std.testing.allocator;
    const dir = "/tmp/zaif-attach-test/default";
    const p = try socketPath(alloc, "/tmp/zaif-attach-test", dir);
    defer alloc.free(p);
    try std.testing.expectEqualStrings("/tmp/zaif-attach-test/default/attach.sock", p);

    var long_dir: [140]u8 = @splat('a');
    @memcpy(long_dir[0..5], "/tmp/");
    const q = try socketPath(alloc, "/tmp/base", &long_dir);
    defer alloc.free(q);
    try std.testing.expect(q.len <= max_socket_path);
    try std.testing.expect(std.mem.startsWith(u8, q, "/tmp/base/attach/"));
    const again = try socketPath(alloc, "/tmp/base", &long_dir);
    defer alloc.free(again);
    try std.testing.expectEqualStrings(q, again);
}

test "an attached client's lines reach the queue and its output flows back" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir);

    const server = try Server.startMode(alloc, io, dir, dir, false);
    defer server.stop();

    const address = try std.Io.net.UnixAddress.init(server.path);
    var stream = try address.connect(io);

    // Connect, type two lines (one split across writes), and read a broadcast.
    var wbuf: [256]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    try w.interface.writeAll("first line\nsecond ");
    try w.interface.flush();
    try w.interface.writeAll("line\n");
    try w.interface.flush();

    const one = server.nextLine().?;
    defer alloc.free(one);
    try std.testing.expectEqualStrings("first line", one);
    const two = server.nextLine().?;
    defer alloc.free(two);
    try std.testing.expectEqualStrings("second line", two);

    server.broadcast("reply from the REPL\n");
    var rbuf: [128]u8 = undefined;
    var iov = [1][]u8{rbuf[0..]};
    const got = try stream.read(io, &iov);
    try std.testing.expectEqualStrings("reply from the REPL\n", rbuf[0..got]);

    // A client that leaves does not stop the server: the next one still works.
    stream.close(io);
    server.broadcast("to nobody\n");
    var second = try address.connect(io);
    defer second.close(io);
    var w2buf: [128]u8 = undefined;
    var w2 = second.writer(io, &w2buf);
    try w2.interface.writeAll("after reconnect\n");
    try w2.interface.flush();
    const three = server.nextLine().?;
    defer alloc.free(three);
    try std.testing.expectEqualStrings("after reconnect", three);
}

test "stopping the server removes the owner-only socket" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir);

    const server = try Server.startMode(alloc, io, dir, dir, false);
    const path = try alloc.dupe(u8, server.path);
    defer alloc.free(path);

    const st = try Io.Dir.cwd().statFile(io, path, .{});
    try std.testing.expectEqual(Io.File.Kind.unix_domain_socket, st.kind);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), st.permissions.toMode() & 0o777);

    server.stop();
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, path, .{}));
}
