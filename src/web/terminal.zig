//! One terminal per session, shared by every browser attached to it.
//!
//! The first browser that attaches starts the PTY; later ones join the same
//! terminal and get the recent output replayed, so a phone and a laptop can
//! watch the same agent. What one browser types is seen by all of them; the
//! window size is the smallest of the attached browsers, so nothing is cut off
//! for anybody. The program is stopped when the last browser leaves.
//!
//! Threads: the reader thread owns reading from the master descriptor and is
//! the only one that fans output out; each connection thread owns its own
//! browser. Locks are taken in one order, hub -> terminal -> pty / subscriber
//! write, and never held across a blocking read. A terminal is only torn down
//! by the thread that removes it from the hub while holding the hub lock.

const std = @import("std");
const builtin = @import("builtin");

const bridge = @import("bridge.zig");
const pty_mod = @import("pty.zig");
const utf8 = @import("utf8.zig");

/// How much recent output a browser that joins late is given.
pub const replay_bytes: usize = 64 * 1024;

/// A stalled browser must not stall the terminal for everybody else.
const send_timeout_seconds: i64 = 2;

pub const Size = struct {
    cols: u16,
    rows: u16,
};

const RenderMsg = struct {
    render: struct { content: []const u8 },
};

/// One browser attached to a terminal.
const Subscriber = struct {
    term: *Terminal,
    stream: *std.Io.net.Stream,
    writer: bridge.FrameWriter,
    /// The reader thread and the connection thread both write to this stream.
    write_mutex: std.Io.Mutex = .init,
    cols: u16,
    rows: u16,
    /// One reference for the terminal's list, one for each thread using it.
    refs: std.atomic.Value(u32) = .init(1),

    fn release(self: *Subscriber, alloc: std.mem.Allocator) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            self.writer.deinit(alloc);
            alloc.destroy(self);
        }
    }

    fn send(self: *Subscriber, io: std.Io, frame: []const u8) void {
        self.write_mutex.lock(io) catch return;
        defer self.write_mutex.unlock(io);
        self.writer.writeFrame(.text, frame) catch {
            // Gone or stuck: stop writing to it and let its thread unwind.
            self.stream.shutdown(io, .both) catch {};
        };
    }
};

