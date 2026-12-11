//! The HTTP surface and the WebSocket terminal.
//!
//! One port serves the page, its assets, /health, /sessions and /preflight,
//! and upgrades /ws/<session> to a WebSocket. The token decides whether the
//! browser may type; the terminal itself is a PTY running zaif, started when
//! the page attaches and stopped when it goes away.

const std = @import("std");

const auth = @import("auth.zig");
const assets = @import("assets.zig");
const bridge = @import("bridge.zig");
const http = @import("http.zig");
const listener_mod = @import("listener.zig");
const protocol = @import("protocol.zig");
const pty_mod = @import("pty.zig");
const store = @import("store.zig");
const utf8 = @import("utf8.zig");
const ws = @import("ws.zig");

/// Longest session name accepted in a request path.
pub const max_name_len: usize = 128;

/// The notice the page shows when its token is read-only.
pub const read_only_notice = "{\"read_only\":true}";

pub const Options = struct {
    alloc: std.mem.Allocator,
    ip: []const u8 = "127.0.0.1",
    port: u16 = 2010,
    /// Directory that holds the <session>.json token files.
    token_dir: []const u8,
    /// Where to mirror the live attach counts (<cache>/live-<port>.state).
    /// null keeps the counts in memory only.
    cache_dir: ?[]const u8 = null,
    /// Path prefix the gateway is served under, e.g. "/user/alice".
    base_path: []const u8 = "",
    /// 0 means unlimited.
    max_connections: u32 = 0,
    /// Command run in the terminal. Empty means "this binary, --session
    /// <name>", which is what a browser wants.
    argv: []const []const u8 = &.{},
};

/// One session and the number of browsers currently attached to it.
const Attach = struct {
    name: []u8,
    count: u32,
};

const RenderMsg = struct {
    render: struct { content: []const u8 },
};

const LogErrorMsg = struct {
    log_error: struct { lines: []const []const u8 },
};

