//! Context pressure: eliding old tool output, trimming the oldest turns on a
//! context overflow, and the repeat guard's stable output signature.

const std = @import("std");
const Io = std.Io;
const config = @import("../config.zig");
const context = @import("../context.zig");
const provider = @import("../provider.zig");
const session = @import("../session.zig");
const types = @import("ctx.zig");
const output = @import("output.zig");
const transcript = @import("transcript.zig");

const Config = config.Config;
const Paths = session.Paths;
const Agent = types.Agent;
const stderrPrint = output.stderrPrint;
const saveTranscript = transcript.saveTranscript;

/// Replace long tool outputs that sit before the last N assistant turns with a
/// one-line note. The transcript on disk keeps everything (the model can still
/// read or edit it); only the request payload shrinks, which is where the money
/// goes in a long run. 0 turns means off.
const ELIDE_MIN_CHARS = 400;
const ELIDE_HEAD = 400;
const ELIDE_TAIL = 300;

/// Keep the head and tail of an old output: the model usually needs the shape of
/// it, not every line, and a placeholder with no content only makes it re-run the
/// command.
fn elidedText(alloc: std.mem.Allocator, text: []const u8) ![]const u8 {
    const head = @min(text.len, ELIDE_HEAD);
    const tail = @min(text.len - head, ELIDE_TAIL);
    return try std.fmt.allocPrint(alloc, "{s}\n[harness] {d} chars elided to save context; re-run the command if you need the middle.\n{s}", .{
        text[0..head],
        text.len - head - tail,
        text[text.len - tail ..],
    });
}

