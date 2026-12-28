//! Minimal OpenAI Chat Completions client (FreeHand openai-chat provider
//! equivalent). System prompt is prepended to the transcript items; the bash
//! tool spec is the only advertised tool.

const std = @import("std");
const interrupt = @import("interrupt.zig");
const probe = @import("probe.zig");
const Io = std.Io;
const meter = @import("meter.zig");
const sse = @import("sse.zig");

// The bash tool spec, verbatim structure from FreeHand agent.py tool_specs.
pub const bash_spec_json = "{\"type\":\"function\",\"function\":{\"name\":\"bash\",\"description\":\"Run a bash command (bash -lc) in the working directory. stdout and stderr are merged; on timeout the whole process group is killed after timeout_s seconds. Returns the output, trimmed to a maximum size, plus an [exit N] marker. For a job that should keep running: nohup CMD > LOG 2>&1 & then read LOG later.\",\"parameters\":{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\",\"description\":\"The bash command line to execute.\"},\"description\":{\"type\":\"string\",\"description\":\"A very short, user-facing, active-verb description of what this call does (e.g. 'Reading src/main.zig'). Shown as the activity label for this call.\"},\"timeout_s\":{\"type\":\"integer\",\"description\":\"seconds before the command is killed\"}},\"required\":[\"command\",\"description\"]}}}";

pub const Error = error{ Api, Connection, OutOfMemory, Interrupted };

pub const Diag = struct {
    /// HTTP status when kind == .api.
    status: u32 = 0,
    /// First ~2 KiB of the error body, allocated from the caller's arena.
    body: []const u8 = &.{},
    kind: enum { none, api, connection } = .none,

    pub fn reset(d: *Diag) void {
        d.* = .{};
    }
};

pub const ToolCall = struct {
    id: []const u8,
    name: []const u8,
    /// Raw JSON arguments text, as received.
    arguments: []const u8,
};

pub const Usage = sse.Usage;

pub const Reply = struct {
    arena: *std.heap.ArenaAllocator,
    /// Message content text (may be empty).
    content: []const u8,
    tool_calls: []ToolCall,
    finish_reason: []const u8,
    usage: Usage,
    /// True when the content was already delivered through on_delta.
    streamed: bool = false,

    pub fn deinit(r: *Reply) void {
        const a = r.arena;
        const child = a.child_allocator;
        a.deinit();
        child.destroy(a);
    }
};

pub const CallOpts = struct {
    model: []const u8,
    api_base: []const u8,
    /// Bearer token; empty means no Authorization header.
    api_key: []const u8,
    /// System prompt text.
    system: []const u8,
    /// Transcript items (array of message objects), NOT including system.
    items: *const std.json.Value,
    /// Sampling temperature (0..2); null omits the field.
    temperature: ?f64 = null,
    /// Response token budget; null omits it here and keeps the Anthropic
    /// default in anthropic.zig.
    max_tokens: ?u32 = null,
    /// Request headers as configured, each "Name: value". Empty leaves the
    /// provider's own headers alone.
    extra_headers: []const []const u8 = &.{},
    /// Budget for the connect probe, in milliseconds.
    connect_timeout_ms: u64 = 30_000,
    /// Enable Anthropic prompt caching (cache_control: ephemeral) on the
    /// stable prefix: system, tools and the last transcript block.
    prompt_caching: bool = true,
};

/// One configured request header parsed from "Name: value".
pub const HeaderLine = struct { name: []const u8, value: []const u8 };

fn isHeaderNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or switch (c) {
        '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => true,
        else => false,
    };
}

/// Parse one "Name: value" line. A line with no colon, an empty or non-token
/// name, or a value carrying CR/LF/NUL is refused: a config file is untrusted
/// input and must not be able to inject another header.
pub fn parseHeaderLine(line: []const u8) ?HeaderLine {
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return null;
    const name = std.mem.trim(u8, line[0..colon], " \t");
    if (name.len == 0) return null;
    for (name) |c| {
        if (!isHeaderNameChar(c)) return null;
    }
    const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
    for (value) |c| {
        if (c == '\r' or c == '\n' or c == 0) return null;
    }
    return .{ .name = name, .value = value };
}

