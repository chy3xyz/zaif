//! Anthropic Messages API client (FreeHand Anthropic provider equivalent).
//! Converts the OpenAI-chat-shaped transcript items (user/assistant/tool
//! messages as stored by the agent core) into Anthropic wire format at request time.

const std = @import("std");
const interrupt = @import("interrupt.zig");
const Io = std.Io;
const provider = @import("provider.zig");
const sse = @import("sse.zig");
const probe = @import("probe.zig");

const Error = provider.Error;
const Diag = provider.Diag;
const ToolCall = provider.ToolCall;
const Usage = provider.Usage;
const Reply = provider.Reply;
const CallOpts = provider.CallOpts;
const DeltaCallback = provider.DeltaCallback;

const anthropic_version = "2023-06-01";
const default_max_tokens: i64 = 16000;

const objStr = sse.objStr;
const intOf = sse.intOf;

fn textBlock(a: std.mem.Allocator, text: []const u8) !std.json.Value {
    var om: std.json.ObjectMap = .{};
    try om.put(a, "type", .{ .string = "text" });
    try om.put(a, "text", .{ .string = text });
    return .{ .object = om };
}

fn roleMsg(a: std.mem.Allocator, role: []const u8, blocks: std.json.Array) !std.json.Value {
    var om: std.json.ObjectMap = .{};
    try om.put(a, "role", .{ .string = role });
    try om.put(a, "content", .{ .array = blocks });
    return .{ .object = om };
}

/// Mark a system block, tool definition or message content block as a
/// prompt-caching breakpoint. Anthropic caches everything from the start of
/// the request up to each breakpoint; the last one covers the whole prefix.
fn markCacheable(a: std.mem.Allocator, v: *std.json.Value) !void {
    if (v.* != .object) return;
    var cc: std.json.ObjectMap = .{};
    try cc.put(a, "type", .{ .string = "ephemeral" });
    try v.object.put(a, "cache_control", .{ .object = cc });
}

/// Convert transcript items into Anthropic messages. Consecutive "tool"
/// result items are merged into one user message of tool_result blocks.
fn buildMessages(a: std.mem.Allocator, items: *const std.json.Value, cache: bool) !std.json.Array {
    var msgs = std.json.Array.init(a);
    const arr = switch (items.*) {
        .array => |ar| ar,
        else => return msgs,
    };
    var i: usize = 0;
    while (i < arr.items.len) : (i += 1) {
        const it = arr.items[i];
        if (it != .object) continue;
        const obj = it.object;
        const role = objStr(obj, "role");
        if (std.mem.eql(u8, role, "user")) {
            var blocks = std.json.Array.init(a);
            if (obj.get("content")) |cv| {
                if (cv == .array) {
                    try blocks.appendSlice((try anthropicParts(a, cv.array.items)).items);
                    if (blocks.items.len == 0) continue;
                    try msgs.append(try roleMsg(a, "user", blocks));
                    continue;
                }
            }
            const text = objStr(obj, "content");
            if (text.len == 0) continue;
            try blocks.append(try textBlock(a, text));
            try msgs.append(try roleMsg(a, "user", blocks));
        } else if (std.mem.eql(u8, role, "assistant")) {
            var blocks = std.json.Array.init(a);
            if (obj.get("content")) |cv| {
                if (cv == .array) try blocks.appendSlice((try anthropicParts(a, cv.array.items)).items);
            }
            const text = objStr(obj, "content");
            if (text.len > 0) try blocks.append(try textBlock(a, text));
            if (obj.get("tool_calls")) |tcv| {
                if (tcv == .array) {
                    for (tcv.array.items) |tc| {
                        if (tc != .object) continue;
                        const fnv = tc.object.get("function") orelse continue;
                        if (fnv != .object) continue;
                        const id = objStr(tc.object, "id");
                        const name = objStr(fnv.object, "name");
                        if (name.len == 0) continue;
                        var input_val: std.json.Value = .{ .object = .{} };
                        const args_raw = objStr(fnv.object, "arguments");
                        if (args_raw.len > 0) {
                            input_val = std.json.parseFromSliceLeaky(std.json.Value, a, args_raw, .{}) catch .{ .object = .{} };
                        }
                        if (input_val != .object) input_val = .{ .object = .{} };
                        var bom: std.json.ObjectMap = .{};
                        try bom.put(a, "type", .{ .string = "tool_use" });
                        try bom.put(a, "id", .{ .string = if (id.len > 0) id else "toolu_unknown" });
                        try bom.put(a, "name", .{ .string = name });
                        try bom.put(a, "input", input_val);
                        try blocks.append(.{ .object = bom });
                    }
                }
            }
            if (blocks.items.len == 0) continue;
            try msgs.append(try roleMsg(a, "assistant", blocks));
        } else if (std.mem.eql(u8, role, "tool")) {
            var blocks = std.json.Array.init(a);
            while (i < arr.items.len) {
                const t = arr.items[i];
                if (t != .object) break;
                if (!std.mem.eql(u8, objStr(t.object, "role"), "tool")) break;
                const content = objStr(t.object, "content");
                var tb: std.json.ObjectMap = .{};
                try tb.put(a, "type", .{ .string = "tool_result" });
                try tb.put(a, "tool_use_id", .{ .string = objStr(t.object, "tool_call_id") });
                try tb.put(a, "content", .{ .string = if (content.len > 0) content else "(no output)" });
                if (std.mem.startsWith(u8, content, "[error]")) try tb.put(a, "is_error", .{ .bool = true });
                try blocks.append(.{ .object = tb });
                i += 1;
            }
            i -= 1; // the outer loop increments past the last tool item
            try msgs.append(try roleMsg(a, "user", blocks));
        }
    }
    if (cache and msgs.items.len > 0) {
        const last = &msgs.items[msgs.items.len - 1];
        if (last.* == .object) {
            if (last.object.get("content")) |cv| {
                if (cv == .array and cv.array.items.len > 0) {
                    try markCacheable(a, &cv.array.items[cv.array.items.len - 1]);
                }
            }
        }
    }
    return msgs;
}

