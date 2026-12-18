//! The MCP bridge: stdio Model Context Protocol servers behind the one bash
//! tool. A server is spawned for a request, spoken to in newline-delimited
//! JSON-RPC 2.0 (initialize -> notifications/initialized -> tools/list or
//! tools/call), and killed when it stops answering.
//!
//! The prompt gets a bounded note naming the configured servers and their
//! tools; `zaif mcp list` and `zaif mcp call` are the CLI. Nothing here is a
//! second tool for the model: it runs one of those commands through bash.

const std = @import("std");
const Io = std.Io;
const config = @import("config.zig");
const session_mod = @import("session.zig");

pub const protocol_version = "2025-06-18";
const client_name = "zaif";
const client_version = std.mem.trim(u8, @embedFile("VERSION"), " \r\n");

/// A server message larger than this is treated as a broken server.
pub const max_message_bytes: usize = 4 << 20;
/// Tools fetched from one server; beyond this the list is cut.
pub const max_tools: usize = 512;
/// Paginated `tools/list` calls one server may take.
pub const max_pages: usize = 32;
/// How much MCP the prompt note names. Every listed name is paid for on
/// every request, so the note is capped in servers, tools and characters.
pub const max_prompt_servers: usize = 8;
pub const max_prompt_tools: usize = 12;
pub const max_prompt_chars: usize = 1200;
pub const max_tool_name_chars: usize = 48;

pub const Tool = struct {
    name: []const u8,
    description: []const u8 = "",
    input_schema: std.json.Value = .null,
};

pub const CallResult = struct {
    text: []const u8,
    is_error: bool,
};

pub const RpcError = struct {
    code: i64 = 0,
    message: []const u8 = "",
};

/// One message from the server, seen from the point of view of a request
/// waiting for `want_id`: its result, its JSON-RPC error, or something to
/// skip (a notification, a server request, or another id).
pub const Reply = union(enum) {
    result: std.json.Value,
    rpc_error: RpcError,
    other,
};

pub const ErrorInfo = struct {
    timeout_s: u32 = 0,
};

fn nowMs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divFloor(@as(i64, @intCast(ts.nsec)), std.time.ns_per_ms);
}

/// A plain-language label for an error without a Client detail.
pub fn errorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.Timeout => "timed out waiting for the MCP server",
        error.ServerClosed => "the MCP server closed its stdout before replying",
        error.InvalidResponse => "the MCP server sent an invalid response",
        error.MessageTooLong => "the MCP server message is too large",
        error.CommandNotFound => "command not found on PATH",
        error.RpcError => "the MCP server returned a JSON-RPC error",
        else => @errorName(err),
    };
}

/// One JSON-RPC request as one newline-terminated line.
pub fn requestLine(alloc: std.mem.Allocator, id: u32, method: []const u8, params: ?std.json.Value) ![]u8 {
    var om: std.json.ObjectMap = .{};
    try om.put(alloc, "jsonrpc", .{ .string = "2.0" });
    try om.put(alloc, "id", .{ .integer = @intCast(id) });
    try om.put(alloc, "method", .{ .string = method });
    if (params) |p| try om.put(alloc, "params", p);
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    try std.json.Stringify.value(std.json.Value{ .object = om }, .{ .whitespace = .minified }, &aw.writer);
    try aw.writer.writeByte('\n');
    return try aw.toOwnedSlice();
}

/// One JSON-RPC notification as one newline-terminated line (no id, no reply).
pub fn notificationLine(alloc: std.mem.Allocator, method: []const u8) ![]u8 {
    var om: std.json.ObjectMap = .{};
    try om.put(alloc, "jsonrpc", .{ .string = "2.0" });
    try om.put(alloc, "method", .{ .string = method });
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    try std.json.Stringify.value(std.json.Value{ .object = om }, .{ .whitespace = .minified }, &aw.writer);
    try aw.writer.writeByte('\n');
    return try aw.toOwnedSlice();
}

/// Interpret one newline-free JSON-RPC message for the request `want_id`.
/// Notifications and responses to other ids are `.other`; a message answering
/// this request must carry either `result` or an `error` object.
pub fn parseReply(alloc: std.mem.Allocator, line: []const u8, want_id: u32) !Reply {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, alloc, line, .{}) catch return error.InvalidResponse;
    if (parsed != .object) return error.InvalidResponse;
    const obj = parsed.object;
    // A `method` makes it a notification or a server request, not an answer.
    if (obj.get("method") != null) return .other;
    const id = obj.get("id") orelse return .other;
    if (id != .integer or id.integer < 0 or id.integer != @as(i64, want_id)) return .other;
    if (obj.get("error")) |ev| {
        if (ev != .object) return error.InvalidResponse;
        var message: []const u8 = "";
        if (ev.object.get("message")) |mv| {
            if (mv == .string) message = mv.string;
        }
        var code: i64 = 0;
        if (ev.object.get("code")) |cv| {
            if (cv == .integer) code = cv.integer;
        }
        return .{ .rpc_error = .{ .code = code, .message = message } };
    }
    if (obj.get("result")) |result| return .{ .result = result };
    return error.InvalidResponse;
}