pub const Gateway = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    token_dir: []const u8,
    cache_dir: ?[]const u8 = null,
    base_path: []const u8 = "",
    max_connections: u32 = 0,
    argv: []const []const u8 = &.{},
    /// The address actually bound, so --status can advertise it.
    bind: [64]u8 = undefined,
    bind_len: usize = 0,
    listener: ?listener_mod.Listener = null,
    /// Per-session browser counts, guarded by attach_mutex.
    attaches: std.ArrayList(Attach) = .empty,
    attach_mutex: std.Io.Mutex = .init,
    inflight: std.atomic.Value(u32) = .init(0),
    /// Set once shutdown begins so preflight stops handing out sessions.
    closing: std.atomic.Value(bool) = .init(false),

    pub fn init(
        io: std.Io,
        alloc: std.mem.Allocator,
        token_dir: []const u8,
        base_path: []const u8,
        max_connections: u32,
    ) Gateway {
        return .{
            .io = io,
            .alloc = alloc,
            .token_dir = token_dir,
            .base_path = base_path,
            .max_connections = max_connections,
        };
    }

    pub fn deinit(self: *Gateway) void {
        self.stop();
    }

    pub fn start(self: *Gateway, options: Options) !void {
        if (self.listener != null) return error.AlreadyRunning;
        self.token_dir = options.token_dir;
        self.cache_dir = options.cache_dir;
        self.base_path = options.base_path;
        self.max_connections = options.max_connections;
        self.argv = options.argv;

        const bind = try normaliseIp(options.ip);
        if (bind.len > self.bind.len) return error.BadIp;
        @memcpy(self.bind[0..bind.len], bind);
        self.bind_len = bind.len;
        const address = try std.Io.net.IpAddress.parse(bind, options.port);
        const listener = try listener_mod.Listener.init(self.io, self.alloc, address, .{
            .ctx = self,
            .onRequest = requestEntry,
            .onUpgrade = upgradeEntry,
        });
        self.listener = listener;
        try self.listener.?.start();
    }

    pub fn stop(self: *Gateway) void {
        self.closing.store(true, .release);
        if (self.listener) |*l| l.stop();
        self.listener = null;

        // listener.stop() joined every connection thread, so nothing can be
        // counting any more: drop the counts and leave an empty mirror behind
        // instead of a file that claims browsers are still attached.
        self.attach_mutex.lock(self.io) catch {};
        for (self.attaches.items) |entry| self.alloc.free(entry.name);
        self.attaches.deinit(self.alloc);
        self.attaches = .empty;
        self.writeLiveLocked();
        self.attach_mutex.unlock(self.io);
    }

    pub fn isRunning(self: *Gateway) bool {
        return self.listener != null;
    }

    pub fn boundPort(self: *Gateway) u16 {
        const l = self.listener orelse return 0;
        return l.port;
    }

    /// The address the listener bound, normalised ("localhost" becomes
    /// 127.0.0.1). Empty until the gateway starts.
    pub fn boundIp(self: *Gateway) []const u8 {
        return self.bind[0..self.bind_len];
    }

    // -----------------------------------------------------------------------
    // HTTP
    // -----------------------------------------------------------------------

    fn requestEntry(ctx: *anyopaque, req: http.Request, raw: []u8, out: []u8) anyerror!usize {
        _ = raw;
        const self: *Gateway = @ptrCast(@alignCast(ctx));
        return self.serveHttp(req, out);
    }

    fn serveHttp(self: *Gateway, req: http.Request, out: []u8) !usize {
        const head_only = req.method == .head;
        if (req.method != .get and req.method != .head) {
            return http.writeResponse(out, 405, "application/json", "{\"ok\":false,\"code\":\"bad_method\"}", head_only);
        }

        const path = self.stripBase(req.path) orelse
            return http.writeResponse(out, 404, "application/json", "{\"ok\":false,\"code\":\"not_found\"}", head_only);

        if (std.mem.eql(u8, path, "/") or std.mem.eql(u8, path, "/index.html")) {
            return self.serveAsset(out, "index.html", head_only);
        }
        if (std.mem.startsWith(u8, path, "/assets/")) {
            return self.serveAsset(out, path[1..], head_only);
        }
        if (std.mem.eql(u8, path, "/health")) {
            return http.writeResponse(out, 200, "application/json", "{\"ok\":true}", head_only);
        }
        if (std.mem.eql(u8, path, "/sessions")) {
            return self.serveSessions(out, head_only);
        }
        if (std.mem.eql(u8, path, "/preflight")) {
            return self.servePreflight(req, out, head_only);
        }
        return http.writeResponse(out, 404, "application/json", "{\"ok\":false,\"code\":\"not_found\"}", head_only);
    }

    fn serveAsset(self: *Gateway, out: []u8, path: []const u8, head_only: bool) !usize {
        _ = self;
        const asset = assets.find(path) orelse
            return http.writeResponse(out, 404, "text/plain", "not found\n", head_only);
        return http.writeResponse(out, 200, asset.content_type, asset.bytes, head_only);
    }

    fn serveSessions(self: *Gateway, out: []u8, head_only: bool) !usize {
        var body: [4096]u8 = undefined;
        var writer = std.Io.Writer.fixed(&body);
        writer.writeAll("{\"sessions\":[") catch
            return http.writeResponse(out, 500, "application/json", "{\"ok\":false}", head_only);
        var first = true;
        var dir = std.Io.Dir.openDirAbsolute(self.io, self.token_dir, .{ .iterate = true }) catch
            return http.writeResponse(out, 200, "application/json", "{\"sessions\":[]}", head_only);
        defer dir.close(self.io);

        var it = dir.iterate();
        while (it.next(self.io) catch null) |entry| {
            const name = sessionNameFromTokenFile(entry.name) orelse continue;
            if (writer.end + name.len + 8 >= body.len) break;
            // A token file is the marker that the session was exposed to the
            // browser; the terminal itself starts when a page attaches.
            if (!first) writer.writeAll(",") catch break;
            first = false;
            writer.print("\"{s}\"", .{name}) catch break;
        }
        writer.writeAll("]}") catch
            return http.writeResponse(out, 500, "application/json", "{\"ok\":false}", head_only);
        return http.writeResponse(out, 200, "application/json", body[0..writer.end], head_only);
    }

    fn servePreflight(self: *Gateway, req: http.Request, out: []u8, head_only: bool) !usize {
        var name_buf: [max_name_len]u8 = undefined;
        const asked = auth.queryParam(req.query, "session", &name_buf);
        if (asked == null or asked.?.len == 0) {
            return http.writeResponse(out, 200, "application/json", "{\"ok\":false,\"code\":\"session_missing\",\"message\":\"No session selected\"}", head_only);
        }
        const session = asked.?;

        var token_buf: [auth.max_token_len]u8 = undefined;
        const provided = auth.queryParam(req.query, "token", &token_buf);
        switch (self.check(session, provided)) {
            .ok => |token| {
                var body: [max_name_len + 64]u8 = undefined;
                const text = std.fmt.bufPrint(
                    &body,
                    "{{\"ok\":true,\"session\":\"{s}\",\"read_only\":{s}}}",
                    .{ session, if (token.read_only) "true" else "false" },
                ) catch "{\"ok\":true}";
                return http.writeResponse(out, 200, "application/json", text, head_only);
            },
            .session_missing => return http.writeResponse(out, 200, "application/json", "{\"ok\":false,\"code\":\"session_missing\",\"message\":\"No session selected\"}", head_only),
            .bad_session => return http.writeResponse(out, 200, "application/json", "{\"ok\":false,\"code\":\"bad_session\",\"message\":\"Invalid session name\"}", head_only),
            .channel_off => return http.writeResponse(out, 200, "application/json", "{\"ok\":false,\"code\":\"channel_off\",\"message\":\"This session has no web channel\"}", head_only),
            .bad_token => return http.writeResponse(out, 200, "application/json", "{\"ok\":false,\"code\":\"bad_token\",\"message\":\"Invalid or expired token\"}", head_only),
            .too_many_connections => return http.writeResponse(out, 200, "application/json", "{\"ok\":false,\"code\":\"too_many_connections\",\"message\":\"Too many web connections\"}", head_only),
            .unavailable => return http.writeResponse(out, 200, "application/json", "{\"ok\":false,\"code\":\"session_not_running\",\"message\":\"The gateway is shutting down\"}", head_only),
        }
    }

    // -----------------------------------------------------------------------
    // Tokens and counts
    // -----------------------------------------------------------------------

    const Check = union(enum) {
        ok: store.Token,
        session_missing,
        bad_session,
        channel_off,
        bad_token,
        too_many_connections,
        unavailable,
    };

    fn check(self: *Gateway, session: []const u8, provided: ?[]const u8) Check {
        if (self.closing.load(.acquire)) return .unavailable;
        if (session.len == 0) return .session_missing;
        if (session.len > max_name_len) return .bad_session;
        if (!store.isValidSessionName(session)) return .bad_session;

        const token = store.readSessionToken(self.io, self.alloc, self.token_dir, session) orelse return .channel_off;
        if (!auth.tokenAccepted(token.slice(), provided)) return .bad_token;
        if (self.max_connections != 0 and self.inflight.load(.acquire) >= self.max_connections) {
            return .too_many_connections;
        }
        return .{ .ok = token };
    }

    /// One more browser on this session.
    fn attach(self: *Gateway, session: []const u8) void {
        self.attach_mutex.lock(self.io) catch {};
        defer self.attach_mutex.unlock(self.io);
        for (self.attaches.items) |*entry| {
            if (std.mem.eql(u8, entry.name, session)) {
                entry.count += 1;
                self.writeLiveLocked();
                return;
            }
        }
        const name = self.alloc.dupe(u8, session) catch return;
        self.attaches.append(self.alloc, .{ .name = name, .count = 1 }) catch {
            self.alloc.free(name);
            return;
        };
        self.writeLiveLocked();
    }

    /// One browser left this session.
    fn detach(self: *Gateway, session: []const u8) void {
        self.attach_mutex.lock(self.io) catch {};
        defer self.attach_mutex.unlock(self.io);
        for (self.attaches.items, 0..) |*entry, index| {
            if (!std.mem.eql(u8, entry.name, session)) continue;
            if (entry.count > 1) {
                entry.count -= 1;
            } else {
                self.alloc.free(entry.name);
                _ = self.attaches.orderedRemove(index);
            }
            break;
        }
        self.writeLiveLocked();
    }

    /// Mirror the counts to <cache>/live-<port>.state so "zaif web --status"
    /// can report attached browsers without talking to the gateway. Best
    /// effort: a cache that cannot be written must not break a session.
    fn writeLiveLocked(self: *Gateway) void {
        const cache = self.cache_dir orelse return;
        const port = self.boundPort();
        if (port == 0) return;
        var view: std.ArrayList(store.LiveSession) = .empty;
        defer view.deinit(self.alloc);
        for (self.attaches.items) |entry| {
            view.append(self.alloc, .{ .name = entry.name, .count = entry.count }) catch return;
        }
        store.writeLiveState(self.io, self.alloc, cache, port, view.items) catch {};
    }

    // -----------------------------------------------------------------------
    // WebSocket terminal
    // -----------------------------------------------------------------------

    fn upgradeEntry(ctx: *anyopaque, req: http.Request, raw: []u8, stream: *std.Io.net.Stream) anyerror!void {
        const self: *Gateway = @ptrCast(@alignCast(ctx));
        return self.serveUpgrade(req, raw, stream);
    }

    fn serveUpgrade(self: *Gateway, req: http.Request, raw: []u8, stream: *std.Io.net.Stream) !void {
        // Origin must match the host the browser talked to.
        const host_header = http.headerValue(raw, req, "Host") orelse "";
        if (!auth.originAllowed(http.headerValue(raw, req, "Origin"), host_header)) {
            return respond(self.io, stream, 403, "{\"ok\":false,\"code\":\"bad_origin\",\"message\":\"Cross origin request refused\"}");
        }

        const path = self.stripBase(req.path) orelse
            return respond(self.io, stream, 404, "{\"ok\":false,\"code\":\"not_found\",\"message\":\"Not found\"}");

        var name_buf: [max_name_len]u8 = undefined;
        const session = sessionFromPath(path, &name_buf) orelse
            return respond(self.io, stream, 404, "{\"ok\":false,\"code\":\"bad_session\",\"message\":\"Invalid session name\"}");

        var token_buf: [auth.max_token_len]u8 = undefined;
        const provided = auth.queryParam(req.query, "token", &token_buf);
        const token = switch (self.check(session, provided)) {
            .ok => |t| t,
            .session_missing, .bad_session => return respond(self.io, stream, 404, "{\"ok\":false,\"code\":\"bad_session\",\"message\":\"Invalid session name\"}"),
            .channel_off => return respond(self.io, stream, 404, "{\"ok\":false,\"code\":\"channel_off\",\"message\":\"This session has no web channel\"}"),
            .bad_token => return respond(self.io, stream, 401, "{\"ok\":false,\"code\":\"bad_token\",\"message\":\"Invalid or expired token\"}"),
            .too_many_connections => return respond(self.io, stream, 429, "{\"ok\":false,\"code\":\"too_many_connections\",\"message\":\"Too many web connections\"}"),
            .unavailable => return respond(self.io, stream, 503, "{\"ok\":false,\"code\":\"session_not_running\",\"message\":\"The gateway is shutting down\"}"),
        };

        const key = http.headerValue(raw, req, "Sec-WebSocket-Key") orelse
            return respond(self.io, stream, 400, "{\"ok\":false,\"code\":\"bad_upgrade\",\"message\":\"Missing Sec-WebSocket-Key\"}");

        _ = self.inflight.fetchAdd(1, .monotonic);
        defer _ = self.inflight.fetchSub(1, .monotonic);
        self.attach(session);
        defer self.detach(session);

        // Answer the handshake here: from now on the connection is a terminal.
        const accept = ws.acceptKey(key);
        var head: [256]u8 = undefined;
        const response = std.fmt.bufPrint(
            &head,
            "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n",
            .{accept[0..]},
        ) catch return respond(self.io, stream, 500, "{\"ok\":false}");
        var wbuf: [512]u8 = undefined;
        var w = stream.writer(self.io, &wbuf);
        w.interface.writeAll(response) catch return;
        w.interface.flush() catch return;

        try self.serveTerminal(req, raw, stream, session, token);
    }

    /// Browser to terminal, and terminal to browser on a thread of its own.
    fn serveTerminal(
        self: *Gateway,
        req: http.Request,
        raw: []u8,
        stream: *std.Io.net.Stream,
        session: []const u8,
        token: store.Token,
    ) !void {
        var writer = try bridge.FrameWriter.init(self.alloc, self.io, stream, bridge.max_ws_payload);
        defer writer.deinit(self.alloc);

        if (token.read_only) {
            try writer.writeFrame(.text, read_only_notice);
        }

        var reader = try bridge.FrameReader.init(self.alloc, self.io, stream, bridge.max_ws_payload);
        defer reader.deinit(self.alloc);
        if (req.header_len <= raw.len) reader.prime(raw[req.header_len..]);

        var term: ?pty_mod.Pty = null;
        var reader_thread: ?std.Thread = null;
        defer {
            // Stopping the child makes the reader thread's read return, which
            // is what lets it close the master descriptor.
            if (term) |t| t.signal();
            if (reader_thread) |t| t.join();
        }

        while (true) {
            const maybe = reader.next() catch break;
            const frame = maybe orelse break;
            switch (frame.opcode) {
                .text, .binary => {
                    // Garbage from the page is dropped instead of killing the
                    // connection: a typo in one key must not cost the terminal.
                    var parsed = protocol.parse(self.alloc, frame.payload) catch continue;
                    defer parsed.deinit();
                    const message = parsed.value;
                    if (token.read_only and protocol.isInput(message)) continue;

                    if (message.attach_client) |att| {
                        const size = att.cli_assets.terminal_window_size.clamped();
                        if (term == null) {
                            const started = self.startTerminal(session, size) orelse {
                                const lines = [_][]const u8{"zaif: cannot start a terminal for this session"};
                                const text = try std.json.Stringify.valueAlloc(
                                    self.alloc,
                                    LogErrorMsg{ .log_error = .{ .lines = &lines } },
                                    .{},
                                );
                                defer self.alloc.free(text);
                                writer.writeFrame(.text, text) catch {};
                                break;
                            };
                            term = started;
                            const args = TerminalArgs{
                                .io = self.io,
                                .alloc = self.alloc,
                                .pty = started,
                                .stream = stream,
                            };
                            reader_thread = std.Thread.spawn(.{}, terminalToBrowser, .{args}) catch {
                                started.signal();
                                started.closeMaster();
                                term = null;
                                break;
                            };
                        } else {
                            term.?.resize(@intCast(size.cols), @intCast(size.rows));
                        }
                    } else if (message.terminal_resize) |resize| {
                        if (term) |t| {
                            const size = resize.new_size.clamped();
                            t.resize(@intCast(size.cols), @intCast(size.rows));
                        }
                    } else if (message.action) |action| {
                        if (term) |t| {
                            if (action.action.write) |write| t.write(write.bytes);
                            if (action.action.paste) |paste| t.write(paste.chars);
                        }
                    } else if (message.key != null) {
                        if (term) |t| {
                            const bytes = protocol.keyBytes(self.alloc, message) catch continue;
                            defer self.alloc.free(bytes);
                            t.write(bytes);
                        }
                    } else if (message.client_exited != null) {
                        break;
                    }
                },
                .close => break,
                else => {},
            }
        }

        // Stop the terminal first so the reader thread's read returns, then
        // join it: the stream must have one writer at a time.
        if (term) |t| t.signal();
        if (reader_thread) |t| t.join();
        term = null;
        reader_thread = null;

        writer.writeFrame(.close, &.{}) catch {};
    }

    /// The command the terminal runs: the configured argv, or this binary
    /// bound to the session name.
    fn startTerminal(self: *Gateway, session: []const u8, size: protocol.Size) ?pty_mod.Pty {
        const cols: u16 = @intCast(size.cols);
        const rows: u16 = @intCast(size.rows);
        if (self.argv.len > 0) {
            return pty_mod.Pty.start(self.alloc, self.argv, cols, rows) catch null;
        }
        var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
        const exe_len = std.process.executablePath(self.io, &exe_buf) catch return null;
        const argv = [_][]const u8{ exe_buf[0..exe_len], "--session", session };
        return pty_mod.Pty.start(self.alloc, &argv, cols, rows) catch null;
    }

    fn stripBase(self: *Gateway, path: []const u8) ?[]const u8 {
        const base = self.base_path;
        if (base.len == 0) return path;
        if (!std.mem.startsWith(u8, path, base)) return null;
        const rest = path[base.len..];
        if (rest.len == 0) return "/";
        if (rest[0] != '/') return null;
        return rest;
    }
};