fn itemRole(value: std.json.Value) ?[]const u8 {
    if (value != .object) return null;
    const v = value.object.get("role") orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

pub fn compactItems(alloc: std.mem.Allocator, items: std.json.Array, keep_turns: u32) !std.json.Array {
    var assistant_total: usize = 0;
    for (items.items) |it| {
        if (itemRole(it)) |role| {
            if (std.mem.eql(u8, role, "assistant")) assistant_total += 1;
        }
    }
    if (assistant_total <= keep_turns) return items;
    const cutoff = assistant_total - keep_turns;
    var out = std.json.Array.init(alloc);
    var seen: usize = 0;
    for (items.items) |it| {
        const role = itemRole(it) orelse "";
        if (std.mem.eql(u8, role, "assistant")) seen += 1;
        const old = seen <= cutoff;
        if (old and std.mem.eql(u8, role, "tool")) {
            const content = it.object.get("content") orelse {
                try out.append(it);
                continue;
            };
            const text = switch (content) {
                .string => |s| s,
                else => "",
            };
            if (text.len <= ELIDE_MIN_CHARS) {
                try out.append(it);
                continue;
            }
            var om: std.json.ObjectMap = .{};
            try om.put(alloc, "role", .{ .string = "tool" });
            if (it.object.get("tool_call_id")) |id| try om.put(alloc, "tool_call_id", id);
            try om.put(alloc, "content", .{ .string = try elidedText(alloc, text) });
            try out.append(.{ .object = om });
            continue;
        }
        try out.append(it);
    }
    return out;
}

fn countRole(items: std.json.Array, name: []const u8) usize {
    var n: usize = 0;
    for (items.items) |it| {
        if (itemRole(it)) |r| {
            if (std.mem.eql(u8, r, name)) n += 1;
        }
    }
    return n;
}

/// Does this rejection body say the request was longer than the model's context
/// window? The wording differs per provider ("maximum context length is 8192
/// tokens", "prompt is too long"), so the check looks for the theme rather than
/// one phrasing.
fn looksLikeContextOverflow(body: []const u8) bool {
    if (!provider.containsIgnoreCase(body, "context") and
        !provider.containsIgnoreCase(body, "prompt is too long")) return false;
    return provider.containsIgnoreCase(body, "length") or
        provider.containsIgnoreCase(body, "window") or
        provider.containsIgnoreCase(body, "too long") or
        provider.containsIgnoreCase(body, "tokens");
}

/// How many user messages to keep: half of them, at least two, so an overflow
/// near the start of a session does not throw away the task itself.
fn keepUserOnOverflow(user_total: usize) usize {
    return @max(@as(usize, 2), user_total / 2);
}

/// Put the note in front of the first kept user message rather than adding an
/// item of its own: provider APIs want user and assistant turns to alternate,
/// and the kept message keeps its images when the content is a part list.
fn prefixNote(alloc: std.mem.Allocator, item: *std.json.Value, note: []const u8) !void {
    if (item.* != .object) return;
    const content = item.object.get("content") orelse {
        try item.object.put(alloc, "content", .{ .string = note });
        return;
    };
    switch (content) {
        .string => |s| {
            const text = if (s.len == 0) note else try std.fmt.allocPrint(alloc, "{s}\n\n{s}", .{ note, s });
            try item.object.put(alloc, "content", .{ .string = text });
        },
        .array => |arr| {
            var parts = std.json.Array.init(alloc);
            var om: std.json.ObjectMap = .{};
            try om.put(alloc, "type", .{ .string = "input_text" });
            try om.put(alloc, "text", .{ .string = note });
            try parts.append(.{ .object = om });
            for (arr.items) |p| try parts.append(p);
            try item.object.put(alloc, "content", .{ .array = parts });
        },
        else => {},
    }
}

/// Keep the newest keep_user messages and everything after the earliest kept
/// one, so the cut lands on a user boundary and no tool result loses the
/// tool_call that produced it.
fn trimOldTurns(alloc: std.mem.Allocator, items: std.json.Array, keep_user: usize, note: []const u8) !std.json.Array {
    const user_total = countRole(items, "user");
    if (user_total <= keep_user) return items;
    const cut_before = user_total - keep_user + 1; // 1-based index of the first kept
    var seen: usize = 0;
    var start: usize = 0;
    for (items.items, 0..) |it, i| {
        if (itemRole(it)) |r| {
            if (std.mem.eql(u8, r, "user")) {
                seen += 1;
                if (seen == cut_before) {
                    start = i;
                    break;
                }
            }
        }
    }
    var out = std.json.Array.init(alloc);
    var first = items.items[start];
    try prefixNote(alloc, &first, note);
    try out.append(first);
    for (items.items[start + 1 ..]) |it| try out.append(it);
    return out;
}

/// Shrink an oversized payload and retry. Returns how many items were dropped,
/// 0 when this is not a context overflow or there is nothing left to drop.
pub fn shrinkForContextOverflow(alloc: std.mem.Allocator, io: Io, ag: *Agent, paths: Paths, body: []const u8, attempts: u32) !usize {
    if (attempts >= 2) return 0;
    if (!looksLikeContextOverflow(body)) return 0;
    const user_total = countRole(ag.items, "user");
    const keep = keepUserOnOverflow(user_total);
    if (user_total <= keep) return 0;

    // The transcript on disk is the model's memory: dropping lines from it is
    // the one edit it cannot take back itself, so keep a copy first.
    const backup = try std.fmt.allocPrint(alloc, "{s}/state/trim-{d}.json", .{ paths.dir, ag.meta.turn });
    if (Io.Dir.cwd().readFileAlloc(io, paths.transcript, alloc, .limited(1 << 30))) |raw| {
        Io.Dir.cwd().writeFile(io, .{ .sub_path = backup, .data = raw, .flags = .{ .permissions = config.file_permissions } }) catch {};
    } else |_| {}

    const note = try std.fmt.allocPrint(alloc, "[harness] the request was longer than this model's context window, so the oldest messages were dropped from it (a copy is at state/trim-{d}.json).", .{ag.meta.turn});
    const old_len = ag.items.items.len;
    // The trimmed array becomes the transcript, so it belongs to the transcript
    // arena: ordinary allocator memory would leak and the next append would mix
    // two owners.
    ag.items = try trimOldTurns(ag.ta.allocator(), ag.items, keep, note);
    const dropped = old_len - ag.items.items.len;
    try saveTranscript(ag, alloc, io);
    stderrPrint("zaif: the model refused the request as too long; dropped {d} of {d} messages and retrying (copy: {s})\n", .{ dropped, old_len, backup });
    return dropped;
}

/// Compaction is a pressure valve, not a schedule: it runs once the last
/// request already used more than compact_over_tokens, or more than
/// compact_at_window_fraction of the context window, so short runs are never
/// touched and the cost of eliding is paid only where context is the problem.
/// Either trigger at 0 turns that trigger off; an unknown window disables the
/// share trigger.
pub fn shouldCompact(cfg: Config, context_tokens: i64, window: usize) bool {
    if (context_tokens <= 0) return false;
    if (cfg.compact_over_tokens != 0 and context_tokens > @as(i64, @intCast(cfg.compact_over_tokens))) return true;
    if (cfg.compact_at_window_fraction > 0 and window > 0) {
        const threshold = @as(f64, @floatFromInt(window)) * cfg.compact_at_window_fraction;
        return @as(f64, @floatFromInt(context_tokens)) > threshold;
    }
    return false;
}

/// The part of a tool result that says something: everything but the trailing
/// "[exit N]" line (older transcripts used "[exit N, 0.1s]"), whose duration
/// wobbles between runs and would make two identical outputs look different to
/// the repeat guard.
pub fn stableOutput(text: []const u8) []const u8 {
    if (std.mem.startsWith(u8, text, "[exit ")) return "";
    if (std.mem.lastIndexOf(u8, text, "\n[exit ")) |i| return text[0..i];
    return text;
}

/// How much context this session is assumed to have: the configured number,
/// else what the model's name implies. Null means "no opinion", which keeps
/// the headroom warning quiet for models we know nothing about.
pub fn contextWindow(cfg: Config) ?usize {
    if (cfg.context_window > 0) return cfg.context_window;
    const guess = context.windowFor(cfg.model);
    if (guess == 0) return null;
    return guess;
}

test "compaction elides only old, long tool outputs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const H = struct {
        fn item(alloc: std.mem.Allocator, role: []const u8, content: []const u8, id: ?[]const u8) !std.json.Value {
            var om: std.json.ObjectMap = .{};
            try om.put(alloc, "role", .{ .string = role });
            try om.put(alloc, "content", .{ .string = content });
            if (id) |x| try om.put(alloc, "tool_call_id", .{ .string = x });
            return .{ .object = om };
        }
    };

    const long = try a.alloc(u8, ELIDE_MIN_CHARS + 10);
    @memset(long, 'x');
    const short = "tiny";

    var items = std.json.Array.init(a);
    try items.append(try H.item(a, "user", "task", null));
    try items.append(try H.item(a, "assistant", "", "c1"));
    try items.append(try H.item(a, "tool", long, "c1"));
    try items.append(try H.item(a, "tool", short, "c2"));
    try items.append(try H.item(a, "assistant", "working", "c3"));
    try items.append(try H.item(a, "tool", long, "c3"));

    const compacted = try compactItems(a, items, 1);
    try std.testing.expectEqual(items.items.len, compacted.items.len);

    const first_tool = compacted.items[2].object.get("content").?.string;
    const short_tool = compacted.items[3].object.get("content").?.string;
    const recent_tool = compacted.items[5].object.get("content").?.string;
    try std.testing.expect(std.mem.startsWith(u8, first_tool, long[0..ELIDE_HEAD]));
    try std.testing.expect(std.mem.indexOf(u8, first_tool, "elided to save context") != null);
    try std.testing.expectEqualStrings(short, short_tool);
    try std.testing.expectEqual(long.len, recent_tool.len);

    const untouched = try compactItems(a, items, 10);
    try std.testing.expectEqual(long.len, untouched.items[2].object.get("content").?.string.len);
}