/// The tools in a `tools/list` result.
pub fn parseTools(alloc: std.mem.Allocator, result: std.json.Value) ![]Tool {
    if (result != .object) return error.InvalidResponse;
    const tools_value = result.object.get("tools") orelse return error.InvalidResponse;
    if (tools_value != .array) return error.InvalidResponse;
    var list: std.ArrayListUnmanaged(Tool) = .empty;
    for (tools_value.array.items) |item| {
        if (item != .object) return error.InvalidResponse;
        const name_value = item.object.get("name") orelse return error.InvalidResponse;
        if (name_value != .string or name_value.string.len == 0) return error.InvalidResponse;
        var description: []const u8 = "";
        if (item.object.get("description")) |dv| {
            if (dv == .string) description = dv.string;
        }
        const schema: std.json.Value = item.object.get("inputSchema") orelse .null;
        try list.append(alloc, .{ .name = name_value.string, .description = description, .input_schema = schema });
    }
    return try list.toOwnedSlice(alloc);
}

/// The `nextCursor` of a `tools/list` result, when there is another page.
pub fn nextCursor(result: std.json.Value) ?[]const u8 {
    if (result != .object) return null;
    const c = result.object.get("nextCursor") orelse return null;
    if (c != .string or c.string.len == 0 or c.string.len > 4096) return null;
    return c.string;
}

/// A `tools/call` result: its text content blocks joined by newlines, and the
/// `isError` flag. Non-text content is ignored; a malformed shape is an error.
pub fn parseCallOutcome(alloc: std.mem.Allocator, result: std.json.Value) !CallResult {
    if (result != .object) return error.InvalidResponse;
    const obj = result.object;
    var is_error = false;
    if (obj.get("isError")) |ev| {
        if (ev != .bool) return error.InvalidResponse;
        is_error = ev.bool;
    }
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    if (obj.get("content")) |content| {
        if (content != .array) return error.InvalidResponse;
        var first = true;
        for (content.array.items) |item| {
            if (item != .object) return error.InvalidResponse;
            const kind = item.object.get("type") orelse return error.InvalidResponse;
            if (kind != .string) return error.InvalidResponse;
            if (!std.mem.eql(u8, kind.string, "text")) continue;
            const text = item.object.get("text") orelse return error.InvalidResponse;
            if (text != .string) return error.InvalidResponse;
            if (!first) try aw.writer.writeByte('\n');
            try aw.writer.writeAll(text.string);
            first = false;
        }
    }
    return .{ .text = try aw.toOwnedSlice(), .is_error = is_error };
}

/// Environment for one MCP server: zaif's environment with the same
/// secret-looking-name filter the bash tool uses, then the server's own
/// explicit `env` entries on top (those always win).
fn buildEnv(alloc: std.mem.Allocator, server: config.McpServer, allow: []const []const u8) !std.process.Environ.Map {
    var map: std.process.Environ.Map = .init(alloc);
    errdefer map.deinit();
    var i: usize = 0;
    while (std.c.environ[i]) |entry| : (i += 1) {
        const kv = std.mem.span(entry);
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        const name = kv[0..eq];
        if (config.isSecretEnvName(name) and !listedIn(name, allow)) continue;
        try map.put(name, kv[eq + 1 ..]);
    }
    for (server.env) |entry| {
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
        if (eq == 0) continue;
        try map.put(entry[0..eq], entry[eq + 1 ..]);
    }
    return map;
}

fn listedIn(name: []const u8, allow: []const []const u8) bool {
    for (allow) |item| {
        if (std.mem.eql(u8, item, name)) return true;
    }
    return false;
}

/// Resolve a bare command against the same PATH the child will see. A name
/// with a slash is used as given.
fn resolveExecutable(alloc: std.mem.Allocator, io: Io, name: []const u8, environ: *const std.process.Environ.Map) !?[]u8 {
    if (std.mem.indexOfScalar(u8, name, '/') != null) return null;
    const path = environ.get("PATH") orelse "/usr/bin:/bin:/usr/sbin:/sbin";
    var it = std.mem.tokenizeScalar(u8, path, ':');
    while (it.next()) |dir_p| {
        const cand = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir_p, name });
        Io.Dir.accessAbsolute(io, cand, .{}) catch {
            alloc.free(cand);
            continue;
        };
        return cand;
    }
    return error.CommandNotFound;
}