const TerminalArgs = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    pty: pty_mod.Pty,
    stream: *std.Io.net.Stream,
};

/// Terminal to browser: whatever the program wrote becomes render frames.
/// This thread owns the master descriptor and closes it when the program is
/// gone, then wakes the browser side so the whole connection unwinds.
fn terminalToBrowser(args: TerminalArgs) void {
    var writer = bridge.FrameWriter.init(args.alloc, args.io, args.stream, bridge.max_ws_payload) catch {
        args.pty.closeMaster();
        args.stream.shutdown(args.io, .both) catch {};
        return;
    };
    defer writer.deinit(args.alloc);

    var text = utf8.Stream{};
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = args.pty.read(&buf);
        if (n == 0) break;
        const ready = text.take(args.alloc, buf[0..n]) catch break;
        if (ready.len == 0) {
            args.alloc.free(ready);
            continue;
        }
        const frame = std.json.Stringify.valueAlloc(
            args.alloc,
            RenderMsg{ .render = .{ .content = ready } },
            .{},
        ) catch {
            args.alloc.free(ready);
            break;
        };
        args.alloc.free(ready);
        writer.writeFrame(.text, frame) catch {
            args.alloc.free(frame);
            break;
        };
        args.alloc.free(frame);
    }

    args.pty.closeMaster();
    args.stream.shutdown(args.io, .both) catch {};
}

