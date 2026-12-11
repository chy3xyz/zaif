//! Minimal HTTP/1.1 listener for the in-repo web gateway.
//!
//! One thread accepts connections, each connection gets a thread of its own
//! so a long lived WebSocket does not block anybody else. A connection is
//! read up to the end of the request headers (header limit from http.zig),
//! handed to the handler and answered with one response and
//! Connection: close. A handler may instead take the connection over, which
//! is how the WebSocket upgrade works.
//!
//! A watchdog thread drops connections that do not finish their headers in
//! time, so a client that opens a socket and then stalls (slowloris) cannot
//! pin a thread forever. Once the headers are in, the connection is the
//! handler's and the watchdog leaves it alone.
//!
//! No keep-alive, no chunked bodies, no TLS: a reverse proxy terminates TLS.

const std = @import("std");
const http = @import("http.zig");

pub const Handler = struct {
    ctx: *anyopaque,
    /// Fill out with a complete HTTP response and return its length.
    onRequest: *const fn (
        ctx: *anyopaque,
        request: http.Request,
        raw: []u8,
        out: []u8,
    ) anyerror!usize,
    /// Take the connection over, e.g. for a WebSocket upgrade. The handler
    /// writes the response itself. The listener closes the socket after
    /// this returns.
    onUpgrade: ?*const fn (
        ctx: *anyopaque,
        request: http.Request,
        raw: []u8,
        stream: *std.Io.net.Stream,
    ) anyerror!void = null,
};

/// One accepted connection and the thread that serves it.
const Connection = struct {
    thread: std.Thread,
    stream: std.Io.net.Stream,
    /// Guards the socket against a shutdown racing the close in
    /// finishConnection: they run on different threads, and the descriptor
    /// number can be recycled the moment it is closed.
    mutex: std.Io.Mutex = .init,
    closed: bool = false,
    done: std.atomic.Value(bool) = .init(false),
    /// Set once the request headers are complete, so the watchdog leaves a
    /// long lived WebSocket alone.
    headers_done: std.atomic.Value(bool) = .init(false),
    /// Monotonic time the connection was accepted.
    started_ns: i96 = 0,
};