pub const Terminal = struct {
    hub: *Hub,
    session: []u8,
    pty: pty_mod.Pty,
    /// Guards subscribers, the window size, the replay buffer and the flags.
    mutex: std.Io.Mutex = .init,
    /// Guards the master descriptor: writes, resizes and the close.
    pty_mutex: std.Io.Mutex = .init,
    pty_closed: bool = false,
    subscribers: std.ArrayList(*Subscriber) = .empty,
    cols: u16,
    rows: u16,
    tail: std.ArrayList(u8) = .empty,
    child_gone: bool = false,
    stopped: bool = false,
    reader: ?std.Thread = null,

    fn writeInput(self: *Terminal, bytes: []const u8) void {
        const io = self.hub.io;
        self.pty_mutex.lock(io) catch return;
        defer self.pty_mutex.unlock(io);
        if (self.pty_closed) return;
        self.pty.write(bytes);
    }

    fn applySize(self: *Terminal, cols: u16, rows: u16) void {
        const io = self.hub.io;
        self.pty_mutex.lock(io) catch return;
        defer self.pty_mutex.unlock(io);
        if (self.pty_closed) return;
        self.pty.resize(cols, rows);
    }

    fn closePty(self: *Terminal) void {
        const io = self.hub.io;
        self.pty_mutex.lock(io) catch {};
        if (!self.pty_closed) {
            self.pty_closed = true;
            self.pty.closeMaster();
        }
        self.pty_mutex.unlock(io);
    }

    /// The smallest attached browser wins, so nobody loses columns or rows.
    /// Called with mutex held.
    fn recomputeSizeLocked(self: *Terminal) void {
        var cols: u16 = 0;
        var rows: u16 = 0;
        for (self.subscribers.items) |sub| {
            if (cols == 0 or sub.cols < cols) cols = sub.cols;
            if (rows == 0 or sub.rows < rows) rows = sub.rows;
        }
        if (cols == 0 or rows == 0) return;
        if (cols == self.cols and rows == self.rows) return;
        self.cols = cols;
        self.rows = rows;
        self.applySize(cols, rows);
    }

    /// Remember recent output and hand it to every attached browser. The
    /// snapshot is taken under the lock so a browser that is detaching cannot
    /// be freed while it is being written to; the writes happen outside it so
    /// one slow browser does not hold up the terminal.
    fn fanOut(self: *Terminal, text: []const u8, frame: []const u8) void {
        const hub = self.hub;
        const io = hub.io;

        var targets: std.ArrayList(*Subscriber) = .empty;
        defer targets.deinit(hub.alloc);

        self.mutex.lock(io) catch return;
        self.tail.appendSlice(hub.alloc, text) catch {};
        if (self.tail.items.len > replay_bytes) {
            const keep = replay_bytes / 2;
            const drop = self.tail.items.len - keep;
            std.mem.copyForwards(u8, self.tail.items[0..keep], self.tail.items[drop..]);
            self.tail.items.len = keep;
        }
        for (self.subscribers.items) |sub| {
            _ = sub.refs.fetchAdd(1, .monotonic);
            targets.append(hub.alloc, sub) catch {
                _ = sub.refs.fetchSub(1, .monotonic);
            };
        }
        self.mutex.unlock(io);

        for (targets.items) |sub| {
            sub.send(io, frame);
            sub.release(hub.alloc);
        }
    }

    /// The program exited: wake every browser so its connection unwinds.
    fn childGone(self: *Terminal) void {
        const hub = self.hub;
        const io = hub.io;

        var targets: std.ArrayList(*Subscriber) = .empty;
        defer targets.deinit(hub.alloc);

        self.mutex.lock(io) catch return;
        self.child_gone = true;
        for (self.subscribers.items) |sub| {
            _ = sub.refs.fetchAdd(1, .monotonic);
            targets.append(hub.alloc, sub) catch {
                _ = sub.refs.fetchSub(1, .monotonic);
            };
        }
        self.mutex.unlock(io);

        for (targets.items) |sub| {
            sub.stream.shutdown(io, .both) catch {};
            sub.release(hub.alloc);
        }
    }
};