fn respond(io: std.Io, stream: *std.Io.net.Stream, status: u16, body: []const u8) !void {
    var out: [1024]u8 = undefined;
    const n = http.writeResponse(&out, status, "application/json", body, false) catch return;
    var wbuf: [1024]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    w.interface.writeAll(out[0..n]) catch return;
    w.interface.flush() catch {};
}

fn normaliseIp(ip: []const u8) ![]const u8 {
    if (std.mem.eql(u8, ip, "localhost")) return "127.0.0.1";
    if (ip.len == 0) return error.BadIp;
    return ip;
}

/// "/ws/<session>" -> "<session>", percent decoded.
fn sessionFromPath(path: []const u8, buf: []u8) ?[]const u8 {
    const prefix = "/ws/";
    if (!std.mem.startsWith(u8, path, prefix)) return null;
    const raw = path[prefix.len..];
    if (raw.len == 0) return null;
    const decoded = auth.percentDecode(buf, raw) orelse return null;
    if (decoded.len == 0) return null;
    return decoded;
}

/// "<session>.json" -> "<session>".
pub fn sessionNameFromTokenFile(name: []const u8) ?[]const u8 {
    const suffix = ".json";
    if (name.len <= suffix.len) return null;
    if (!std.mem.endsWith(u8, name, suffix)) return null;
    return name[0 .. name.len - suffix.len];
}