pub const Listener = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    server: std.Io.net.Server,
    /// The address the listener was asked to bind, used to wake a blocked
    /// accept() when shutting down.
    address: std.Io.net.IpAddress,
    thread: ?std.Thread = null,
    watchdog: ?std.Thread = null,
    handler: Handler,
    running: std.atomic.Value(bool) = .init(false),
    port: u16,
    connections: std.ArrayList(*Connection) = .empty,
    mutex: std.Io.Mutex = .init,
    /// Size of the response buffer handed to the request handler. The
    /// browser page and the xterm addon are served from memory, so this has
    /// to fit the largest asset.
    response_buffer_size: usize = 512 * 1024,
    /// How long a connection may take to deliver its request headers. Zero
    /// or less disables the watchdog.
    header_timeout_ns: i64 = 10 * std.time.ns_per_s,
    /// Cap on simultaneously open connections (0 = unlimited).
    max_connections: u32 = 0,
    /// Connections the watchdog dropped for stalling on their headers.
    slow_drops: std.atomic.Value(u32) = .init(0),
    /// Connections refused because the cap was reached.
    cap_refusals: std.atomic.Value(u32) = .init(0),

    pub fn init(
        io: std.Io,
        alloc: std.mem.Allocator,
        address: std.Io.net.IpAddress,
        handler: Handler,
    ) !Listener {
        const server = try address.listen(io, .{
            .reuse_address = true,
            .kernel_backlog = 32,
        });
        return .{
            .io = io,
            .alloc = alloc,
            .server = server,
            .address = address,
            .handler = handler,
            .port = server.socket.address.getPort(),
        };
    }

    pub fn start(self: *Listener) !void {
        if (self.thread != null) return;
        self.running.store(true, .release);
        self.thread = try std.Thread.spawn(.{}, acceptLoop, .{self});
        // A watchdog that cannot start only costs the slowloris protection,
        // so the listener still serves.
        if (self.header_timeout_ns > 0) {
            self.watchdog = std.Thread.spawn(.{}, watchdogMain, .{self}) catch null;
        }
    }

    pub fn stop(self: *Listener) void {
        if (self.thread == null) return;
        self.running.store(false, .release);
        // Closing a socket does not reliably wake a thread blocked in
        // accept(), so knock on the door ourselves. The accept loop closes
        // that connection without serving it once it sees running == false.
        self.wakeAccept();
        self.thread.?.join();
        self.thread = null;
        if (self.watchdog) |watchdog| {
            watchdog.join();
            self.watchdog = null;
        }
        self.server.deinit(self.io);

        // Wake up the connections that are still running. A connection that
        // is already done has closed its socket, so leave it alone.
        self.lock();
        for (self.connections.items) |conn| {
            conn.mutex.lock(self.io) catch continue;
            if (!conn.closed) conn.stream.shutdown(self.io, .both) catch {};
            conn.mutex.unlock(self.io);
        }
        self.unlock();

        for (self.connections.items) |conn| {
            conn.thread.join();
            self.alloc.destroy(conn);
        }
        self.connections.deinit(self.alloc);
        self.connections = .empty;
    }

    /// Connect to ourselves so accept() returns. Best effort: the loop
    /// notices running == false on its own if a client shows up first.
    fn wakeAccept(self: *Listener) void {
        var address = self.address;
        address.setPort(self.port);
        var stream = address.connect(self.io, .{ .mode = .stream }) catch return;
        stream.close(self.io);
    }

    fn lock(self: *Listener) void {
        self.mutex.lock(self.io) catch {};
    }

    fn unlock(self: *Listener) void {
        self.mutex.unlock(self.io);
    }

    fn acceptLoop(self: *Listener) void {
        while (self.running.load(.acquire)) {
            var stream = self.server.accept(self.io) catch |err| switch (err) {
                error.SocketNotListening, error.Canceled => return,
                else => continue,
            };
            if (!self.running.load(.acquire)) {
                stream.close(self.io);
                return;
            }
            self.sweep();
            if (self.max_connections != 0 and self.liveConnections() >= self.max_connections) {
                _ = self.cap_refusals.fetchAdd(1, .monotonic);
                stream.close(self.io);
                continue;
            }

            const conn = self.alloc.create(Connection) catch {
                stream.close(self.io);
                continue;
            };
            conn.* = .{
                .thread = undefined,
                .stream = stream,
                .started_ns = std.Io.Clock.awake.now(self.io).nanoseconds,
            };

            self.lock();
            self.connections.append(self.alloc, conn) catch {
                self.unlock();
                self.alloc.destroy(conn);
                stream.close(self.io);
                continue;
            };
            self.unlock();

            conn.thread = std.Thread.spawn(.{}, connectionMain, .{ self, conn }) catch {
                self.remove(conn);
                self.alloc.destroy(conn);
                stream.close(self.io);
                continue;
            };
        }
    }

    fn liveConnections(self: *Listener) u32 {
        self.lock();
        defer self.unlock();
        var live: u32 = 0;
        for (self.connections.items) |conn| {
            if (!conn.done.load(.acquire)) live += 1;
        }
        return live;
    }

    /// Drop the connections that already finished.
    fn sweep(self: *Listener) void {
        self.lock();
        var index: usize = 0;
        while (index < self.connections.items.len) {
            const conn = self.connections.items[index];
            if (!conn.done.load(.acquire)) {
                index += 1;
                continue;
            }
            _ = self.connections.orderedRemove(index);
            self.unlock();
            conn.thread.join();
            self.alloc.destroy(conn);
            self.lock();
        }
        self.unlock();
    }

    fn remove(self: *Listener, target: *Connection) void {
        self.lock();
        for (self.connections.items, 0..) |conn, index| {
            if (conn == target) {
                _ = self.connections.orderedRemove(index);
                break;
            }
        }
        self.unlock();
    }

    /// Shut a connection down, unless its thread already closed the socket.
    fn shutdownConn(self: *Listener, conn: *Connection) void {
        conn.mutex.lock(self.io) catch return;
        defer conn.mutex.unlock(self.io);
        if (conn.closed) return;
        conn.stream.shutdown(self.io, .both) catch {};
    }

    fn connectionMain(self: *Listener, conn: *Connection) void {
        defer self.finishConnection(conn);
        self.handleConnection(conn);
    }

    /// Close the socket exactly once, with the descriptor still guarded so a
    /// watchdog or stop() shutdown cannot race the close and hit a recycled
    /// descriptor.
    fn finishConnection(self: *Listener, conn: *Connection) void {
        conn.mutex.lock(self.io) catch {};
        conn.closed = true;
        conn.done.store(true, .release);
        conn.stream.close(self.io);
        conn.mutex.unlock(self.io);
    }

    /// Drop connections that never finish their request headers.
    fn watchdogMain(self: *Listener) void {
        const step_ns: i64 = @max(@min(@divTrunc(self.header_timeout_ns, 4), std.time.ns_per_s), std.time.ns_per_ms);
        while (self.running.load(.acquire)) {
            std.Io.sleep(self.io, .{ .nanoseconds = step_ns }, .awake) catch break;
            if (!self.running.load(.acquire)) break;
            const now = std.Io.Clock.awake.now(self.io).nanoseconds;

            self.lock();
            for (self.connections.items) |conn| {
                if (conn.done.load(.acquire) or conn.headers_done.load(.acquire)) continue;
                if (now - conn.started_ns < self.header_timeout_ns) continue;
                _ = self.slow_drops.fetchAdd(1, .monotonic);
                self.shutdownConn(conn);
            }
            self.unlock();
        }
    }

    fn handleConnection(self: *Listener, conn: *Connection) void {
        const stream = &conn.stream;
        var raw: [http.max_header_hint + 4096]u8 = undefined;
        var used: usize = 0;
        while (used < raw.len) {
            var iov = [_][]u8{raw[used..]};
            const n = stream.read(self.io, &iov) catch return;
            if (n == 0) return;
            used += n;
            if (std.mem.indexOf(u8, raw[0..used], "\r\n\r\n") != null) break;
        }

        const req = http.parse(raw[0..used], .{}) catch {
            sendFixed(self, stream, 400, "text/plain", "bad request\n");
            return;
        };
        // From here on the connection belongs to the handler: a WebSocket
        // may live for hours.
        conn.headers_done.store(true, .release);

        if (self.handler.onUpgrade) |onUpgrade| {
            if (isWebSocketUpgrade(raw[0..used], req)) {
                onUpgrade(self.handler.ctx, req, raw[0..used], stream) catch {
                    sendFixed(self, stream, 500, "text/plain", "internal error\n");
                };
                return;
            }
        }

        const out = self.alloc.alloc(u8, self.response_buffer_size) catch {
            sendFixed(self, stream, 500, "text/plain", "internal error\n");
            return;
        };
        defer self.alloc.free(out);

        const n = self.handler.onRequest(self.handler.ctx, req, raw[0..used], out) catch {
            sendFixed(self, stream, 500, "text/plain", "internal error\n");
            return;
        };
        var wbuf: [4096]u8 = undefined;
        var w = stream.writer(self.io, &wbuf);
        w.interface.writeAll(out[0..n]) catch return;
        w.interface.flush() catch {};
    }

    fn sendFixed(
        self: *Listener,
        stream: *std.Io.net.Stream,
        status: u16,
        content_type: []const u8,
        body: []const u8,
    ) void {
        var out: [1024]u8 = undefined;
        const n = http.writeResponse(&out, status, content_type, body, false) catch return;
        var wbuf: [1024]u8 = undefined;
        var w = stream.writer(self.io, &wbuf);
        w.interface.writeAll(out[0..n]) catch return;
        w.interface.flush() catch {};
    }
};