/// The usable entries of Config.extra_headers as HTTP headers. Malformed
/// lines are skipped at this boundary, so a typo cannot reach the wire.
pub fn extraHeaders(alloc: std.mem.Allocator, lines: []const []const u8) ![]std.http.Header {
    var headers: std.ArrayList(std.http.Header) = .empty;
    errdefer headers.deinit(alloc);
    for (lines) |line| {
        const parsed = parseHeaderLine(line) orelse continue;
        try headers.append(alloc, .{ .name = parsed.name, .value = parsed.value });
    }
    return headers.toOwnedSlice(alloc);
}

pub fn hasHeader(headers: []const std.http.Header, name: []const u8) bool {
    for (headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return true;
    }
    return false;
}

/// Sampling fields shared by both OpenAI chat bodies: omitted when unset so
/// the provider's own default applies.
fn putSampling(a: std.mem.Allocator, om: *std.json.ObjectMap, opts: CallOpts) !void {
    if (opts.temperature) |t| try om.put(a, "temperature", .{ .float = t });
    if (opts.max_tokens) |n| try om.put(a, "max_tokens", .{ .integer = @intCast(n) });
}

fn strValue(v: std.json.Value) []const u8 {
    return switch (v) {
        .string => |s| s,
        else => "",
    };
}

pub const max_tool_index = sse.max_tool_index;
pub const toolIndex = sse.toolIndex;
pub const usageCount = sse.usageCount;

/// Concatenate text parts out of a message `content` that may be a plain
/// string or a list of {"type":"text","text":...} parts.
fn contentText(alloc: std.mem.Allocator, v: std.json.Value) ![]const u8 {
    switch (v) {
        .string => |s| return s,
        .null => return "",
        .array => |parts| {
            var aw: std.Io.Writer.Allocating = .init(alloc);
            for (parts.items) |p| {
                if (p == .object) {
                    if (p.object.get("text")) |t| {
                        if (t == .string) try aw.writer.writeAll(t.string);
                    }
                } else if (p == .string) {
                    try aw.writer.writeAll(p.string);
                }
            }
            return try aw.toOwnedSlice();
        },
        else => return "",
    }
}

fn buildBody(alloc: std.mem.Allocator, opts: CallOpts) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const system_msg: std.json.Value = blk: {
        var om: std.json.ObjectMap = .{};
        try om.put(a, "role", .{ .string = "system" });
        try om.put(a, "content", .{ .string = opts.system });
        break :blk .{ .object = om };
    };

    var messages = std.json.Array.init(a);
    try messages.append(system_msg);
    switch (try normalizeItems(a, opts.items)) {
        .array => |items| try messages.appendSlice(items.items),
        else => return error.Unexpected,
    }

    const tools_val = try std.json.parseFromSliceLeaky(std.json.Value, a, bash_spec_json, .{});

    var body_om: std.json.ObjectMap = .{};
    try body_om.put(a, "model", .{ .string = opts.model });
    try body_om.put(a, "messages", .{ .array = messages });
    try putSampling(a, &body_om, opts);
    var tools_arr = std.json.Array.init(a);
    try tools_arr.append(tools_val);
    try body_om.put(a, "tools", .{ .array = tools_arr });
    try body_om.put(a, "stream", .{ .bool = false });

    var aw: std.Io.Writer.Allocating = .init(a);
    try std.json.Stringify.value(std.json.Value{ .object = body_om }, .{ .whitespace = .minified }, &aw.writer);
    return try alloc.dupe(u8, aw.written());
}