/// A live stdio MCP server connection. The allocator must outlive the
/// client: parsed results and diagnostics are allocated from it.
pub const Client = struct {
    alloc: std.mem.Allocator,
    io: Io,
    child: std.process.Child,
    timeout_ms: u32,
    next_id: u32 = 0,
    pending: std.ArrayListUnmanaged(u8) = .empty,
    /// A human-readable reason for the last error, when there is one.
    detail: []const u8 = "",

    /// Spawn the server's command with its stdin and stdout as pipes. The
    /// handshake is a separate step (`initialize`).
    pub fn spawn(alloc: std.mem.Allocator, io: Io, server: config.McpServer, cfg: config.Config) !Client {
        var environ = try buildEnv(alloc, server, cfg.bash_env_allow);
        defer environ.deinit();
        const resolved = try resolveExecutable(alloc, io, server.command, &environ);
        defer if (resolved) |p| alloc.free(p);
        const exe = resolved orelse server.command;

        const argv = try alloc.alloc([]const u8, server.args.len + 1);
        defer alloc.free(argv);
        argv[0] = exe;
        @memcpy(argv[1..], server.args);

        const child = try std.process.spawn(io, .{
            .argv = argv,
            .environ_map = &environ,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
            .cwd = .inherit,
            .pgid = 0,
        });
        return .{
            .alloc = alloc,
            .io = io,
            .child = child,
            .timeout_ms = cfg.mcp_timeout_s * 1000,
        };
    }

    fn setDetail(self: *Client, comptime fmt: []const u8, args: anytype) void {
        self.detail = std.fmt.allocPrint(self.alloc, fmt, args) catch "";
    }

    /// The last error's detail if there is one, else a generic label.
    pub fn reason(self: *const Client, err: anyerror) []const u8 {
        if (self.detail.len > 0) return self.detail;
        return errorMessage(err);
    }

    fn sendLine(self: *Client, line: []const u8) !void {
        const stdin = self.child.stdin orelse {
            self.setDetail("the MCP server is no longer running", .{});
            return error.ServerClosed;
        };
        stdin.writeStreamingAll(self.io, line) catch |err| {
            self.setDetail("cannot write to the MCP server: {s}", .{@errorName(err)});
            return error.ServerClosed;
        };
    }

    /// Read one newline-terminated line, waiting at most until `deadline_ms`.
    /// A server that goes silent is abandoned by the caller; this returns
    /// error.Timeout instead of blocking.
    fn readLine(self: *Client, deadline_ms: i64) ![]const u8 {
        while (true) {
            if (std.mem.indexOfScalar(u8, self.pending.items, '\n')) |nl| {
                var line = self.pending.items[0..nl];
                if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
                const copy = try self.alloc.dupe(u8, line);
                const rest = self.pending.items[nl + 1 ..];
                std.mem.copyForwards(u8, self.pending.items[0..rest.len], rest);
                self.pending.shrinkRetainingCapacity(rest.len);
                return copy;
            }
            const now = nowMs();
            if (now >= deadline_ms) {
                self.setDetail("timed out after {d}s waiting for the MCP server", .{(self.timeout_ms + 999) / 1000});
                return error.Timeout;
            }
            const wait_ms: i32 = @intCast(@min(deadline_ms - now, 1000));
            var fds = [_]std.posix.pollfd{.{ .fd = self.child.stdout.?.handle, .events = std.posix.POLL.IN, .revents = 0 }};
            const ready = std.posix.poll(&fds, wait_ms) catch |err| {
                self.setDetail("cannot poll the MCP server: {s}", .{@errorName(err)});
                return error.Io;
            };
            if (ready == 0) continue;
            var buf: [16 * 1024]u8 = undefined;
            const n = self.child.stdout.?.readStreaming(self.io, &.{&buf}) catch |err| switch (err) {
                error.EndOfStream => {
                    self.setDetail("the MCP server closed its stdout before replying", .{});
                    return error.ServerClosed;
                },
                error.WouldBlock => continue,
                else => {
                    self.setDetail("cannot read from the MCP server: {s}", .{@errorName(err)});
                    return error.Io;
                },
            };
            if (n == 0) continue;
            try self.pending.appendSlice(self.alloc, buf[0..n]);
            if (self.pending.items.len > max_message_bytes) {
                self.setDetail("the MCP server message is larger than {d} bytes", .{max_message_bytes});
                return error.MessageTooLong;
            }
        }
    }

    fn request(self: *Client, method: []const u8, params: ?std.json.Value) !std.json.Value {
        self.next_id += 1;
        const id = self.next_id;
        const line = try requestLine(self.alloc, id, method, params);
        try self.sendLine(line);
        const deadline = nowMs() + @as(i64, self.timeout_ms);
        while (true) {
            const reply_line = try self.readLine(deadline);
            const reply = parseReply(self.alloc, reply_line, id) catch |err| {
                self.setDetail("invalid JSON-RPC response from the MCP server", .{});
                return err;
            };
            switch (reply) {
                .result => |value| return value,
                .rpc_error => |e| {
                    self.setDetail("MCP error {d}: {s}", .{ e.code, e.message });
                    return error.RpcError;
                },
                .other => continue,
            }
        }
    }

    /// `initialize` -> `notifications/initialized`, per the MCP stdio
    /// transport. The advertised protocolVersion is the revision this client
    /// was written against; the server answers with the one it speaks.
    pub fn initialize(self: *Client) !void {
        var params: std.json.ObjectMap = .{};
        try params.put(self.alloc, "protocolVersion", .{ .string = protocol_version });
        try params.put(self.alloc, "capabilities", .{ .object = .{} });
        var info: std.json.ObjectMap = .{};
        try info.put(self.alloc, "name", .{ .string = client_name });
        try info.put(self.alloc, "version", .{ .string = client_version });
        try params.put(self.alloc, "clientInfo", .{ .object = info });
        _ = try self.request("initialize", .{ .object = params });
        try self.sendLine(try notificationLine(self.alloc, "notifications/initialized"));
    }

    /// Every tool the server lists, following `nextCursor` pages up to the
    /// cap. A malformed result is an error, not an empty list.
    pub fn listTools(self: *Client) ![]Tool {
        var all: std.ArrayListUnmanaged(Tool) = .empty;
        var pages: usize = 0;
        var cursor: ?[]const u8 = null;
        while (pages < max_pages) : (pages += 1) {
            var params: std.json.ObjectMap = .{};
            if (cursor) |c| try params.put(self.alloc, "cursor", .{ .string = c });
            const result = try self.request("tools/list", .{ .object = params });
            const batch = parseTools(self.alloc, result) catch |err| {
                self.setDetail("the tools/list result from the MCP server is malformed", .{});
                return err;
            };
            const room = max_tools - all.items.len;
            if (room == 0) break;
            try all.appendSlice(self.alloc, batch[0..@min(batch.len, room)]);
            if (batch.len > room) break;
            cursor = nextCursor(result) orelse break;
        }
        return try all.toOwnedSlice(self.alloc);
    }

    /// `tools/call` with a JSON object of arguments. The caller passes the
    /// parsed `--args` value; its strings must live as long as `self.alloc`.
    pub fn callTool(self: *Client, tool: []const u8, arguments: std.json.Value) !CallResult {
        var params: std.json.ObjectMap = .{};
        try params.put(self.alloc, "name", .{ .string = tool });
        try params.put(self.alloc, "arguments", arguments);
        const result = try self.request("tools/call", .{ .object = params });
        return parseCallOutcome(self.alloc, result) catch |err| {
            self.setDetail("the tools/call result from the MCP server is malformed", .{});
            return err;
        };
    }

    /// Close stdin, then kill the server's process group and reap it. Safe to
    /// call after an error and after `wait` already reaped the child.
    pub fn close(self: *Client) void {
        if (self.child.stdin) |stdin| {
            stdin.close(self.io);
            self.child.stdin = null;
        }
        if (self.child.id) |pid| {
            // The child is its own process-group leader (`.pgid = 0`), so a
            // helper it spawned goes down with it. If it left its group, the
            // pid kill is the fallback that still ends a silent server.
            std.posix.kill(-pid, .KILL) catch {};
            std.posix.kill(pid, .KILL) catch {};
            _ = self.child.wait(self.io) catch {};
        }
        if (self.child.stdin) |f| {
            f.close(self.io);
            self.child.stdin = null;
        }
        if (self.child.stdout) |f| {
            f.close(self.io);
            self.child.stdout = null;
        }
        self.pending.deinit(self.alloc);
        self.pending = .empty;
    }
};