/// The single bash tool, in Anthropic tools format.
fn buildTools(a: std.mem.Allocator, cache: bool) !std.json.Array {
    var tools = std.json.Array.init(a);
    const spec = std.json.parseFromSliceLeaky(std.json.Value, a, provider.bash_spec_json, .{}) catch return tools;
    if (spec != .object) return tools;
    const fnv = spec.object.get("function") orelse return tools;
    if (fnv != .object) return tools;
    var tom: std.json.ObjectMap = .{};
    try tom.put(a, "name", .{ .string = objStr(fnv.object, "name") });
    try tom.put(a, "description", .{ .string = objStr(fnv.object, "description") });
    if (fnv.object.get("parameters")) |p| try tom.put(a, "input_schema", p);
    try tools.append(.{ .object = tom });
    if (cache and tools.items.len > 0) try markCacheable(a, &tools.items[0]);
    return tools;
}

fn buildBody(alloc: std.mem.Allocator, opts: CallOpts, stream: bool) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    var body_om: std.json.ObjectMap = .{};
    try body_om.put(a, "model", .{ .string = opts.model });
    const max_tokens: i64 = if (opts.max_tokens) |n| @intCast(n) else default_max_tokens;
    try body_om.put(a, "max_tokens", .{ .integer = max_tokens });
    if (opts.temperature) |t| try body_om.put(a, "temperature", .{ .float = t });
    const cache = opts.prompt_caching;
    if (opts.system.len > 0) {
        if (cache) {
            var sb: std.json.ObjectMap = .{};
            try sb.put(a, "type", .{ .string = "text" });
            try sb.put(a, "text", .{ .string = opts.system });
            var sb_val = std.json.Value{ .object = sb };
            try markCacheable(a, &sb_val);
            var sys_blocks = std.json.Array.init(a);
            try sys_blocks.append(sb_val);
            try body_om.put(a, "system", .{ .array = sys_blocks });
        } else {
            try body_om.put(a, "system", .{ .string = opts.system });
        }
    }
    try body_om.put(a, "messages", .{ .array = try buildMessages(a, opts.items, cache) });
    try body_om.put(a, "tools", .{ .array = try buildTools(a, cache) });
    try body_om.put(a, "stream", .{ .bool = stream });

    var aw: std.Io.Writer.Allocating = .init(a);
    try std.json.Stringify.value(std.json.Value{ .object = body_om }, .{ .whitespace = .minified }, &aw.writer);
    return try alloc.dupe(u8, aw.written());
}