pub fn call(alloc: std.mem.Allocator, io: Io, opts: CallOpts, diag: *Diag) !Reply {
    diag.reset();
    const url = try std.fmt.allocPrint(alloc, "{s}/chat/completions", .{std.mem.trimEnd(u8, opts.api_base, "/")});
    defer alloc.free(url);
    const body = try buildBody(alloc, opts);
    defer alloc.free(body);

    const custom_headers = try extraHeaders(alloc, opts.extra_headers);
    defer alloc.free(custom_headers);

    var auth_header: []const u8 = &.{};
    if (opts.api_key.len > 0 and !hasHeader(custom_headers, "authorization")) auth_header = try std.fmt.allocPrint(alloc, "Bearer {s}", .{opts.api_key});
    defer if (auth_header.len > 0) alloc.free(auth_header);

    var client: std.http.Client = .{ .allocator = alloc, .io = io };
    defer client.deinit();

    // The probe bounds the connect: std.http.Client has no connect timeout of
    // its own, so a blackholed route would park this call for good.
    var req = probe.openProbed(&client, .POST, url, .{
        .headers = .{
            .authorization = if (auth_header.len > 0) .{ .override = auth_header } else .omit,
            .content_type = if (hasHeader(custom_headers, "content-type")) .omit else .{ .override = "application/json" },
        },
        .extra_headers = custom_headers,
    }, opts.connect_timeout_ms) catch {
        if (interrupt.requested()) return error.Interrupted;
        diag.kind = .connection;
        return Error.Connection;
    };
    defer req.deinit();

    req.sendBodyComplete(body) catch {
        if (interrupt.requested()) return error.Interrupted;
        diag.kind = .connection;
        return Error.Connection;
    };

    var redirect_buffer: [8192]u8 = undefined;
    var response = req.receiveHead(&redirect_buffer) catch {
        if (interrupt.requested()) return error.Interrupted;
        diag.kind = .connection;
        return Error.Connection;
    };

    var transfer_buffer: [64 * 1024]u8 = undefined;
    const text = response.reader(&transfer_buffer).allocRemaining(alloc, .limited(64 << 20)) catch {
        diag.kind = .connection;
        return Error.Connection;
    };
    defer alloc.free(text);

    const status: u32 = @backingInt(response.head.status);
    if (status < 200 or status >= 300) {
        diag.kind = .api;
        diag.status = status;
        const keep = @min(text.len, 2048);
        diag.body = try alloc.dupe(u8, text[0..keep]);
        return Error.Api;
    }

    return try parseReply(alloc, status, text, diag);
}

/// Case-insensitive substring search.
pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

pub fn parseReply(alloc: std.mem.Allocator, status: u32, text: []const u8, diag: *Diag) !Reply {
    // Parse into a fresh arena that owns everything in the reply.
    const arena_ptr = try alloc.create(std.heap.ArenaAllocator);
    arena_ptr.* = std.heap.ArenaAllocator.init(alloc);
    errdefer {
        arena_ptr.deinit();
        alloc.destroy(arena_ptr);
    }
    const a = arena_ptr.allocator();

    const text_owned = try a.dupe(u8, text);
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, text_owned, .{}) catch {
        diag.kind = .api;
        diag.status = status;
        diag.body = try alloc.dupe(u8, text[0..@min(text.len, 2048)]);
        return Error.Api;
    };
    if (root != .object) return error.Unexpected;
    const obj = root.object;

    var choices: []const std.json.Value = &.{};
    if (obj.get("choices")) |c| {
        if (c == .array) choices = c.array.items;
    }
    if (choices.len == 0) return error.Unexpected;
    const choice = choices[0];
    if (choice != .object) return error.Unexpected;

    var content: []const u8 = "";
    var tool_calls: []ToolCall = &.{};
    if (choice.object.get("message")) |m| {
        if (m == .object) {
            if (m.object.get("content")) |c| content = try contentText(a, c);
            if (m.object.get("tool_calls")) |tc| {
                if (tc == .array) {
                    var list = try a.alloc(ToolCall, tc.array.items.len);
                    var n: usize = 0;
                    for (tc.array.items, 0..) |item, i| {
                        if (item != .object) continue;
                        const fn_v = item.object.get("function") orelse continue;
                        if (fn_v != .object) continue;
                        list[n] = .{
                            .id = if (item.object.get("id")) |id| (if (id == .string) id.string else (try std.fmt.allocPrint(a, "call_{d}", .{i}))) else (try std.fmt.allocPrint(a, "call_{d}", .{i})),
                            .name = if (fn_v.object.get("name")) |nm| strValue(nm) else "bash",
                            .arguments = if (fn_v.object.get("arguments")) |ar| (if (ar == .string) ar.string else "{}") else "{}",
                        };
                        if (list[n].arguments.len == 0) list[n].arguments = "{}";
                        n += 1;
                    }
                    tool_calls = list[0..n];
                }
            }
        }
    }

    var finish: []const u8 = "";
    if (choice.object.get("finish_reason")) |fr| finish = strValue(fr);

    var usage: Usage = .{};
    if (obj.get("usage")) |u| {
        if (u == .object) {
            if (u.object.get("prompt_tokens")) |v| usage.input_tokens = usageCount(v);
            if (u.object.get("completion_tokens")) |v| usage.output_tokens = usageCount(v);
            if (u.object.get("prompt_tokens_details")) |pd| {
                if (pd == .object) {
                    if (pd.object.get("cached_tokens")) |v| usage.cached_tokens = usageCount(v);
                }
            }
        }
    }

    return .{
        .arena = arena_ptr,
        .content = content,
        .tool_calls = tool_calls,
        .finish_reason = finish,
        .usage = usage,
    };
}