/// The terminals of one gateway, keyed by session name.
pub const Hub = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    /// Command run in a terminal; empty means "this binary --session <name>".
    argv: []const []const u8 = &.{},
    mutex: std.Io.Mutex = .init,
    terminals: std.ArrayList(*Terminal) = .empty,

    pub fn init(io: std.Io, alloc: std.mem.Allocator, argv: []const []const u8) Hub {
        return .{ .io = io, .alloc = alloc, .argv = argv };
    }

    /// Stop every terminal and release the list. Only call this once no
    /// connection thread can still be attached: it frees what they point at.
    pub fn deinit(self: *Hub) void {
        self.stopAll();
        self.terminals.deinit(self.alloc);
    }

    /// Stop every terminal. Only call this once no connection thread can still
    /// be attached: it frees the terminals they point at.
    pub fn stopAll(self: *Hub) void {
        var snapshot: std.ArrayList(*Terminal) = .empty;
        defer snapshot.deinit(self.alloc);

        self.mutex.lock(self.io) catch {};
        snapshot.appendSlice(self.alloc, self.terminals.items) catch {};
        self.mutex.unlock(self.io);

        for (snapshot.items) |term| self.stopTerminal(term, true);
    }

    /// Stop one terminal when nothing is attached to it (or unconditionally
    /// with "force"). Whoever removes it from the list while holding the hub
    /// lock owns the teardown, so two callers cannot free it twice.
    pub fn stopTerminal(self: *Hub, term: *Terminal, force: bool) void {
        const io = self.io;
        const alloc = self.alloc;

        self.mutex.lock(io) catch return;
        var present = false;
        for (self.terminals.items) |candidate| {
            if (candidate == term) {
                present = true;
                break;
            }
        }
        if (!present) {
            // Another thread already owns the teardown; do not touch it.
            self.mutex.unlock(io);
            return;
        }

        var leftovers: std.ArrayList(*Subscriber) = .empty;
        errdefer leftovers.deinit(alloc);

        term.mutex.lock(io) catch {
            self.mutex.unlock(io);
            return;
        };
        if (!force and term.subscribers.items.len != 0) {
            term.mutex.unlock(io);
            self.mutex.unlock(io);
            return;
        }
        for (self.terminals.items, 0..) |candidate, index| {
            if (candidate != term) continue;
            _ = self.terminals.orderedRemove(index);
            break;
        }
        term.stopped = true;
        const reader = term.reader;
        term.reader = null;
        for (term.subscribers.items) |sub| {
            leftovers.append(alloc, sub) catch {};
        }
        term.mutex.unlock(io);
        self.mutex.unlock(io);

        // The child exits, so the reader's read returns; only then is the
        // master descriptor closed, and only by this thread.
        term.pty.signal();
        if (reader) |thread| thread.join();
        term.closePty();

        for (leftovers.items) |sub| sub.release(alloc);
        leftovers.deinit(alloc);
        term.subscribers.deinit(alloc);
        term.tail.deinit(alloc);
        alloc.free(term.session);
        alloc.destroy(term);
    }

    /// Attach a browser to the session's terminal, starting it when this is
    /// the first browser. The caller owns the returned attachment and must
    /// close it.
    pub fn attach(
        self: *Hub,
        session: []const u8,
        stream: *std.Io.net.Stream,
        size: Size,
    ) !*Attachment {
        const io = self.io;
        const alloc = self.alloc;

        // The hub lock is held for the whole attach: a terminal cannot be torn
        // down underneath a browser that is joining it.
        self.mutex.lock(io) catch return error.Locked;
        defer self.mutex.unlock(io);

        var term: ?*Terminal = null;
        for (self.terminals.items) |candidate| {
            if (std.mem.eql(u8, candidate.session, session)) {
                term = candidate;
                break;
            }
        }
        if (term == null) {
            const started = try self.startTerminal(session, size);
            try self.terminals.append(alloc, started);
            term = started;
        }

        const sub = try alloc.create(Subscriber);
        errdefer alloc.destroy(sub);
        sub.* = .{
            .term = term.?,
            .stream = stream,
            .writer = try bridge.FrameWriter.init(alloc, io, stream, bridge.max_ws_payload),
            .cols = size.cols,
            .rows = size.rows,
        };
        errdefer sub.writer.deinit(alloc);

        const attachment = try alloc.create(Attachment);
        errdefer alloc.destroy(attachment);
        attachment.* = .{ .hub = self, .term = term.?, .sub = sub };

        term.?.mutex.lock(io) catch return error.Locked;
        if (term.?.stopped or term.?.child_gone) {
            term.?.mutex.unlock(io);
            return error.TerminalGone;
        }
        term.?.subscribers.append(alloc, sub) catch {
            term.?.mutex.unlock(io);
            return error.OutOfMemory;
        };
        // Replayed under the terminal lock, before any live frame can reach
        // this browser: it is already in the list, so a reader that snapshots
        // after this point writes only after the replay.
        if (term.?.tail.items.len > 0) {
            const frame = try std.json.Stringify.valueAlloc(
                alloc,
                RenderMsg{ .render = .{ .content = term.?.tail.items } },
                .{},
            );
            defer alloc.free(frame);
            sub.write_mutex.lock(io) catch {};
            sub.writer.writeFrame(.text, frame) catch {};
            sub.write_mutex.unlock(io);
        }
        term.?.recomputeSizeLocked();
        term.?.mutex.unlock(io);

        return attachment;
    }

    fn startTerminal(self: *Hub, session: []const u8, size: Size) !*Terminal {
        const alloc = self.alloc;

        const term = try alloc.create(Terminal);
        errdefer alloc.destroy(term);

        const name = try alloc.dupe(u8, session);
        errdefer alloc.free(name);

        const pty = try self.startPty(session, size);
        errdefer pty.closeMaster();

        term.* = .{
            .hub = self,
            .session = name,
            .pty = pty,
            .cols = size.cols,
            .rows = size.rows,
        };
        term.reader = std.Thread.spawn(.{}, readerMain, .{term}) catch {
            term.pty.signal();
            return error.ThreadSpawnFailed;
        };
        return term;
    }

    fn startPty(self: *Hub, session: []const u8, size: Size) !pty_mod.Pty {
        if (self.argv.len > 0) {
            return pty_mod.Pty.start(self.alloc, self.argv, size.cols, size.rows);
        }
        var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
        const exe_len = std.process.executablePath(self.io, &exe_buf) catch return error.NoExecutablePath;
        const argv = [_][]const u8{ exe_buf[0..exe_len], "--session", session };
        return pty_mod.Pty.start(self.alloc, &argv, size.cols, size.rows);
    }
};