// ===========================================================================
// Tests
// ===========================================================================

fn fetch(io: std.Io, port: u16, request: []const u8, out: []u8) ![]const u8 {
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", port);
    var stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    var wbuf: [1024]u8 = undefined;
    var writer = stream.writer(io, &wbuf);
    try writer.interface.writeAll(request);
    try writer.interface.flush();

    var total: usize = 0;
    while (total < out.len) {
        var iov = [_][]u8{out[total..]};
        const n = stream.read(io, iov[0..]) catch break;
        if (n == 0) break;
        total += n;
    }
    return out[0..total];
}

/// A masked text frame, the way a browser sends one.
fn wsSend(io: std.Io, stream: *std.Io.net.Stream, opcode: u8, payload: []const u8) !void {
    var frame: [1024]u8 = undefined;
    frame[0] = opcode;
    var i: usize = 2;
    if (payload.len < 126) {
        frame[1] = 0x80 | @as(u8, @intCast(payload.len));
    } else {
        frame[1] = 0x80 | 126;
        std.mem.writeInt(u16, frame[2..4], @intCast(payload.len), .big);
        i = 4;
    }
    const mask = [_]u8{ 0x11, 0x22, 0x33, 0x44 };
    @memcpy(frame[i..][0..4], &mask);
    i += 4;
    for (payload, 0..) |b, k| frame[i + k] = b ^ mask[k % 4];
    i += payload.len;

    var wbuf: [1024]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    try w.interface.writeAll(frame[0..i]);
    try w.interface.flush();
}