// ---------------------------------------------------------------------------
// Streaming (SSE) support.
// ---------------------------------------------------------------------------

pub const DeltaCallback = sse.DeltaCallback;

fn handleOpenAiObject(s: *sse.Sink, obj: std.json.ObjectMap) !void {
    if (obj.get("choices")) |c| {
        if (c == .array and c.array.items.len > 0) {
            const ch = c.array.items[0];
            if (ch == .object) {
                if (ch.object.get("delta")) |d| {
                    if (d == .object) {
                        if (d.object.get("content")) |ct| {
                            switch (ct) {
                                .string => |t| if (t.len > 0) s.appendDelta(t),
                                .array => {
                                    const t = try contentText(s.alloc, ct);
                                    if (t.len > 0) s.appendDelta(t);
                                },
                                else => {},
                            }
                        }
                        if (d.object.get("tool_calls")) |tcs| {
                            if (tcs == .array) {
                                for (tcs.array.items) |tc| {
                                    if (tc != .object) continue;
                                    const idx: usize = (if (tc.object.get("index")) |iv| toolIndex(iv) else 0) orelse continue;
                                    while (s.tool_acc.items.len <= idx) try s.tool_acc.append(s.alloc, .{});
                                    const acc = &s.tool_acc.items[idx];
                                    if (tc.object.get("id")) |idv| {
                                        if (idv == .string and idv.string.len > 0 and !acc.set_id) {
                                            try acc.id.appendSlice(s.alloc, idv.string);
                                            acc.set_id = true;
                                        }
                                    }
                                    if (tc.object.get("function")) |fv| {
                                        if (fv == .object) {
                                            if (fv.object.get("name")) |nv| {
                                                if (nv == .string and nv.string.len > 0 and !acc.set_name) {
                                                    try acc.name.appendSlice(s.alloc, nv.string);
                                                    acc.set_name = true;
                                                }
                                            }
                                            if (fv.object.get("arguments")) |av| {
                                                if (av == .string) try acc.args.appendSlice(s.alloc, av.string);
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                if (ch.object.get("finish_reason")) |fr| {
                    if (fr == .string and fr.string.len > 0) {
                        s.finish.clearRetainingCapacity();
                        try s.finish.appendSlice(s.alloc, fr.string);
                    }
                }
            }
        }
    }
    if (obj.get("usage")) |u| {
        if (u == .object) {
            s.usage_seen = true;
            if (u.object.get("prompt_tokens")) |v| s.usage.input_tokens = usageCount(v);
            if (u.object.get("completion_tokens")) |v| s.usage.output_tokens = usageCount(v);
            if (u.object.get("prompt_tokens_details")) |pd| {
                if (pd == .object) {
                    if (pd.object.get("cached_tokens")) |v| s.usage.cached_tokens = usageCount(v);
                }
            }
        }
    }
}

/// Call the chat-completions endpoint with stream=true, printing reply-text
/// fragments through on_delta as they arrive. Falls back to a non-streaming
/// request when the streaming attempt fails or the server ignores the flag.
pub fn callStream(alloc: std.mem.Allocator, io: Io, opts: CallOpts, diag: *Diag, on_delta: ?DeltaCallback, on_ctx: ?*anyopaque) !Reply {
    diag.reset();
    const url = try std.fmt.allocPrint(alloc, "{s}/chat/completions", .{std.mem.trimEnd(u8, opts.api_base, "/")});
    defer alloc.free(url);
    const body = try buildBodyStream(alloc, opts);
    defer alloc.free(body);

    if (interrupt.requested()) return error.Interrupted;

    const custom_headers = try extraHeaders(alloc, opts.extra_headers);
    defer alloc.free(custom_headers);

    var auth_header: []const u8 = &.{};
    if (opts.api_key.len > 0 and !hasHeader(custom_headers, "authorization")) auth_header = try std.fmt.allocPrint(alloc, "Bearer {s}", .{opts.api_key});
    defer if (auth_header.len > 0) alloc.free(auth_header);

    var client: std.http.Client = .{ .allocator = alloc, .io = io };
    defer client.deinit();

    var vtable = Io.Writer.VTable{ .drain = sse.Sink.drain };
    // A small real buffer: the HTTP client's socket reader writes into it
    // directly (rebase needs it), while chunks larger than the free space go
    // straight through drain, keeping streaming latency low.
    const sbuf = try alloc.alloc(u8, 512);
    defer alloc.free(sbuf);
    var sink = sse.Sink{
        .dispatch = handleOpenAiObject,
        .alloc = alloc,
        .on_delta = on_delta,
        .on_ctx = on_ctx,
        .interface = .{ .buffer = sbuf, .vtable = &vtable },
    };

    var req = probe.openProbed(&client, .POST, url, .{
        .headers = .{
            .authorization = if (auth_header.len > 0) .{ .override = auth_header } else .omit,
            .content_type = if (hasHeader(custom_headers, "content-type")) .omit else .{ .override = "application/json" },
        },
        .extra_headers = custom_headers,
    }, opts.connect_timeout_ms) catch {
        if (interrupt.requested()) return error.Interrupted;
        diag.kind = .connection;
        return Error.Connection;
    };
    defer req.deinit();

    req.sendBodyComplete(body) catch {
        if (interrupt.requested()) return error.Interrupted;
        diag.kind = .connection;
        return Error.Connection;
    };

    var redirect_buffer: [8192]u8 = undefined;
    var response = req.receiveHead(&redirect_buffer) catch {
        if (interrupt.requested()) return error.Interrupted;
        diag.kind = .connection;
        return Error.Connection;
    };

    const status: u32 = @backingInt(response.head.status);
    var transfer_buffer: [64 * 1024]u8 = undefined;
    _ = response.reader(&transfer_buffer).streamRemaining(&sink.interface) catch {
        if (interrupt.requested()) return error.Interrupted;
        diag.kind = .connection;
        return Error.Connection;
    };

    sink.interface.flush() catch {};
    const text = sink.acc.items;
    if (status < 200 or status >= 300) {
        // Some endpoints reject streaming; retry once without it, but only
        // when the rejection looks stream-related. Definitive 4xx API errors
        // (invalid image data, auth, validation) must propagate to the
        // caller so hooks like strip-on-reject can act on them.
        if (status < 500 and !containsIgnoreCase(text, "stream")) {
            diag.kind = .api;
            diag.status = status;
            diag.body = try alloc.dupe(u8, text[0..@min(text.len, 2048)]);
            return Error.Api;
        }
        return call(alloc, io, opts, diag);
    }
    if (sink.line_pos == 0 and !std.mem.startsWith(u8, std.mem.trim(u8, text, " \t\r\n"), "data:")) {
        // Server answered plain JSON despite stream=true.
        return parseReply(alloc, status, text, diag);
    }

    // Assemble the reply from the accumulated SSE state.
    const arena_ptr = try alloc.create(std.heap.ArenaAllocator);
    arena_ptr.* = std.heap.ArenaAllocator.init(alloc);
    errdefer {
        arena_ptr.deinit();
        alloc.destroy(arena_ptr);
    }
    const a = arena_ptr.allocator();

    var tool_calls = try a.alloc(ToolCall, sink.tool_acc.items.len);
    _ = &tool_calls;
    var n: usize = 0;
    for (sink.tool_acc.items, 0..) |*t, i| {
        if (t.name.items.len == 0) continue;
        tool_calls[n] = .{
            .id = if (t.id.items.len > 0) try a.dupe(u8, t.id.items) else try std.fmt.allocPrint(a, "call_{d}", .{i}),
            .name = try a.dupe(u8, t.name.items),
            .arguments = if (t.args.items.len > 0) try a.dupe(u8, t.args.items) else "{}",
        };
        n += 1;
    }

    return .{
        .arena = arena_ptr,
        .content = try a.dupe(u8, sink.content.items),
        .tool_calls = tool_calls[0..n],
        .finish_reason = try a.dupe(u8, sink.finish.items),
        .usage = sink.usage,
        .streamed = sink.printed_delta,
    };
}

fn buildBodyStream(alloc: std.mem.Allocator, opts: CallOpts) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const system_msg: std.json.Value = blk: {
        var om: std.json.ObjectMap = .{};
        try om.put(a, "role", .{ .string = "system" });
        try om.put(a, "content", .{ .string = opts.system });
        break :blk .{ .object = om };
    };

    var messages = std.json.Array.init(a);
    try messages.append(system_msg);
    switch (try normalizeItems(a, opts.items)) {
        .array => |items| try messages.appendSlice(items.items),
        else => return error.Unexpected,
    }

    const tools_val = try std.json.parseFromSliceLeaky(std.json.Value, a, bash_spec_json, .{});

    var body_om: std.json.ObjectMap = .{};
    try body_om.put(a, "model", .{ .string = opts.model });
    try body_om.put(a, "messages", .{ .array = messages });
    try putSampling(a, &body_om, opts);
    var tools_arr = std.json.Array.init(a);
    try tools_arr.append(tools_val);
    try body_om.put(a, "tools", .{ .array = tools_arr });
    try body_om.put(a, "stream", .{ .bool = true });
    var so: std.json.ObjectMap = .{};
    try so.put(a, "include_usage", .{ .bool = true });
    try body_om.put(a, "stream_options", .{ .object = so });

    var aw: std.Io.Writer.Allocating = .init(a);
    try std.json.Stringify.value(std.json.Value{ .object = body_om }, .{ .whitespace = .minified }, &aw.writer);
    return try alloc.dupe(u8, aw.written());
}

const IMG_REMOVED = "[harness] an attached image was removed because the API rejected it as invalid image data]";

fn partStr(obj: std.json.ObjectMap, key: []const u8) []const u8 {
    const v = obj.get(key) orelse return "";
    return switch (v) {
        .string => |s| s,
        else => "",
    };
}

/// FreeHand Chat.user + normalize_images: transcript items hold
/// Responses-style parts (a string, or an array of input_text / input_image);
/// Chat wire messages want string content for text-only user turns and
/// {"type":"image_url","image_url":{"url":...}} parts otherwise.
fn normalizeItems(a: std.mem.Allocator, items_value: *const std.json.Value) !std.json.Value {
    const in = switch (items_value.*) {
        .array => |x| x,
        else => return items_value.*,
    };
    var out = std.json.Array.init(a);
    for (in.items) |it| {
        if (it != .object) {
            try out.append(it);
            continue;
        }
        const cv = it.object.get("content") orelse {
            try out.append(it);
            continue;
        };
        if (cv != .array) {
            try out.append(it);
            continue;
        }
        const role = partStr(it.object, "role");
        const parts = cv.array.items;
        if (std.mem.eql(u8, role, "user")) {
            var all_text = true;
            for (parts) |p| {
                if (p != .object or !std.mem.eql(u8, partStr(p.object, "type"), "input_text")) {
                    all_text = false;
                    break;
                }
            }
            if (all_text) {
                var s: std.Io.Writer.Allocating = .init(a);
                for (parts) |p| {
                    if (p == .object) try s.writer.writeAll(partStr(p.object, "text"));
                }
                try out.append(try withContent(a, it.object, .{ .string = s.written() }));
                continue;
            }
            var arr = std.json.Array.init(a);
            for (parts) |p| try arr.append(try chatPart(a, p));
            try out.append(try withContent(a, it.object, .{ .array = arr }));
        } else {
            // assistant / tool arrays: Chat has no images there; join the text.
            var s: std.Io.Writer.Allocating = .init(a);
            for (parts) |p| {
                if (p != .object) continue;
                const t = partStr(p.object, "type");
                if (std.mem.eql(u8, t, "text") or std.mem.eql(u8, t, "input_text") or std.mem.eql(u8, t, "output_text")) {
                    try s.writer.writeAll(partStr(p.object, "text"));
                } else if (std.mem.eql(u8, t, "input_image") or std.mem.eql(u8, t, "image_url") or std.mem.eql(u8, t, "image")) {
                    try s.writer.writeAll(IMG_REMOVED);
                }
            }
            try out.append(try withContent(a, it.object, .{ .string = s.written() }));
        }
    }
    return .{ .array = out };
}

fn withContent(a: std.mem.Allocator, obj: std.json.ObjectMap, content: std.json.Value) !std.json.Value {
    var om: std.json.ObjectMap = .{};
    var iter = obj.iterator();
    while (iter.next()) |e| {
        if (std.mem.eql(u8, e.key_ptr.*, "content")) continue;
        try om.put(a, e.key_ptr.*, e.value_ptr.*);
    }
    try om.put(a, "content", content);
    return .{ .object = om };
}

/// One content part for the Chat wire, mirroring FreeHand normalize_images:
/// any image wrapper (input_image / image_url / image) with a usable URL
/// becomes {"type":"image_url","image_url":{"url":...}} (detail kept when
/// auto/low/high); a missing URL becomes the removal note; anything else
/// passes through untouched.
fn chatPart(a: std.mem.Allocator, p: std.json.Value) !std.json.Value {
    if (p != .object) return p;
    const t = partStr(p.object, "type");
    if (std.mem.eql(u8, t, "input_text") or std.mem.eql(u8, t, "text")) {
        var om: std.json.ObjectMap = .{};
        try om.put(a, "type", .{ .string = "text" });
        try om.put(a, "text", .{ .string = partStr(p.object, "text") });
        return .{ .object = om };
    }
    if (std.mem.eql(u8, t, "input_image") or std.mem.eql(u8, t, "image_url") or std.mem.eql(u8, t, "image")) {
        var raw: ?[]const u8 = null;
        if (p.object.get("image_url")) |u| {
            switch (u) {
                .string => |s| raw = s,
                .object => |uom| {
                    if (uom.get("url")) |uu| {
                        if (uu == .string) raw = uu.string;
                    }
                },
                else => {},
            }
        }
        if (raw == null) {
            if (p.object.get("image")) |iv| {
                if (iv == .object) {
                    if (iv.object.get("image_url")) |uu2| {
                        switch (uu2) {
                            .string => |s| raw = s,
                            .object => |o2| {
                                if (o2.get("url")) |uu| {
                                    if (uu == .string) raw = uu.string;
                                }
                            },
                            else => {},
                        }
                    }
                }
            }
        }
        if (raw == null) {
            if (p.object.get("source")) |sv| {
                if (sv == .object and std.mem.eql(u8, partStr(sv.object, "type"), "base64")) {
                    const media = partStr(sv.object, "media_type");
                    const dat = partStr(sv.object, "data");
                    if (dat.len > 0) raw = try std.fmt.allocPrint(a, "data:{s};base64,{s}", .{ media, dat });
                }
            }
        }
        if (raw == null) {
            // FreeHand drops an unusable image to a text note on the wire.
            var tom: std.json.ObjectMap = .{};
            try tom.put(a, "type", .{ .string = "text" });
            try tom.put(a, "text", .{ .string = IMG_REMOVED });
            return .{ .object = tom };
        }
        var uom: std.json.ObjectMap = .{};
        try uom.put(a, "url", .{ .string = raw.? });
        const detail = partStr(p.object, "detail");
        if (std.mem.eql(u8, detail, "auto") or std.mem.eql(u8, detail, "low") or std.mem.eql(u8, detail, "high")) {
            try uom.put(a, "detail", .{ .string = detail });
        }
        var om: std.json.ObjectMap = .{};
        try om.put(a, "type", .{ .string = "image_url" });
        try om.put(a, "image_url", .{ .object = uom });
        return .{ .object = om };
    }
    return p;
}

test "a streamed tool index outside the cap is dropped" {
    try std.testing.expectEqual(@as(?usize, 3), toolIndex(.{ .integer = 3 }));
    try std.testing.expectEqual(@as(?usize, null), toolIndex(.{ .integer = -1 }));
    try std.testing.expectEqual(@as(?usize, null), toolIndex(.{ .integer = 1_000_000_000_000 }));
    try std.testing.expectEqual(@as(?usize, null), toolIndex(.{ .string = "0" }));
}

test "a negative token count reads as zero, not a trap" {
    try std.testing.expectEqual(@as(u64, 0), usageCount(.{ .integer = -5 }));
    try std.testing.expectEqual(@as(u64, 120), usageCount(.{ .integer = 120 }));
    try std.testing.expectEqual(@as(u64, 0), usageCount(.{ .float = 1.5 }));
    try std.testing.expectEqual(@as(u64, 0), usageCount(.{ .string = "12" }));
}

test "OpenAI chat bodies carry sampling options only when they are set" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const empty: std.json.Value = .{ .array = std.json.Array.init(a) };
    const base: CallOpts = .{
        .model = "m",
        .api_base = "http://x/v1",
        .api_key = "",
        .system = "sys",
        .items = &empty,
    };

    var with_options = base;
    with_options.temperature = 0.25;
    with_options.max_tokens = 512;
    for ([_][]const u8{ try buildBody(a, with_options), try buildBodyStream(a, with_options) }) |body| {
        const doc = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
        try std.testing.expectApproxEqAbs(@as(f64, 0.25), doc.object.get("temperature").?.float, 1e-9);
        try std.testing.expectEqual(@as(i64, 512), doc.object.get("max_tokens").?.integer);
    }

    const bare = try buildBody(a, base);
    const bare_doc = try std.json.parseFromSliceLeaky(std.json.Value, a, bare, .{});
    try std.testing.expect(bare_doc.object.get("temperature") == null);
    try std.testing.expect(bare_doc.object.get("max_tokens") == null);
    // The rest of the OpenAI wire shape is unchanged by the options.
    try std.testing.expectEqualStrings("m", bare_doc.object.get("model").?.string);
    try std.testing.expectEqual(@as(usize, 1), bare_doc.object.get("tools").?.array.items.len);
}

test "configured extra headers parse as Name: value and malformed ones are dropped" {
    const good = parseHeaderLine("X-Trace: abc").?;
    try std.testing.expectEqualStrings("X-Trace", good.name);
    try std.testing.expectEqualStrings("abc", good.value);
    try std.testing.expectEqualStrings("Bearer t", parseHeaderLine("Authorization :  Bearer t ").?.value);
    try std.testing.expect(parseHeaderLine("NoColon") == null);
    try std.testing.expect(parseHeaderLine(": value") == null);
    try std.testing.expect(parseHeaderLine("Bad Name: value") == null);
    try std.testing.expect(parseHeaderLine("X-Trace: one\r\nEvil: two") == null);
    try std.testing.expect(parseHeaderLine("X-Trace: one\nEvil: two") == null);

    const alloc = std.testing.allocator;
    const headers = try extraHeaders(alloc, &.{ "X-Trace: abc", "broken", "Authorization: Bearer t" });
    defer alloc.free(headers);
    try std.testing.expectEqual(@as(usize, 2), headers.len);
    try std.testing.expect(hasHeader(headers, "authorization"));
    try std.testing.expect(!hasHeader(headers, "x-missing"));
}