/// The Messages headers: the two Anthropic defaults plus the configured
/// extras. A configured header with a default's name replaces it rather than
/// being sent twice (custom auth often means replacing x-api-key).
fn requestHeaders(alloc: std.mem.Allocator, opts: CallOpts) ![]std.http.Header {
    const given = try provider.extraHeaders(alloc, opts.extra_headers);
    defer alloc.free(given);
    var headers: std.ArrayList(std.http.Header) = .empty;
    errdefer headers.deinit(alloc);
    if (!provider.hasHeader(given, "x-api-key")) try headers.append(alloc, .{ .name = "x-api-key", .value = opts.api_key });
    if (!provider.hasHeader(given, "anthropic-version")) try headers.append(alloc, .{ .name = "anthropic-version", .value = anthropic_version });
    try headers.appendSlice(alloc, given);
    return headers.toOwnedSlice(alloc);
}

fn apiUrl(alloc: std.mem.Allocator, api_base: []const u8) ![]u8 {
    const base = std.mem.trimEnd(u8, api_base, "/");
    if (std.mem.endsWith(u8, base, "/v1/messages")) return alloc.dupe(u8, base);
    if (std.mem.endsWith(u8, base, "/v1")) return std.fmt.allocPrint(alloc, "{s}/messages", .{base});
    return std.fmt.allocPrint(alloc, "{s}/v1/messages", .{base});
}

fn parseReply(alloc: std.mem.Allocator, status: u32, text: []const u8, diag: *Diag) !Reply {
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

    var content_aw: std.Io.Writer.Allocating = .init(a);
    var tool_calls: []ToolCall = &.{};
    if (obj.get("content")) |cv| {
        if (cv == .array) {
            var list = try a.alloc(ToolCall, cv.array.items.len);
            var n: usize = 0;
            for (cv.array.items) |b| {
                if (b != .object) continue;
                const btype = objStr(b.object, "type");
                if (std.mem.eql(u8, btype, "text")) {
                    const t = objStr(b.object, "text");
                    if (t.len > 0) try content_aw.writer.writeAll(t);
                } else if (std.mem.eql(u8, btype, "tool_use")) {
                    var input_text: []const u8 = "{}";
                    if (b.object.get("input")) |iv| {
                        var iw: std.Io.Writer.Allocating = .init(a);
                        try std.json.Stringify.value(iv, .{ .whitespace = .minified }, &iw.writer);
                        input_text = try iw.toOwnedSlice();
                    }
                    list[n] = .{
                        .id = objStr(b.object, "id"),
                        .name = objStr(b.object, "name"),
                        .arguments = input_text,
                    };
                    n += 1;
                }
            }
            tool_calls = list[0..n];
        }
    }

    var finish: []const u8 = "";
    if (obj.get("stop_reason")) |sr| {
        if (sr == .string) {
            finish = if (std.mem.eql(u8, sr.string, "max_tokens")) "length" else sr.string;
        }
    }

    var usage: Usage = .{};
    if (obj.get("usage")) |u| {
        if (u == .object) {
            const cache_read = intOf(u.object, "cache_read_input_tokens");
            usage.input_tokens = intOf(u.object, "input_tokens") + cache_read + intOf(u.object, "cache_creation_input_tokens");
            usage.cached_tokens = cache_read;
            usage.output_tokens = intOf(u.object, "output_tokens");
        }
    }

    return .{
        .arena = arena_ptr,
        .content = try content_aw.toOwnedSlice(),
        .tool_calls = tool_calls,
        .finish_reason = finish,
        .usage = usage,
    };
}