/// Decode the next frame and copy it into "out"; returns its length, or 0
/// when the connection ended first.
fn wsReadFrame(io: std.Io, stream: *std.Io.net.Stream, out: []u8) !usize {
    var decoder = ws.Decoder{ .max_payload = 4096, .require_mask = false };
    var payload: [4096]u8 = undefined;
    var buf: [8192]u8 = undefined;
    var pending: usize = 0;
    while (pending < buf.len) {
        var iov = [_][]u8{buf[pending..]};
        const n = stream.read(io, iov[0..]) catch return 0;
        if (n == 0) return 0;
        pending += n;
        if (decoder.decode(buf[0..pending], &payload)) |frame| {
            const copy = @min(frame.payload.len, out.len);
            @memcpy(out[0..copy], frame.payload[0..copy]);
            return copy;
        } else |err| switch (err) {
            error.NeedMore => {},
            else => return 0,
        }
    }
    return 0;
}

/// Read frames until one contains "needle" or the connection ends. A negative
/// assertion must be paired with a stream that ends, never with a wait for
/// something that is not coming.
fn wsReadUntil(io: std.Io, stream: *std.Io.net.Stream, needle: []const u8, out: []u8) !usize {
    var decoder = ws.Decoder{ .max_payload = 4096, .require_mask = false };
    var payload: [4096]u8 = undefined;
    var used: usize = 0;
    var buf: [8192]u8 = undefined;
    while (used < out.len) {
        var iov = [_][]u8{buf[0..]};
        const n = stream.read(io, iov[0..]) catch break;
        if (n == 0) break;
        var rest = buf[0..n];
        while (rest.len >= 2) {
            const frame = decoder.decode(rest, &payload) catch break;
            rest = rest[frame.consumed..];
            const copy = @min(frame.payload.len, out.len - used);
            @memcpy(out[used..][0..copy], frame.payload[0..copy]);
            used += copy;
            if (std.mem.indexOf(u8, out[0..used], needle) != null) return used;
        }
    }
    return used;
}