/// A browser's handle on a terminal.
pub const Attachment = struct {
    hub: *Hub,
    term: *Terminal,
    sub: *Subscriber,

    pub fn resize(self: *Attachment, size: Size) void {
        const io = self.hub.io;
        self.term.mutex.lock(io) catch return;
        self.sub.cols = size.cols;
        self.sub.rows = size.rows;
        self.term.recomputeSizeLocked();
        self.term.mutex.unlock(io);
    }

    pub fn input(self: *Attachment, bytes: []const u8) void {
        self.term.writeInput(bytes);
    }

    /// Detach, say goodbye and stop the terminal when this was the last
    /// browser. Call it once; the attachment is freed.
    pub fn close(self: *Attachment) void {
        const hub = self.hub;
        const io = hub.io;
        const term = self.term;
        const sub = self.sub;

        term.mutex.lock(io) catch {};
        for (term.subscribers.items, 0..) |candidate, index| {
            if (candidate != sub) continue;
            _ = term.subscribers.orderedRemove(index);
            break;
        }
        term.recomputeSizeLocked();
        term.mutex.unlock(io);

        sub.write_mutex.lock(io) catch {};
        sub.writer.writeFrame(.close, &.{}) catch {};
        sub.stream.shutdown(io, .both) catch {};
        sub.write_mutex.unlock(io);
        sub.release(hub.alloc);

        // The terminal may be freed here, so nothing may touch it afterwards.
        hub.stopTerminal(term, false);
        hub.alloc.destroy(self);
    }
};

/// Give up on a browser that stops reading, instead of blocking the terminal.
pub fn setSendTimeout(stream: *std.Io.net.Stream) void {
    if (builtin.os.tag == .windows) return;
    const tv: std.posix.timeval = .{ .sec = send_timeout_seconds, .usec = 0 };
    std.posix.setsockopt(
        stream.socket.handle,
        std.posix.SOL.SOCKET,
        std.posix.SO.SNDTIMEO,
        std.mem.asBytes(&tv),
    ) catch {};
}

fn readerMain(term: *Terminal) void {
    const hub = term.hub;
    var text = utf8.Stream{};
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = term.pty.read(&buf);
        if (n == 0) break;
        const ready = text.take(hub.alloc, buf[0..n]) catch break;
        if (ready.len == 0) {
            hub.alloc.free(ready);
            continue;
        }
        const frame = std.json.Stringify.valueAlloc(
            hub.alloc,
            RenderMsg{ .render = .{ .content = ready } },
            .{},
        ) catch {
            hub.alloc.free(ready);
            break;
        };
        term.fanOut(ready, frame);
        hub.alloc.free(ready);
        hub.alloc.free(frame);
    }
    term.childGone();
}

// ===========================================================================
// Tests
// ===========================================================================