/// A server as the prompt note sees it: its name and tool names, or why it
/// could not be reached.
pub const PromptServer = struct {
    name: []const u8,
    tools: []const []const u8 = &.{},
    ok: bool = true,
};

const prompt_hint = ". Call: zaif mcp call SERVER TOOL --args '<JSON>' (zaif mcp list shows descriptions and inputSchema).\n";

fn appendSafe(w: *std.Io.Writer, text: []const u8, max: usize) !void {
    var n: usize = 0;
    for (text) |c| {
        if (n >= max) break;
        if (c < 0x20 or c == 0x7f) try w.writeByte('?') else try w.writeByte(c);
        n += 1;
    }
}

/// The MCP paragraph of the system prompt, or an empty string for no
/// servers. Pure: the cap and the shape are tested without a server.
pub fn renderPromptNote(alloc: std.mem.Allocator, servers: []const PromptServer) ![]const u8 {
    if (servers.len == 0) return alloc.dupe(u8, "");

    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("MCP servers: ");

    const budget = max_prompt_chars - prompt_hint.len - 32;
    const shown = @min(servers.len, max_prompt_servers);
    var listed: usize = 0;
    var i: usize = 0;
    while (i < shown) : (i += 1) {
        const server = servers[i];
        var pw: std.Io.Writer.Allocating = .init(alloc);
        errdefer pw.deinit();
        try appendSafe(&pw.writer, server.name, 64);
        if (!server.ok) {
            try pw.writer.writeAll(" (unavailable)");
        } else if (server.tools.len == 0) {
            try pw.writer.writeAll(" (no tools)");
        } else {
            try pw.writer.writeAll(" (");
            const ts = @min(server.tools.len, max_prompt_tools);
            for (server.tools[0..ts], 0..) |tool, k| {
                if (k > 0) try pw.writer.writeAll(", ");
                try appendSafe(&pw.writer, tool, max_tool_name_chars);
            }
            if (server.tools.len > ts) try pw.writer.print(", +{d} more", .{server.tools.len - ts});
            try pw.writer.writeByte(')');
        }
        const piece = pw.written();
        const sep: usize = if (listed > 0) 2 else 0;
        if (aw.written().len + sep + piece.len > budget) {
            pw.deinit();
            break;
        }
        if (listed > 0) try w.writeAll(", ");
        try w.writeAll(piece);
        listed += 1;
        pw.deinit();
    }
    const remaining = servers.len - i;
    if (remaining > 0) try w.print(", +{d} more", .{remaining});
    try w.writeAll(prompt_hint);
    return try aw.toOwnedSlice();
}