pub fn call(alloc: std.mem.Allocator, io: Io, opts: CallOpts, diag: *Diag) !Reply {
    diag.reset();
    const url = try apiUrl(alloc, opts.api_base);
    defer alloc.free(url);
    const body = try buildBody(alloc, opts, false);
    defer alloc.free(body);

    if (interrupt.requested()) return error.Interrupted;

    var client: std.http.Client = .{ .allocator = alloc, .io = io };
    defer client.deinit();

    const headers = try requestHeaders(alloc, opts);
    defer alloc.free(headers);

    // The probe bounds the connect: std.http.Client has no connect timeout of
    // its own, so a blackholed route would park this call for good.
    var req = probe.openProbed(&client, .POST, url, .{
        .headers = .{
            .authorization = .omit,
            .content_type = if (provider.hasHeader(headers, "content-type")) .omit else .{ .override = "application/json" },
        },
        .extra_headers = headers,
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

// ---------------------------------------------------------------------------
// Streaming (SSE) support.
// ---------------------------------------------------------------------------

fn handleAnthropicObject(s: *sse.Sink, obj: std.json.ObjectMap) !void {
    const etype = objStr(obj, "type");
    if (std.mem.eql(u8, etype, "message_start")) {
        if (obj.get("message")) |m| {
            if (m == .object) {
                if (m.object.get("usage")) |u| {
                    if (u == .object) {
                        const cache_read = intOf(u.object, "cache_read_input_tokens");
                        s.usage.input_tokens = intOf(u.object, "input_tokens") + cache_read + intOf(u.object, "cache_creation_input_tokens");
                        s.usage.cached_tokens = cache_read;
                    }
                }
            }
        }
    } else if (std.mem.eql(u8, etype, "content_block_start")) {
        // A block index is model output: an absurd one is dropped rather
        // than used to address (or grow) the tool accumulator.
        const idx: usize = (if (obj.get("index")) |iv| provider.toolIndex(iv) else 0) orelse return;
        if (obj.get("content_block")) |cb| {
            if (cb == .object and std.mem.eql(u8, objStr(cb.object, "type"), "tool_use")) {
                const acc = try s.toolAt(idx);
                const id = objStr(cb.object, "id");
                const name = objStr(cb.object, "name");
                if (id.len > 0 and !acc.set_id) {
                    try acc.id.appendSlice(s.alloc, id);
                    acc.set_id = true;
                }
                if (name.len > 0 and !acc.set_name) {
                    try acc.name.appendSlice(s.alloc, name);
                    acc.set_name = true;
                }
            }
        }
    } else if (std.mem.eql(u8, etype, "content_block_delta")) {
        // A block index is model output: an absurd one is dropped rather
        // than used to address (or grow) the tool accumulator.
        const idx: usize = (if (obj.get("index")) |iv| provider.toolIndex(iv) else 0) orelse return;
        if (obj.get("delta")) |d| {
            if (d == .object) {
                const dtype = objStr(d.object, "type");
                if (std.mem.eql(u8, dtype, "text_delta")) {
                    const t = objStr(d.object, "text");
                    if (t.len > 0) s.appendDelta(t);
                } else if (std.mem.eql(u8, dtype, "input_json_delta")) {
                    const pj = objStr(d.object, "partial_json");
                    if (pj.len > 0) {
                        const acc = try s.toolAt(idx);
                        try acc.args.appendSlice(s.alloc, pj);
                    }
                }
            }
        }
    } else if (std.mem.eql(u8, etype, "message_delta")) {
        if (obj.get("delta")) |d| {
            if (d == .object) {
                const sr = objStr(d.object, "stop_reason");
                if (sr.len > 0) {
                    s.finish.clearRetainingCapacity();
                    try s.finish.appendSlice(s.alloc, sr);
                }
            }
        }
        if (obj.get("usage")) |u| {
            if (u == .object) {
                const ot = intOf(u.object, "output_tokens");
                if (ot > 0) s.usage.output_tokens = ot;
            }
        }
    }
}

pub fn callStream(alloc: std.mem.Allocator, io: Io, opts: CallOpts, diag: *Diag, on_delta: ?DeltaCallback, on_ctx: ?*anyopaque) !Reply {
    diag.reset();
    const url = try apiUrl(alloc, opts.api_base);
    defer alloc.free(url);
    const body = try buildBody(alloc, opts, true);
    defer alloc.free(body);

    if (interrupt.requested()) return error.Interrupted;

    var client: std.http.Client = .{ .allocator = alloc, .io = io };
    defer client.deinit();

    var vtable = Io.Writer.VTable{ .drain = sse.Sink.drain };
    const sbuf = try alloc.alloc(u8, 512);
    defer alloc.free(sbuf);
    var sink = sse.Sink{
        .dispatch = handleAnthropicObject,
        .alloc = alloc,
        .on_delta = on_delta,
        .on_ctx = on_ctx,
        .interface = .{ .buffer = sbuf, .vtable = &vtable },
    };

    const headers = try requestHeaders(alloc, opts);
    defer alloc.free(headers);

    var req = probe.openProbed(&client, .POST, url, .{
        .headers = .{
            .authorization = .omit,
            .content_type = if (provider.hasHeader(headers, "content-type")) .omit else .{ .override = "application/json" },
        },
        .extra_headers = headers,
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
        // Only fall back when the rejection looks stream-related; definitive
        // 4xx API errors must propagate (strip-on-reject relies on them).
        if (status < 500 and !provider.containsIgnoreCase(text, "stream")) {
            diag.kind = .api;
            diag.status = status;
            diag.body = try alloc.dupe(u8, text[0..@min(text.len, 2048)]);
            return Error.Api;
        }
        return call(alloc, io, opts, diag);
    }
    const is_sse = std.mem.startsWith(u8, text, "data:") or std.mem.startsWith(u8, text, "event:");
    if (!is_sse) {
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
    var n: usize = 0;
    for (sink.tool_acc.items, 0..) |*t, i| {
        if (t.name.items.len == 0) continue;
        tool_calls[n] = .{
            .id = if (t.id.items.len > 0) try a.dupe(u8, t.id.items) else try std.fmt.allocPrint(a, "toolu_{d}", .{i}),
            .name = try a.dupe(u8, t.name.items),
            .arguments = if (t.args.items.len > 0) try a.dupe(u8, t.args.items) else "{}",
        };
        n += 1;
    }

    var finish: []const u8 = sink.finish.items;
    if (std.mem.eql(u8, finish, "max_tokens")) finish = "length";

    return .{
        .arena = arena_ptr,
        .content = try a.dupe(u8, sink.content.items),
        .tool_calls = tool_calls[0..n],
        .finish_reason = finish,
        .usage = sink.usage,
        .streamed = sink.printed_delta,
    };
}
const IMG_REMOVED = "[harness] an attached image was removed because the API rejected it as invalid image data]";

/// (media type, base64 data) from a data: URL.
fn dataUrlSplit(url: []const u8) ?struct { media: []const u8, data: []const u8 } {
    if (!std.mem.startsWith(u8, url, "data:")) return null;
    const sep = std.mem.indexOf(u8, url, ";base64,") orelse return null;
    return .{ .media = url[5..sep], .data = url[sep + ";base64,".len ..] };
}

fn anthropicImageBlock(a: std.mem.Allocator, url: []const u8) !std.json.Value {
    if (dataUrlSplit(url)) |m| {
        var som: std.json.ObjectMap = .{};
        try som.put(a, "type", .{ .string = "base64" });
        try som.put(a, "media_type", .{ .string = m.media });
        try som.put(a, "data", .{ .string = m.data });
        var om: std.json.ObjectMap = .{};
        try om.put(a, "type", .{ .string = "image" });
        try om.put(a, "source", .{ .object = som });
        return .{ .object = om };
    }
    return try textBlock(a, IMG_REMOVED);
}

/// Responses-style parts (input_text / input_image) or a wire-shaped array,
/// converted to Anthropic content blocks (FreeHand _anthropic_parts).
fn anthropicParts(a: std.mem.Allocator, parts: []const std.json.Value) !std.json.Array {
    var out = std.json.Array.init(a);
    for (parts) |p| {
        if (p != .object) continue;
        const t = objStr(p.object, "type");
        if (std.mem.eql(u8, t, "input_text") or std.mem.eql(u8, t, "text")) {
            try out.append(try textBlock(a, objStr(p.object, "text")));
        } else if (std.mem.eql(u8, t, "input_image") or std.mem.eql(u8, t, "image_url")) {
            const u = p.object.get("image_url") orelse continue;
            const url = switch (u) {
                .string => |s| s,
                .object => |om| blk: {
                    const uu = om.get("url") orelse break :blk "";
                    break :blk if (uu == .string) uu.string else "";
                },
                else => "",
            };
            if (url.len > 0) try out.append(try anthropicImageBlock(a, url));
        } else if (std.mem.eql(u8, t, "image")) {
            const sv = p.object.get("source") orelse continue;
            if (sv == .object and std.mem.eql(u8, objStr(sv.object, "type"), "base64")) try out.append(p);
        }
    }
    return out;
}

test "zaif anthropic streams text, tool calls and usage" {
    const a = std.testing.allocator;
    var vtable = Io.Writer.VTable{ .drain = sse.Sink.drain };
    var sbuf: [0]u8 = .{};
    var sink = sse.Sink{
        .alloc = a,
        .dispatch = handleAnthropicObject,
        .interface = .{ .vtable = &vtable, .buffer = &sbuf },
    };
    defer {
        for (sink.tool_acc.items) |*t| {
            t.id.deinit(a);
            t.name.deinit(a);
            t.args.deinit(a);
        }
        sink.tool_acc.deinit(a);
        sink.acc.deinit(a);
        sink.content.deinit(a);
        sink.finish.deinit(a);
    }

    const body =
        "event: message_start\n" ++
        "data: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":100,\"cache_read_input_tokens\":40,\"cache_creation_input_tokens\":10}}}\n" ++
        "event: content_block_start\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"bash\"}}\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Hi\"}}\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"command\\\"\"}}\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\":\\\"ls\\\"}\"}}\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"max_tokens\"},\"usage\":{\"output_tokens\":5}}\n";

    try sink.consume(body);

    try std.testing.expectEqualStrings("Hi", sink.content.items);
    try std.testing.expectEqual(@as(u64, 150), sink.usage.input_tokens);
    try std.testing.expectEqual(@as(u64, 40), sink.usage.cached_tokens);
    try std.testing.expectEqual(@as(u64, 5), sink.usage.output_tokens);
    try std.testing.expectEqualStrings("max_tokens", sink.finish.items);
    try std.testing.expectEqual(@as(usize, 1), sink.tool_acc.items.len);
    try std.testing.expectEqualStrings("toolu_1", sink.tool_acc.items[0].id.items);
    try std.testing.expectEqualStrings("bash", sink.tool_acc.items[0].name.items);
    try std.testing.expectEqualStrings("{\"command\":\"ls\"}", sink.tool_acc.items[0].args.items);
}

test "zaif anthropic parses a non-streamed reply" {
    const alloc = std.testing.allocator;
    var diag: Diag = .{};
    const body =
        "{\"content\":[{\"type\":\"text\",\"text\":\"hello\"}," ++
        "{\"type\":\"tool_use\",\"id\":\"toolu_9\",\"name\":\"bash\",\"input\":{\"command\":\"ls\"}}]," ++
        "\"stop_reason\":\"max_tokens\",\"usage\":{\"input_tokens\":10,\"cache_read_input_tokens\":2,\"output_tokens\":3}}";

    var reply = try parseReply(alloc, 200, body, &diag);
    defer reply.deinit();

    try std.testing.expectEqualStrings("hello", reply.content);
    try std.testing.expectEqual(@as(usize, 1), reply.tool_calls.len);
    try std.testing.expectEqualStrings("bash", reply.tool_calls[0].name);
    try std.testing.expectEqualStrings("{\"command\":\"ls\"}", reply.tool_calls[0].arguments);
    try std.testing.expectEqualStrings("length", reply.finish_reason);
    try std.testing.expectEqual(@as(u64, 12), reply.usage.input_tokens);
    try std.testing.expectEqual(@as(u64, 2), reply.usage.cached_tokens);
    try std.testing.expectEqual(@as(u64, 3), reply.usage.output_tokens);
}

test "anthropic Messages bodies use max_tokens and temperature when set" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const empty: std.json.Value = .{ .array = std.json.Array.init(a) };
    const base: CallOpts = .{
        .model = "claude-x",
        .api_base = "http://x",
        .api_key = "k",
        .system = "sys",
        .items = &empty,
    };

    const default_body = try buildBody(a, base, false);
    const default_doc = try std.json.parseFromSliceLeaky(std.json.Value, a, default_body, .{});
    try std.testing.expectEqual(@as(i64, 16000), default_doc.object.get("max_tokens").?.integer);
    try std.testing.expect(default_doc.object.get("temperature") == null);

    var with_options = base;
    with_options.max_tokens = 2048;
    with_options.temperature = 0.5;
    for ([_]bool{ false, true }) |stream| {
        const body = try buildBody(a, with_options, stream);
        const doc = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
        try std.testing.expectEqual(@as(i64, 2048), doc.object.get("max_tokens").?.integer);
        try std.testing.expectApproxEqAbs(@as(f64, 0.5), doc.object.get("temperature").?.float, 1e-9);
    }
}

test "anthropic headers keep defaults and configured ones replace them" {
    const alloc = std.testing.allocator;
    const headers = try requestHeaders(alloc, .{
        .model = "claude-x",
        .api_base = "http://x",
        .api_key = "k",
        .system = "sys",
        .items = undefined,
        .extra_headers = &.{ "x-api-key: gateway-key", "X-Org: team" },
    });
    defer alloc.free(headers);

    var api_key_count: usize = 0;
    var version = false;
    var org = false;
    for (headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "x-api-key")) {
            api_key_count += 1;
            try std.testing.expectEqualStrings("gateway-key", h.value);
        } else if (std.ascii.eqlIgnoreCase(h.name, "anthropic-version")) {
            version = std.mem.eql(u8, h.value, anthropic_version);
        } else if (std.ascii.eqlIgnoreCase(h.name, "x-org")) {
            org = std.mem.eql(u8, h.value, "team");
        }
    }
    try std.testing.expectEqual(@as(usize, 1), api_key_count);
    try std.testing.expect(version);
    try std.testing.expect(org);
}

test "anthropic prompt caching marks system, tools and transcript prefix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const items_raw =
        \\[{"role":"user","content":"hello"},{"role":"assistant","content":"ok"}]
    ;
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, items_raw, .{});
    const opts: CallOpts = .{
        .model = "claude-x",
        .api_base = "http://x",
        .api_key = "k",
        .system = "sys",
        .items = &parsed,
    };

    const body = try buildBody(a, opts, true);
    const doc = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
    const sys = doc.object.get("system").?;
    try std.testing.expect(sys == .array and sys.array.items.len == 1);
    const sys_block = sys.array.items[0].object;
    try std.testing.expectEqualStrings("sys", objStr(sys_block, "text"));
    try std.testing.expectEqualStrings("ephemeral", objStr(sys_block.get("cache_control").?.object, "type"));

    const tools = doc.object.get("tools").?.array;
    try std.testing.expectEqualStrings("ephemeral", objStr(tools.items[0].object.get("cache_control").?.object, "type"));

    const msgs = doc.object.get("messages").?.array;
    try std.testing.expectEqual(@as(usize, 2), msgs.items.len);
    const last_content = msgs.items[1].object.get("content").?.array;
    try std.testing.expectEqualStrings("ephemeral", objStr(last_content.items[last_content.items.len - 1].object.get("cache_control").?.object, "type"));

    var off = opts;
    off.prompt_caching = false;
    const plain = try buildBody(a, off, true);
    const plain_doc = try std.json.parseFromSliceLeaky(std.json.Value, a, plain, .{});
    try std.testing.expectEqualStrings("sys", objStr(plain_doc.object, "system"));
    try std.testing.expect(std.mem.indexOf(u8, plain, "cache_control") == null);
}
