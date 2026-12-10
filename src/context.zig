const std = @import("std");

/// A cheap estimate of how many tokens a request will cost. Providers report
/// the real number after the fact; this is for the moment before sending, when
/// the only question is "will this even fit". Four characters per token is the
/// usual rule of thumb for English and code, and JSON and punctuation run
/// denser, so the estimate leans generous on purpose.
pub fn textTokens(text: []const u8) usize {
    if (text.len == 0) return 0;
    return (text.len + 3) / 4;
}

/// An image costs roughly this much whatever its size once it is tokenised.
pub const per_image: usize = 1_200;
/// Every message carries a few tokens of framing on the wire.
const per_item: usize = 4;

fn jsonText(v: std.json.Value) []const u8 {
    return switch (v) {
        .string => |s| s,
        else => "",
    };
}

fn valueTokens(v: std.json.Value) usize {
    return switch (v) {
        .string => |s| textTokens(s),
        .array => |arr| blk: {
            var total: usize = 0;
            for (arr.items) |part| {
                if (part != .object) {
                    total += textTokens(jsonText(part));
                    continue;
                }
                const kind = if (part.object.get("type")) |t| jsonText(t) else "";
                if (std.mem.eql(u8, kind, "input_image") or std.mem.eql(u8, kind, "image_url") or
                    std.mem.eql(u8, kind, "image"))
                {
                    total += per_image;
                } else if (part.object.get("text")) |t| {
                    total += textTokens(jsonText(t));
                }
            }
            break :blk total;
        },
        .object => |obj| blk: {
            if (obj.get("text")) |t| break :blk textTokens(jsonText(t));
            break :blk 0;
        },
        else => 0,
    };
}

/// Tokens for one transcript item: its text, any tool call it carries.
pub fn itemTokens(item: std.json.Value) usize {
    if (item != .object) return 0;
    const obj = item.object;
    var total: usize = per_item;
    if (obj.get("content")) |c| total += valueTokens(c);
    if (obj.get("tool_calls")) |calls| {
        if (calls == .array) {
            for (calls.array.items) |call| {
                if (call != .object) continue;
                total += per_item;
                const f = call.object.get("function") orelse continue;
                if (f != .object) continue;
                if (f.object.get("name")) |n| total += textTokens(jsonText(n));
                if (f.object.get("arguments")) |ar| total += textTokens(jsonText(ar));
            }
        }
    }
    return total;
}

/// Works on both a std.json.Array and the managed list the transcript keeps,
/// since both expose an `items` slice.
pub fn itemsTokens(items: anytype) usize {
    var total: usize = 0;
    for (items.items) |item| total += itemTokens(item);
    return total;
}

/// What a request is expected to weigh: the transcript plus the system prompt,
/// which is sent with every call and can be a few thousand tokens on its own.
pub fn requestTokens(items: anytype, system_prompt: []const u8) usize {
    return itemsTokens(items) + textTokens(system_prompt) + per_item;
}

fn hasIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var ok = true;
        for (needle, 0..) |c, k| {
            if (std.ascii.toLower(haystack[i + k]) != std.ascii.toLower(c)) {
                ok = false;
                break;
            }
        }
        if (ok) return true;
    }
    return false;
}

/// The context window a model is normally sold with, guessed from its name.
/// An unknown model returns 0, which means "no opinion" and turns the headroom
/// warning off rather than guessing wrong.
pub fn windowFor(model: []const u8) usize {
    if (hasIgnoreCase(model, "claude")) return 200_000;
    if (hasIgnoreCase(model, "gemini")) return 1_000_000;
    if (hasIgnoreCase(model, "deepseek")) return 128_000;
    if (hasIgnoreCase(model, "gpt") or hasIgnoreCase(model, "o1") or hasIgnoreCase(model, "o3")) return 128_000;
    if (hasIgnoreCase(model, "qwen") or hasIgnoreCase(model, "kimi") or hasIgnoreCase(model, "glm")) return 128_000;
    return 0;
}

/// How full the window is, as a whole percent. Saturates at 100 so a badly
/// oversized request does not print 340%.
pub fn percentUsed(tokens: usize, window: usize) u32 {
    if (window == 0) return 0;
    const p = tokens * 100 / window;
    return @intCast(@min(p, 100));
}

/// "980", "12.4k", "1.02M" - short enough for one line of the REPL.
pub fn humanTokens(buf: []u8, n: usize) []const u8 {
    if (n < 1_000) return std.fmt.bufPrint(buf, "{d}", .{n}) catch "?";
    if (n < 1_000_000) {
        const k = @as(f64, @floatFromInt(n)) / 1_000.0;
        return std.fmt.bufPrint(buf, "{d:.1}k", .{k}) catch "?";
    }
    const m = @as(f64, @floatFromInt(n)) / 1_000_000.0;
    return std.fmt.bufPrint(buf, "{d:.2}M", .{m}) catch "?";
}

test "text tokens grow with the text" {
    try std.testing.expectEqual(@as(usize, 0), textTokens(""));
    try std.testing.expectEqual(@as(usize, 1), textTokens("abc"));
    try std.testing.expectEqual(@as(usize, 1), textTokens("abcd"));
    try std.testing.expectEqual(@as(usize, 2), textTokens("abcde"));
}

test "transcript items count text, tool calls and images" {
    const alloc = std.testing.allocator;
    const raw =
        \\{"items":[
        \\  {"role":"user","content":[{"type":"input_text","text":"hello there"}]},
        \\  {"role":"assistant","content":null,"tool_calls":[{"id":"1","function":{"name":"bash","arguments":"{\"command\":\"ls\"}"}}]},
        \\  {"role":"tool","tool_call_id":"1","content":"a.txt\nb.txt\n"},
        \\  {"role":"user","content":[{"type":"input_text","text":"what is this?"},{"type":"input_image","image_url":"data:image/png;base64,xx"}]}
        \\]}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, raw, .{});
    defer parsed.deinit();
    const items = parsed.value.object.get("items").?.array;
    const total = itemsTokens(items);
    // Text plus framing for four messages, one tool call, and one image.
    try std.testing.expect(total >= per_image);
    try std.testing.expect(total < per_image * 3);
    try std.testing.expect(itemTokens(items.items[2]) > 0);
}

test "the window is guessed from the model name and unknown stays zero" {
    try std.testing.expectEqual(@as(usize, 128_000), windowFor("deepseek-chat"));
    try std.testing.expectEqual(@as(usize, 200_000), windowFor("claude-sonnet-4-5"));
    try std.testing.expectEqual(@as(usize, 0), windowFor("some-local-model"));
}

test "percent used saturates and human tokens stay short" {
    try std.testing.expectEqual(@as(u32, 50), percentUsed(64_000, 128_000));
    try std.testing.expectEqual(@as(u32, 100), percentUsed(500_000, 128_000));
    try std.testing.expectEqual(@as(u32, 0), percentUsed(5, 0));
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("980", humanTokens(&buf, 980));
    try std.testing.expectEqualStrings("12.4k", humanTokens(&buf, 12_400));
    try std.testing.expectEqualStrings("1.05M", humanTokens(&buf, 1_050_000));
}