/// The bounded prompt note: connect to each configured server, list its
/// tools, and name them. A server that cannot be reached is named as
/// unavailable (and the reason goes to stderr); it never fails the run.
pub fn promptNote(alloc: std.mem.Allocator, io: Io, cfg: config.Config) ![]const u8 {
    if (cfg.mcp_servers.len == 0) return alloc.dupe(u8, "");
    const shown = @min(cfg.mcp_servers.len, max_prompt_servers);
    const entries = try alloc.alloc(PromptServer, shown);
    for (cfg.mcp_servers[0..shown], 0..) |server, i| {
        entries[i] = .{ .name = server.name, .ok = false };
        var client = Client.spawn(alloc, io, server, cfg) catch |err| {
            std.debug.print("[harness] MCP server \"{s}\": {s}\n", .{ server.name, errorMessage(err) });
            continue;
        };
        defer client.close();
        client.initialize() catch |err| {
            std.debug.print("[harness] MCP server \"{s}\": {s}\n", .{ server.name, client.reason(err) });
            continue;
        };
        const tools = client.listTools() catch |err| {
            std.debug.print("[harness] MCP server \"{s}\": {s}\n", .{ server.name, client.reason(err) });
            continue;
        };
        const names = try alloc.alloc([]const u8, tools.len);
        for (tools, 0..) |tool, k| names[k] = tool.name;
        entries[i] = .{ .name = server.name, .tools = names, .ok = true };
    }
    return renderPromptNote(alloc, entries);
}

pub const Options = struct {
    action: ?[]const u8 = null,
    server: ?[]const u8 = null,
    tool: ?[]const u8 = null,
    args_json: ?[]const u8 = null,
    session: []const u8 = "default",
    json: bool = false,
};

fn printUsage() void {
    std.debug.print("usage: zaif mcp list [--json] [--session NAME]\n", .{});
    std.debug.print("       zaif mcp call SERVER TOOL [--args JSON] [--session NAME]\n", .{});
}