test "zaif web gateway lists sessions and answers preflight" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir);

    const token = try store.loadOrCreateSessionToken(io, alloc, dir, "demo");

    var gateway = Gateway.init(io, alloc, dir, "", 0);
    defer gateway.deinit();
    try gateway.start(.{ .alloc = alloc, .port = 0, .token_dir = dir });
    const port = gateway.boundPort();
    try std.testing.expect(port != 0);

    var body: [16 * 1024]u8 = undefined;
    const sessions = try fetch(io, port, "GET /sessions HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n", &body);
    try std.testing.expect(std.mem.indexOf(u8, sessions, "\"demo\"") != null);

    var request: [1024]u8 = undefined;
    const ok_url = try std.fmt.bufPrint(&request, "GET /preflight?session=demo&token={s} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n", .{token.slice()});
    const ok = try fetch(io, port, ok_url, &body);
    try std.testing.expect(std.mem.indexOf(u8, ok, "\"ok\":true") != null);

    var bad_req: [1024]u8 = undefined;
    const bad_url = try std.fmt.bufPrint(&bad_req, "GET /preflight?session=demo&token=nope HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n", .{});
    const bad = try fetch(io, port, bad_url, &body);
    try std.testing.expect(std.mem.indexOf(u8, bad, "bad_token") != null);

    const missing = try fetch(io, port, "GET /preflight?session=other HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n", &body);
    try std.testing.expect(std.mem.indexOf(u8, missing, "channel_off") != null);

    const page = try fetch(io, port, "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n", &body);
    try std.testing.expect(std.mem.startsWith(u8, page, "HTTP/1.1 200"));
    try std.testing.expect(std.mem.indexOf(u8, page, "text/html") != null);

    gateway.stop();
    try std.testing.expect(!gateway.isRunning());
}