test "zaif web terminal shares one program between two browsers" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir);

    // The program records every start, then echoes what it is sent.
    const script = try std.fmt.allocPrint(
        alloc,
        "echo started >> '{s}/starts'; printf 'READY\n'; cat",
        .{dir},
    );
    defer alloc.free(script);
    const argv = [_][]const u8{ "/bin/sh", "-c", script };

    const addr = try std.Io.net.IpAddress.parseLiteral("127.0.0.1:0");
    var server = try addr.listen(io, .{ .reuse_address = true, .kernel_backlog = 8 });
    defer server.deinit(io);
    const connect_addr = try std.Io.net.IpAddress.parse("127.0.0.1", server.socket.address.getPort());

    var hub = Hub.init(io, alloc, &argv);
    defer hub.deinit();

    // Each browser is a client socket; the gateway side is the accepted one.
    var first = try connect_addr.connect(io, .{ .mode = .stream });
    defer first.close(io);
    var first_host = try server.accept(io);
    defer first_host.close(io);
    var second = try connect_addr.connect(io, .{ .mode = .stream });
    defer second.close(io);
    var second_host = try server.accept(io);
    defer second_host.close(io);

    var first_reader = try bridge.FrameReader.init(alloc, io, &first, bridge.max_ws_payload);
    defer first_reader.deinit(alloc);
    first_reader.decoder.require_mask = false;
    var second_reader = try bridge.FrameReader.init(alloc, io, &second, bridge.max_ws_payload);
    defer second_reader.deinit(alloc);
    second_reader.decoder.require_mask = false;

    const a = try hub.attach("demo", &first_host, .{ .cols = 80, .rows = 24 });
    defer a.close();

    // The program is up: its banner reached the first browser.
    const ready = (try first_reader.next()).?;
    try std.testing.expect(std.mem.indexOf(u8, ready.payload, "READY") != null);

    const b = try hub.attach("demo", &second_host, .{ .cols = 100, .rows = 30 });
    defer b.close();

    // One program, however many browsers: the starts file has a single line.
    const starts_path = try std.fmt.allocPrint(alloc, "{s}/starts", .{dir});
    defer alloc.free(starts_path);
    const starts = try std.Io.Dir.cwd().readFileAlloc(io, starts_path, alloc, .limited(4096));
    defer alloc.free(starts);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, starts, "started"));

    // The second browser is given the recent output when it joins.
    const joined = (try second_reader.next()).?;
    try std.testing.expect(std.mem.indexOf(u8, joined.payload, "READY") != null);

    // What the first browser types is seen by the second.
    a.input("SHARED\n");
    const echoed = (try second_reader.next()).?;
    try std.testing.expect(std.mem.indexOf(u8, echoed.payload, "SHARED") != null);
}

test "zaif web terminal stops the program when the last browser leaves" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const addr = try std.Io.net.IpAddress.parseLiteral("127.0.0.1:0");
    var server = try addr.listen(io, .{ .reuse_address = true, .kernel_backlog = 8 });
    defer server.deinit(io);
    const connect_addr = try std.Io.net.IpAddress.parse("127.0.0.1", server.socket.address.getPort());

    var hub = Hub.init(io, alloc, &.{"/bin/cat"});
    defer hub.deinit();

    var browser = try connect_addr.connect(io, .{ .mode = .stream });
    defer browser.close(io);
    var host = try server.accept(io);
    defer host.close(io);

    const a = try hub.attach("demo", &host, .{ .cols = 80, .rows = 24 });
    try std.testing.expectEqual(@as(usize, 1), hub.terminals.items.len);
    a.close();
    try std.testing.expectEqual(@as(usize, 0), hub.terminals.items.len);

    // A new browser starts a fresh terminal.
    var browser2 = try connect_addr.connect(io, .{ .mode = .stream });
    defer browser2.close(io);
    var host2 = try server.accept(io);
    defer host2.close(io);
    const again = try hub.attach("demo", &host2, .{ .cols = 80, .rows = 24 });
    defer again.close();
    try std.testing.expectEqual(@as(usize, 1), hub.terminals.items.len);
}