fn stdoutWrite(text: []const u8) void {
    const Cw = struct {
        extern "c" fn write(fd: i32, buf: [*]const u8, count: usize) isize;
    };
    var written: usize = 0;
    while (written < text.len) {
        const n = Cw.write(1, text.ptr + written, text.len - written);
        if (n <= 0) return;
        written += @intCast(n);
    }
}

const ServerReport = struct {
    name: []const u8,
    tools: []const Tool = &.{},
    err: ?[]const u8 = null,
};

fn describeOneLine(alloc: std.mem.Allocator, text: []const u8, max: usize) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    var n: usize = 0;
    for (text) |c| {
        if (n >= max) break;
        const ch: u8 = if (c == '\n' or c == '\r' or c == '\t') ' ' else c;
        try aw.writer.writeByte(if (ch < 0x20 or ch == 0x7f) '?' else ch);
        n += 1;
    }
    return try aw.toOwnedSlice();
}

fn listServers(alloc: std.mem.Allocator, io: Io, cfg: config.Config, json: bool) !u8 {
    var reports: std.ArrayListUnmanaged(ServerReport) = .empty;
    var failed = false;
    for (cfg.mcp_servers) |server| {
        var rep: ServerReport = .{ .name = server.name };
        var client = Client.spawn(alloc, io, server, cfg) catch |err| {
            rep.err = try std.fmt.allocPrint(alloc, "{s}", .{errorMessage(err)});
            failed = true;
            try reports.append(alloc, rep);
            continue;
        };
        defer client.close();
        client.initialize() catch |err| {
            rep.err = try alloc.dupe(u8, client.reason(err));
            failed = true;
            try reports.append(alloc, rep);
            continue;
        };
        const tools = client.listTools() catch |err| {
            rep.err = try alloc.dupe(u8, client.reason(err));
            failed = true;
            try reports.append(alloc, rep);
            continue;
        };
        rep.tools = tools;
        try reports.append(alloc, rep);
    }

    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    if (json) {
        var arr = std.json.Array.init(alloc);
        for (reports.items) |rep| {
            var om: std.json.ObjectMap = .{};
            try om.put(alloc, "name", .{ .string = rep.name });
            if (rep.err) |msg| {
                try om.put(alloc, "error", .{ .string = msg });
            } else {
                var ta = std.json.Array.init(alloc);
                for (rep.tools) |tool| {
                    var to: std.json.ObjectMap = .{};
                    try to.put(alloc, "name", .{ .string = tool.name });
                    try to.put(alloc, "description", .{ .string = tool.description });
                    try to.put(alloc, "inputSchema", tool.input_schema);
                    try ta.append(.{ .object = to });
                }
                try om.put(alloc, "tools", .{ .array = ta });
            }
            try arr.append(.{ .object = om });
        }
        var root: std.json.ObjectMap = .{};
        try root.put(alloc, "servers", .{ .array = arr });
        try std.json.Stringify.value(std.json.Value{ .object = root }, .{ .whitespace = .indent_2 }, &aw.writer);
        try aw.writer.writeByte('\n');
    } else if (reports.items.len == 0) {
        try aw.writer.writeAll("no MCP servers configured (mcp_servers in config.json)\n");
    } else {
        for (reports.items) |rep| {
            if (rep.err) |msg| {
                try aw.writer.print("{s}: unavailable ({s})\n", .{ rep.name, msg });
                continue;
            }
            try aw.writer.print("{s}: {d} tool(s)\n", .{ rep.name, rep.tools.len });
            for (rep.tools) |tool| {
                const one = try describeOneLine(alloc, tool.description, 120);
                if (one.len > 0) {
                    try aw.writer.print("  {s}  {s}\n", .{ tool.name, one });
                } else {
                    try aw.writer.print("  {s}\n", .{tool.name});
                }
            }
        }
    }
    stdoutWrite(aw.written());
    for (reports.items) |rep| {
        if (rep.err) |msg| std.debug.print("zaif mcp: server \"{s}\": {s}\n", .{ rep.name, msg });
    }
    return if (failed) 1 else 0;
}

fn findServer(cfg: config.Config, name: []const u8) ?config.McpServer {
    for (cfg.mcp_servers) |server| {
        if (std.mem.eql(u8, server.name, name)) return server;
    }
    return null;
}