test "compaction triggers on context pressure only" {
    try std.testing.expect(!shouldCompact(.{}, 1_000_000, 200_000));
    try std.testing.expect(!shouldCompact(.{ .compact_over_tokens = 10_000 }, 9_999, 200_000));
    try std.testing.expect(shouldCompact(.{ .compact_over_tokens = 10_000 }, 10_001, 200_000));
    try std.testing.expect(!shouldCompact(.{ .compact_over_tokens = 10_000 }, 0, 200_000));

    // The share trigger needs a known window.
    try std.testing.expect(!shouldCompact(.{ .compact_at_window_fraction = 0.6 }, 130_000, 0));
    try std.testing.expect(!shouldCompact(.{ .compact_at_window_fraction = 0.6 }, 100_000, 200_000));
    try std.testing.expect(shouldCompact(.{ .compact_at_window_fraction = 0.6 }, 130_000, 200_000));
}

test "compaction cuts the estimated context of old tool output" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const long = try a.alloc(u8, 20_000);
    @memset(long, 'x');

    var items = std.json.Array.init(a);
    for (0..6) |_| {
        var assistant: std.json.ObjectMap = .{};
        try assistant.put(a, "role", .{ .string = "assistant" });
        try assistant.put(a, "content", .{ .string = "" });
        try items.append(.{ .object = assistant });
        var tool: std.json.ObjectMap = .{};
        try tool.put(a, "role", .{ .string = "tool" });
        try tool.put(a, "content", .{ .string = long });
        try items.append(.{ .object = tool });
    }

    const before = context.itemsTokens(items);
    const compacted = try compactItems(a, items, 3);
    const after = context.itemsTokens(compacted);

    // Three of six tool outputs are elided, each 20000 chars down to a 700-char
    // head and tail, so the estimate drops by about half: the number that makes
    // the default worth revisiting.
    try std.testing.expect(after * 3 < before * 2);
}

