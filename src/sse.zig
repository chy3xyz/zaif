//! Shared SSE plumbing for the OpenAI-compatible and Anthropic clients.
//!
//! Both providers receive "data: <json>" lines. The JSON shape differs, so the
//! sink owns the buffering, line splitting, interrupt handling, delta
//! callbacks, tool-call accumulator and usage counters, and calls a
//! provider-specific dispatch function for every parsed object.

const std = @import("std");
const interrupt = @import("interrupt.zig");
const Io = std.Io;

/// Token counts as reported by the provider (see Reply.usage).
pub const Usage = struct {
    input_tokens: u64 = 0,
    cached_tokens: u64 = 0,
    output_tokens: u64 = 0,
};

/// Called with each reply-text fragment as it arrives from the API.
pub const DeltaCallback = *const fn (ctx: ?*anyopaque, delta: []const u8) void;

/// Deepest tool-call slot a streamed reply may address. A reply is model
/// output: an index of 10^12 used to grow the accumulator that far.
pub const max_tool_index: i64 = 63;

/// A streamed tool-call index, or null when it is not one this client uses
/// (not an integer, negative, or beyond max_tool_index).
pub fn toolIndex(v: std.json.Value) ?usize {
    if (v != .integer) return null;
    if (v.integer < 0 or v.integer > max_tool_index) return null;
    return @intCast(v.integer);
}

/// A model-reported token count. A negative number would trap the u64 cast and
/// would also inflate the meter, so it reads as zero.
pub fn usageCount(v: std.json.Value) u64 {
    if (v != .integer) return 0;
    return if (v.integer > 0) @intCast(v.integer) else 0;
}

pub fn objStr(obj: std.json.ObjectMap, key: []const u8) []const u8 {
    const v = obj.get(key) orelse return "";
    return switch (v) {
        .string => |s| s,
        else => "",
    };
}

pub fn intOf(obj: std.json.ObjectMap, key: []const u8) u64 {
    const v = obj.get(key) orelse return 0;
    return switch (v) {
        .integer => |n| if (n > 0) @as(u64, @intCast(n)) else 0,
        else => 0,
    };
}

/// Accumulated streamed tool call: id/name arrive once, arguments in pieces.
pub const ToolAcc = struct {
    id: std.ArrayListUnmanaged(u8) = .empty,
    name: std.ArrayListUnmanaged(u8) = .empty,
    args: std.ArrayListUnmanaged(u8) = .empty,
    set_id: bool = false,
    set_name: bool = false,
};

/// Parses one JSON object from a data: line. The provider keeps only the
/// fields it knows; unknown fields and events are ignored.
pub const DispatchFn = *const fn (*Sink, std.json.ObjectMap) anyerror!void;

/// SSE accumulator that is also an Io.Writer, so the HTTP client streams into
/// it directly. The caller owns the allocator and any arena it passes in.
pub const Sink = struct {
    alloc: std.mem.Allocator,
    /// Raw bytes received so far (also the error body on a non-2xx status).
    acc: std.ArrayListUnmanaged(u8) = .empty,
    line_pos: usize = 0,
    content: std.ArrayListUnmanaged(u8) = .empty,
    tool_acc: std.ArrayListUnmanaged(ToolAcc) = .empty,
    finish: std.ArrayListUnmanaged(u8) = .empty,
    usage: Usage = .{},
    usage_seen: bool = false,
    on_delta: ?DeltaCallback = null,
    on_ctx: ?*anyopaque = null,
    printed_delta: bool = false,
    dispatch: DispatchFn,
    interface: Io.Writer,

    pub fn appendDelta(s: *Sink, text: []const u8) void {
        s.content.appendSlice(s.alloc, text) catch return;
        if (s.on_delta) |cb| {
            s.printed_delta = true;
            cb(s.on_ctx, text);
        }
    }

    pub fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const s: *Sink = @fieldParentPtr("interface", w);
        // Ctrl+C ends a reply that is still arriving (see interrupt.zig).
        if (interrupt.requested()) return error.WriteFailed;
        s.consume(w.buffered()) catch return error.WriteFailed;
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            s.consume(bytes) catch return error.WriteFailed;
            n += bytes.len;
        }
        var j: usize = 0;
        while (j < splat) : (j += 1) {
            s.consume(data[data.len - 1]) catch return error.WriteFailed;
        }
        n += splat * data[data.len - 1].len;
        return n;
    }

    pub fn consume(s: *Sink, bytes: []const u8) !void {
        try s.acc.appendSlice(s.alloc, bytes);
        while (std.mem.indexOfScalarPos(u8, s.acc.items, s.line_pos, '\n')) |nl| {
            const line = s.acc.items[s.line_pos..nl];
            s.line_pos = nl + 1;
            s.handleLine(line) catch {};
        }
    }

    pub fn toolAt(s: *Sink, idx: usize) !*ToolAcc {
        while (s.tool_acc.items.len <= idx) try s.tool_acc.append(s.alloc, .{});
        return &s.tool_acc.items[idx];
    }

    fn handleLine(s: *Sink, raw_line: []const u8) !void {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (!std.mem.startsWith(u8, line, "data:")) return;
        const payload = std.mem.trim(u8, line["data:".len..], " \t");
        if (payload.len == 0) return;
        if (std.mem.eql(u8, payload, "[DONE]")) return;
        var parsed = std.json.parseFromSlice(std.json.Value, s.alloc, payload, .{}) catch return;
        defer parsed.deinit();
        const obj = switch (parsed.value) {
            .object => |o| o,
            else => return,
        };
        try s.dispatch(s, obj);
    }
};

fn collectText(s: *Sink, obj: std.json.ObjectMap) !void {
    s.appendDelta(objStr(obj, "txt"));
}

test "zaif sse splits data lines across writes and ignores DONE" {
    const a = std.testing.allocator;
    var vtable = Io.Writer.VTable{ .drain = Sink.drain };
    var sbuf: [0]u8 = .{};
    var sink = Sink{
        .alloc = a,
        .dispatch = collectText,
        .interface = .{ .vtable = &vtable, .buffer = &sbuf },
    };
    defer {
        sink.acc.deinit(a);
        sink.content.deinit(a);
        sink.tool_acc.deinit(a);
        sink.finish.deinit(a);
    }

    try sink.consume("data: {\"txt\":\"one\"}\n");
    try sink.consume("data: {\"txt\":\"tw");
    try sink.consume("o\"}\r\ndata: [DONE]\n");
    try sink.consume("data: not json\n");

    try std.testing.expectEqualStrings("onetwo", sink.content.items);
}

test "zaif sse toolAt grows to the requested index and reuses the slot" {
    const a = std.testing.allocator;
    var vtable = Io.Writer.VTable{ .drain = Sink.drain };
    var sbuf: [0]u8 = .{};
    var sink = Sink{
        .alloc = a,
        .dispatch = collectText,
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

    const second = try sink.toolAt(1);
    try second.name.appendSlice(a, "bash");
    try std.testing.expectEqual(@as(usize, 2), sink.tool_acc.items.len);
    const again = try sink.toolAt(1);
    try std.testing.expectEqualStrings("bash", again.name.items);
    try std.testing.expect(again == second);
}