fn callServer(alloc: std.mem.Allocator, io: Io, cfg: config.Config, opts: Options) !u8 {
    const server_name = opts.server orelse {
        std.debug.print("zaif mcp: call needs a SERVER and a TOOL\n", .{});
        printUsage();
        return 2;
    };
    const tool_name = opts.tool orelse {
        std.debug.print("zaif mcp: call needs a TOOL name\n", .{});
        printUsage();
        return 2;
    };
    const server = findServer(cfg, server_name) orelse {
        std.debug.print("zaif mcp: no MCP server named \"{s}\" in the config\n", .{server_name});
        return 1;
    };

    var arguments: std.json.Value = .{ .object = .{} };
    if (opts.args_json) |raw| {
        arguments = std.json.parseFromSliceLeaky(std.json.Value, alloc, raw, .{}) catch {
            std.debug.print("zaif mcp: --args is not valid JSON\n", .{});
            return 2;
        };
        if (arguments != .object) {
            std.debug.print("zaif mcp: --args must be a JSON object\n", .{});
            return 2;
        }
    }

    var client = Client.spawn(alloc, io, server, cfg) catch |err| {
        std.debug.print("zaif mcp: server \"{s}\": {s}\n", .{ server_name, errorMessage(err) });
        return 1;
    };
    defer client.close();
    client.initialize() catch |err| {
        std.debug.print("zaif mcp: server \"{s}\": {s}\n", .{ server_name, client.reason(err) });
        return 1;
    };
    const outcome = client.callTool(tool_name, arguments) catch |err| {
        std.debug.print("zaif mcp: server \"{s}\": {s}\n", .{ server_name, client.reason(err) });
        return 1;
    };
    if (outcome.text.len > 0) {
        stdoutWrite(outcome.text);
        if (outcome.text[outcome.text.len - 1] != '\n') stdoutWrite("\n");
    }
    if (outcome.is_error) {
        std.debug.print("zaif mcp: tool \"{s}\" reported an error (isError)\n", .{tool_name});
        return 1;
    }
    return 0;
}

/// `zaif mcp list [--json] [--session NAME]` / `zaif mcp call SERVER TOOL
/// [--args JSON]`: read the session config like a run would (no session lock,
/// no model call) and speak to the configured stdio servers.
pub fn run(alloc: std.mem.Allocator, io: Io, opts: Options) !u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    if (!session_mod.validSessionName(opts.session)) {
        std.debug.print("zaif mcp: invalid session name \"{s}\"\n", .{opts.session});
        return 2;
    }
    const paths = try session_mod.resolvePaths(a, opts.session);
    const cfg = try config.loadSessionConfig(a, paths.base, paths.config, io);

    const action = opts.action orelse {
        printUsage();
        return 2;
    };
    if (std.mem.eql(u8, action, "list")) return listServers(a, io, cfg, opts.json);
    if (std.mem.eql(u8, action, "call")) return callServer(a, io, cfg, opts);
    std.debug.print("zaif mcp: unknown action \"{s}\"\n", .{action});
    printUsage();
    return 2;
}

// ===========================================================================
// Tests
// ===========================================================================

test "an MCP request is one newline-terminated JSON-RPC object with an id" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const line = try requestLine(a, 7, "tools/list", null);
    try std.testing.expect(std.mem.endsWith(u8, line, "\n"));
    try std.testing.expectEqual(@as(?usize, line.len - 1), std.mem.indexOfScalar(u8, line, '\n'));
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{});
    try std.testing.expectEqualStrings("2.0", v.object.get("jsonrpc").?.string);
    try std.testing.expectEqual(@as(i64, 7), v.object.get("id").?.integer);
    try std.testing.expectEqualStrings("tools/list", v.object.get("method").?.string);
    try std.testing.expect(v.object.get("params") == null);

    // params travel when given, and the notification carries no id.
    var p: std.json.ObjectMap = .{};
    try p.put(a, "name", .{ .string = "echo" });
    const with_params = try requestLine(a, 8, "tools/call", .{ .object = p });
    const pv = try std.json.parseFromSliceLeaky(std.json.Value, a, with_params, .{});
    try std.testing.expectEqualStrings("echo", pv.object.get("params").?.object.get("name").?.string);
    const note = try notificationLine(a, "notifications/initialized");
    const nv = try std.json.parseFromSliceLeaky(std.json.Value, a, note, .{});
    try std.testing.expect(nv.object.get("id") == null);
    try std.testing.expectEqualStrings("notifications/initialized", nv.object.get("method").?.string);
}