pub fn isWebSocketUpgrade(raw: []u8, req: http.Request) bool {
    if (!headerHasToken(raw, req, "Upgrade", "websocket")) return false;
    return headerHasToken(raw, req, "Connection", "upgrade");
}

/// True when a header carries the given token in a comma separated list.
pub fn headerHasToken(raw: []const u8, req: http.Request, name: []const u8, token: []const u8) bool {
    const value = http.headerValue(raw, req, name) orelse return false;
    var parts = std.mem.splitScalar(u8, value, ',');
    while (parts.next()) |part| {
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, part, " \t"), token)) return true;
    }
    return false;
}

// ===========================================================================
// Tests
// ===========================================================================

fn testHandler(_: *anyopaque, req: http.Request, _: []u8, out: []u8) anyerror!usize {
    if (std.mem.eql(u8, req.path, "/health")) {
        return http.writeResponse(out, 200, "text/plain", "ok\n", false);
    }
    return http.writeResponse(out, 404, "text/plain", "not found\n", false);
}

fn testConnect(alloc: std.mem.Allocator, io: std.Io, port: u16) !std.Io.net.Stream {
    const connect_text = try std.fmt.allocPrint(alloc, "127.0.0.1:{d}", .{port});
    defer alloc.free(connect_text);
    const connect_addr = try std.Io.net.IpAddress.parseLiteral(connect_text);
    return connect_addr.connect(io, .{ .mode = .stream });
}

/// Wait for a counter to reach "want" without ever blocking forever: the
/// point of these tests is a timeout, so a missing timeout must fail the
/// test instead of hanging it.
fn waitForCounter(counter: *std.atomic.Value(u32), want: u32) bool {
    var waited: usize = 0;
    while (waited < 150) : (waited += 1) {
        if (counter.load(.acquire) >= want) return true;
        std.Io.sleep(std.testing.io, .{ .nanoseconds = 20 * std.time.ns_per_ms }, .awake) catch {};
    }
    return false;
}