test "zaif web gateway serves a terminal over a websocket" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir);

    const token = try store.loadOrCreateSessionToken(io, alloc, dir, "demo");

    var gateway = Gateway.init(io, alloc, dir, "", 0);
    defer gateway.deinit();
    // A stand-in for zaif: it prints a marker and echoes what it is sent.
    try gateway.start(.{
        .alloc = alloc,
        .port = 0,
        .token_dir = dir,
        .cache_dir = dir,
        .argv = &.{ "/bin/sh", "-c", "printf WEB_PTY_OK; cat" },
    });
    const port = gateway.boundPort();

    const address = try std.Io.net.IpAddress.parse("127.0.0.1", port);
    var stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    var request: [1024]u8 = undefined;
    const key = "dGhlIHNhbXBsZSBub25jZQ==";
    const req = try std.fmt.bufPrint(
        &request,
        "GET /ws/demo?token={s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {s}\r\nSec-WebSocket-Version: 13\r\n\r\n",
        .{ token.slice(), port, key },
    );
    var wbuf: [1024]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    try w.interface.writeAll(req);
    try w.interface.flush();

    var head: [1024]u8 = undefined;
    var got: usize = 0;
    while (std.mem.indexOf(u8, head[0..got], "\r\n\r\n") == null and got < head.len) {
        var iov = [_][]u8{head[got..]};
        const n = stream.read(io, iov[0..]) catch break;
        if (n == 0) break;
        got += n;
    }
    try std.testing.expect(std.mem.startsWith(u8, head[0..got], "HTTP/1.1 101"));

    const attach = "{\"attach_client\":{\"cli_assets\":{\"terminal_window_size\":{\"cols\":80,\"rows\":24}},\"is_web_client\":true}}";
    try wsSend(io, &stream, 0x81, attach);

    // The program's output arrives as render frames.
    var reply: [8192]u8 = undefined;
    const seen = try wsReadUntil(io, &stream, "WEB_PTY_OK", &reply);
    try std.testing.expect(std.mem.indexOf(u8, reply[0..seen], "WEB_PTY_OK") != null);

    // The attach count is mirrored while the browser is connected.
    const live = try store.readLiveState(io, alloc, dir, port);
    defer store.freeLiveState(alloc, live);
    try std.testing.expectEqual(@as(usize, 1), live.len);
    try std.testing.expectEqualStrings("demo", live[0].name);
    try std.testing.expectEqual(@as(u32, 1), live[0].count);

    // What the browser types reaches the program.
    try wsSend(io, &stream, 0x81, "{\"action\":{\"action\":{\"write\":{\"bytes\":\"TYPED_OK\\n\"}}}}");
    const typed = try wsReadUntil(io, &stream, "TYPED_OK", &reply);
    try std.testing.expect(std.mem.indexOf(u8, reply[0..typed], "TYPED_OK") != null);

    try wsSend(io, &stream, 0x88, "");
}

test "zaif web gateway drops input for a read only token" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir);

    var token = try store.loadOrCreateSessionToken(io, alloc, dir, "demo");
    token.read_only = true;
    try store.writeSessionToken(io, alloc, dir, "demo", token);

    var gateway = Gateway.init(io, alloc, dir, "", 0);
    defer gateway.deinit();
    try gateway.start(.{
        .alloc = alloc,
        .port = 0,
        .token_dir = dir,
        .argv = &.{ "/bin/sh", "-c", "printf READY; sleep 1; printf DONE" },
    });
    const port = gateway.boundPort();

    const address = try std.Io.net.IpAddress.parse("127.0.0.1", port);
    var stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    var request: [1024]u8 = undefined;
    const key = "dGhlIHNhbXBsZSBub25jZQ==";
    const req = try std.fmt.bufPrint(
        &request,
        "GET /ws/demo?token={s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {s}\r\nSec-WebSocket-Version: 13\r\n\r\n",
        .{ token.slice(), port, key },
    );
    var wbuf: [1024]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    try w.interface.writeAll(req);
    try w.interface.flush();

    var head: [1024]u8 = undefined;
    var got: usize = 0;
    while (std.mem.indexOf(u8, head[0..got], "\r\n\r\n") == null and got < head.len) {
        var iov = [_][]u8{head[got..]};
        const n = stream.read(io, iov[0..]) catch break;
        if (n == 0) break;
        got += n;
    }
    try std.testing.expect(std.mem.startsWith(u8, head[0..got], "HTTP/1.1 101"));

    // The notice is the first frame, before anything is attached.
    var reply: [8192]u8 = undefined;
    const notice = try wsReadFrame(io, &stream, &reply);
    try std.testing.expect(std.mem.indexOf(u8, reply[0..notice], read_only_notice) != null);

    try wsSend(io, &stream, 0x81, "{\"attach_client\":{\"cli_assets\":{\"terminal_window_size\":{\"cols\":80,\"rows\":24}}}}");
    const seen = try wsReadUntil(io, &stream, "READY", &reply);
    try std.testing.expect(std.mem.indexOf(u8, reply[0..seen], "READY") != null);

    // Input is dropped before it reaches the terminal, so it is neither run
    // nor echoed. A resize still applies. The program then exits, which ends
    // the stream and bounds the assertion.
    try wsSend(io, &stream, 0x81, "{\"action\":{\"action\":{\"write\":{\"bytes\":\"NOPE\\n\"}}}}");
    try wsSend(io, &stream, 0x81, "{\"terminal_resize\":{\"new_size\":{\"cols\":90,\"rows\":30}}}");
    const after = try wsReadUntil(io, &stream, "DONE", &reply);
    try std.testing.expect(std.mem.indexOf(u8, reply[0..after], "DONE") != null);
    try std.testing.expect(std.mem.indexOf(u8, reply[0..after], "NOPE") == null);
}