test "canned JSON-RPC answers are matched by id; notifications are skipped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const ok_line = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[]}}";
    const ok = try parseReply(a, ok_line, 2);
    try std.testing.expect(ok == .result);
    try std.testing.expect(ok.result.object.get("tools") != null);

    const note = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"level\":\"info\"}}";
    try std.testing.expect((try parseReply(a, note, 2)) == .other);

    const wrong_id = "{\"jsonrpc\":\"2.0\",\"id\":9,\"result\":{}}";
    try std.testing.expect((try parseReply(a, wrong_id, 2)) == .other);

    const err_line = "{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":-32601,\"message\":\"Method not found\"}}";
    const err = try parseReply(a, err_line, 3);
    try std.testing.expect(err == .rpc_error);
    try std.testing.expectEqual(@as(i64, -32601), err.rpc_error.code);
    try std.testing.expectEqualStrings("Method not found", err.rpc_error.message);

    try std.testing.expectError(error.InvalidResponse, parseReply(a, "not json", 2));
    try std.testing.expectError(error.InvalidResponse, parseReply(a, "{\"jsonrpc\":\"2.0\",\"id\":2}", 2));
}

test "a canned tools/list result becomes tools with descriptions and schema" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const line =
        \\{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"read_file","description":"Read a file","inputSchema":{"type":"object","properties":{"path":{"type":"string"}}}},{"name":"list_dir"}],"nextCursor":"page2"}}
    ;
    const reply = try parseReply(a, line, 2);
    try std.testing.expect(reply == .result);
    const tools = try parseTools(a, reply.result);
    try std.testing.expectEqual(@as(usize, 2), tools.len);
    try std.testing.expectEqualStrings("read_file", tools[0].name);
    try std.testing.expectEqualStrings("Read a file", tools[0].description);
    try std.testing.expectEqualStrings("object", tools[0].input_schema.object.get("type").?.string);
    try std.testing.expectEqualStrings("list_dir", tools[1].name);
    try std.testing.expectEqualStrings("", tools[1].description);
    try std.testing.expectEqualStrings("page2", nextCursor(reply.result).?);

    const bad = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"tools\":[{\"description\":\"no name\"}]}", .{});
    try std.testing.expectError(error.InvalidResponse, parseTools(a, bad));
}

test "a canned tools/call result joins text blocks and keeps isError" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const result = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"content":[{"type":"text","text":"hello"},{"type":"image","data":"x","mimeType":"image/png"},{"type":"text","text":"world"}],"isError":false}
    , .{});
    const outcome = try parseCallOutcome(a, result);
    try std.testing.expectEqualStrings("hello\nworld", outcome.text);
    try std.testing.expect(!outcome.is_error);

    const failed = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"content":[{"type":"text","text":"boom"}],"isError":true}
    , .{});
    const boom = try parseCallOutcome(a, failed);
    try std.testing.expectEqualStrings("boom", boom.text);
    try std.testing.expect(boom.is_error);

    const bad = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"content\":\"text\"}", .{});
    try std.testing.expectError(error.InvalidResponse, parseCallOutcome(a, bad));
}

test "the MCP prompt note names servers and tools and stays bounded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const one = try renderPromptNote(a, &.{});
    try std.testing.expectEqualStrings("", one);

    const note = try renderPromptNote(a, &.{
        .{ .name = "fs", .tools = &.{ "read_file", "list_dir" } },
        .{ .name = "broken", .ok = false },
        .{ .name = "empty", .tools = &.{} },
    });
    try std.testing.expect(std.mem.indexOf(u8, note, "MCP servers: fs (read_file, list_dir), broken (unavailable), empty (no tools)") != null);
    try std.testing.expect(std.mem.indexOf(u8, note, "zaif mcp call SERVER TOOL --args") != null);

    // Many servers and many tools: the note is capped and says how many are left.
    var tool_names: [40][]const u8 = undefined;
    for (&tool_names, 0..) |*t, i| t.* = try std.fmt.allocPrint(a, "tool_{d}", .{i});
    var servers: [30]PromptServer = undefined;
    for (&servers, 0..) |*s, i| s.* = .{ .name = try std.fmt.allocPrint(a, "server_{d}", .{i}), .tools = &tool_names };
    const many = try renderPromptNote(a, &servers);
    try std.testing.expect(many.len <= max_prompt_chars);
    try std.testing.expect(std.mem.indexOf(u8, many, "more") != null);
    try std.testing.expect(std.mem.indexOf(u8, many, "zaif mcp call SERVER TOOL") != null);

    // A long, control-character tool name is clipped and made printable.
    var long_name: [201]u8 = undefined;
    long_name[0] = 1;
    @memset(long_name[1..], 'x');
    const weird = try renderPromptNote(a, &.{.{ .name = "s", .tools = &.{long_name[0..]} }});
    try std.testing.expect(weird.len <= max_prompt_chars);
    try std.testing.expect(std.mem.indexOfScalar(u8, weird, '\x01') == null);
}