test "zaif web listener serves /health" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const addr = try std.Io.net.IpAddress.parseLiteral("127.0.0.1:0");
    var listener = try Listener.init(io, alloc, addr, .{
        .ctx = @ptrFromInt(@alignOf(u8)),
        .onRequest = testHandler,
    });
    try listener.start();
    defer listener.stop();

    var stream = try testConnect(alloc, io, listener.port);
    defer stream.close(io);

    var req_buf: [256]u8 = undefined;
    const req = try std.fmt.bufPrint(&req_buf, "GET /health HTTP/1.1\r\nHost: x\r\n\r\n", .{});
    var wbuf: [256]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    try w.interface.writeAll(req);
    try w.interface.flush();

    var resp: [1024]u8 = undefined;
    var got: usize = 0;
    while (got < resp.len) {
        var riov = [_][]u8{resp[got..]};
        const n = try stream.read(io, &riov);
        if (n == 0) break;
        got += n;
        if (std.mem.indexOf(u8, resp[0..got], "\r\n\r\n") != null) break;
    }
    const text = resp[0..got];
    try std.testing.expect(std.mem.startsWith(u8, text, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.endsWith(u8, text, "ok\n"));
}

test "zaif web listener drops a connection that stalls on its headers" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const addr = try std.Io.net.IpAddress.parseLiteral("127.0.0.1:0");
    var listener = try Listener.init(io, alloc, addr, .{
        .ctx = @ptrFromInt(@alignOf(u8)),
        .onRequest = testHandler,
    });
    listener.header_timeout_ns = 100 * std.time.ns_per_ms;
    try listener.start();
    defer listener.stop();

    var stream = try testConnect(alloc, io, listener.port);
    defer stream.close(io);

    // A request line and one header, then silence: the classic slowloris.
    var wbuf: [128]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    try w.interface.writeAll("GET / HTTP/1.1\r\nHost: x\r\n");
    try w.interface.flush();

    try std.testing.expect(waitForCounter(&listener.slow_drops, 1));

    // The server hung up: reading returns end of stream, not a response.
    var resp: [128]u8 = undefined;
    var riov = [_][]u8{resp[0..]};
    const n = stream.read(io, riov[0..]) catch 0;
    try std.testing.expectEqual(@as(usize, 0), n);
}

test "zaif web listener refuses connections past its cap" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const addr = try std.Io.net.IpAddress.parseLiteral("127.0.0.1:0");
    var listener = try Listener.init(io, alloc, addr, .{
        .ctx = @ptrFromInt(@alignOf(u8)),
        .onRequest = testHandler,
    });
    listener.max_connections = 1;
    // No watchdog: the first connection is meant to stay open.
    listener.header_timeout_ns = 0;
    try listener.start();
    defer listener.stop();

    var first = try testConnect(alloc, io, listener.port);
    defer first.close(io);
    var second = try testConnect(alloc, io, listener.port);
    defer second.close(io);

    try std.testing.expect(waitForCounter(&listener.cap_refusals, 1));

    var resp: [128]u8 = undefined;
    var riov = [_][]u8{resp[0..]};
    const n = second.read(io, riov[0..]) catch 0;
    try std.testing.expectEqual(@as(usize, 0), n);
}

const UpgradeContext = struct {
    called: bool = false,
};

fn upgradeHandler(ctx: *anyopaque, req: http.Request, _: []u8, stream: *std.Io.net.Stream) anyerror!void {
    const state: *UpgradeContext = @ptrCast(@alignCast(ctx));
    state.called = true;

    var out: [256]u8 = undefined;
    const resp_text = try std.fmt.bufPrint(&out, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n\r\n", .{});
    var wbuf: [256]u8 = undefined;
    var w = stream.writer(std.testing.io, &wbuf);
    try w.interface.writeAll(resp_text);
    try w.interface.flush();
    _ = req;
}

test "zaif web listener hands a websocket upgrade to the handler" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const addr = try std.Io.net.IpAddress.parseLiteral("127.0.0.1:0");
    var state = UpgradeContext{};
    var listener = try Listener.init(io, alloc, addr, .{
        .ctx = @ptrCast(&state),
        .onRequest = testHandler,
        .onUpgrade = upgradeHandler,
    });
    try listener.start();
    defer listener.stop();

    var stream = try testConnect(alloc, io, listener.port);
    defer stream.close(io);

    var req_buf: [256]u8 = undefined;
    const req = try std.fmt.bufPrint(
        &req_buf,
        "GET /ws/demo HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: keep-alive, Upgrade\r\n\r\n",
        .{},
    );
    var wbuf: [256]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    try w.interface.writeAll(req);
    try w.interface.flush();

    var resp: [512]u8 = undefined;
    var got: usize = 0;
    while (got < resp.len) {
        var riov = [_][]u8{resp[got..]};
        const n = try stream.read(io, &riov);
        if (n == 0) break;
        got += n;
        if (std.mem.indexOf(u8, resp[0..got], "\r\n\r\n") != null) break;
    }
    try std.testing.expect(std.mem.startsWith(u8, resp[0..got], "HTTP/1.1 101 Switching Protocols\r\n"));
    try std.testing.expect(state.called);
}