fn testItem(a: std.mem.Allocator, role: []const u8, content: []const u8) !std.json.Value {
    var om: std.json.ObjectMap = .{};
    try om.put(a, "role", .{ .string = role });
    try om.put(a, "content", .{ .string = content });
    return .{ .object = om };
}

test "an oversized transcript keeps its newest turns whole" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var items = std.json.Array.init(a);
    try items.append(try testItem(a, "user", "first task"));
    try items.append(try testItem(a, "assistant", "one"));
    try items.append(try testItem(a, "user", "second task"));
    try items.append(try testItem(a, "assistant", "two"));
    try items.append(try testItem(a, "user", "third task"));
    try items.append(try testItem(a, "assistant", "three"));
    try items.append(try testItem(a, "user", "fourth task"));
    try items.append(try testItem(a, "assistant", "four"));

    const trimmed = try trimOldTurns(a, items, 2, "NOTE");
    try std.testing.expectEqual(@as(usize, 4), trimmed.items.len);
    const first_role = trimmed.items[0].object.get("role").?.string;
    const first_text = trimmed.items[0].object.get("content").?.string;
    try std.testing.expectEqualStrings("user", first_role);
    try std.testing.expect(std.mem.startsWith(u8, first_text, "NOTE\n\n"));
    try std.testing.expect(std.mem.indexOf(u8, first_text, "third task") != null);
    try std.testing.expectEqualStrings("assistant", trimmed.items[1].object.get("role").?.string);
    // The dropped turns are really gone, not merely noted.
    try std.testing.expect(std.mem.indexOf(u8, first_text, "first task") == null);
}

test "a transcript short enough to fit is left alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var items = std.json.Array.init(a);
    try items.append(try testItem(a, "user", "the task"));
    try items.append(try testItem(a, "assistant", "an answer"));
    const same = try trimOldTurns(a, items, 4, "NOTE");
    try std.testing.expectEqual(items.items.len, same.items.len);
    try std.testing.expectEqualStrings("the task", same.items[0].object.get("content").?.string);
}

test "the exit line is not part of a tool result's identity" {
    try std.testing.expectEqualStrings("same", stableOutput("same\n[exit 0, 0.1s]"));
    try std.testing.expectEqualStrings("", stableOutput("[exit 1, 0.0s]"));
    try std.testing.expectEqualStrings("same", stableOutput("same\n[exit 0]"));
    // The marker is written last, so whatever follows it is not result text.
    try std.testing.expectEqualStrings("a", stableOutput("a\n[exit 0, 0.0s]\nb"));
}

test "a context overflow is recognised in both providers' words" {
    try std.testing.expect(looksLikeContextOverflow("This model's maximum context length is 8192 tokens"));
    try std.testing.expect(looksLikeContextOverflow("prompt is too long: 210000 tokens > 200000 maximum"));
    try std.testing.expect(!looksLikeContextOverflow("invalid api key"));
    try std.testing.expect(!looksLikeContextOverflow("the image is too large"));
}
