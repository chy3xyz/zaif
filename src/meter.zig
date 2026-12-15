//! FreeHand-style meter: token/cost accounting and the per-turn status line.
//! Pricing table is a verbatim port of FreeHand agent.py PRICING
//! (input, cached_input, output) USD per million tokens. Cost of unknown
//! models is reported as "unknown" instead of a number.

const std = @import("std");
const Io = std.Io;

pub const Entry = struct {
    input: f64,
    cached: f64,
    out: f64,
};

// (input, cached, cache_write, output) USD per million tokens, from FreeHand
// agent.py:101-150. cache_write is unused by openai-chat usage reporting.
const table = [_]struct { name: []const u8, e: Entry }{
    .{ .name = "gpt-6-astra", .e = .{ .input = 10, .cached = 1, .out = 12.50 } },
    .{ .name = "gpt-6.2-astra", .e = .{ .input = 8, .cached = 0.40, .out = 10 } },
    .{ .name = "gpt-6.2-sol", .e = .{ .input = 2, .cached = 0.10, .out = 2.50 } },
    .{ .name = "gpt-6.1-sol", .e = .{ .input = 2, .cached = 0.10, .out = 2.50 } },
    .{ .name = "gpt-6.1-terra", .e = .{ .input = 1, .cached = 0.05, .out = 1.25 } },
    .{ .name = "gpt-6-sol", .e = .{ .input = 2, .cached = 0.20, .out = 2.50 } },
    .{ .name = "gpt-6-luna", .e = .{ .input = 0.10, .cached = 0.01, .out = 0.125 } },
    .{ .name = "gpt-5.6-sol", .e = .{ .input = 4, .cached = 0.40, .out = 5 } },
    .{ .name = "gpt-5.6-terra", .e = .{ .input = 2, .cached = 0.20, .out = 2.50 } },
    .{ .name = "gpt-5.6-luna", .e = .{ .input = 0.20, .cached = 0.02, .out = 0.25 } },
    .{ .name = "claude-fable-5-2", .e = .{ .input = 8, .cached = 0.20, .out = 10 } },
    .{ .name = "claude-fable-5-1", .e = .{ .input = 10, .cached = 0.25, .out = 12.50 } },
    .{ .name = "claude-fable-5", .e = .{ .input = 10, .cached = 1, .out = 12.50 } },
    .{ .name = "claude-opus-5-5", .e = .{ .input = 4, .cached = 0.20, .out = 5 } },
    .{ .name = "claude-opus-5", .e = .{ .input = 5, .cached = 0.50, .out = 6.25 } },
    .{ .name = "claude-sonnet-5-5", .e = .{ .input = 2, .cached = 0.20, .out = 2.50 } },
    .{ .name = "claude-haiku-5-5", .e = .{ .input = 0.10, .cached = 0.01, .out = 0.125 } },
    .{ .name = "claude-haiku-4-5", .e = .{ .input = 1, .cached = 0.10, .out = 1.25 } },
    .{ .name = "claude-sonnet-4-5", .e = .{ .input = 3, .cached = 0.30, .out = 3.75 } },
    .{ .name = "claude-opus-4-5", .e = .{ .input = 5, .cached = 0.50, .out = 6.25 } },
    .{ .name = "gemini-4-neon", .e = .{ .input = 3.00, .cached = 0.15, .out = 15.00 } },
    .{ .name = "gemini-2.5-pro", .e = .{ .input = 1.25, .cached = 0.125, .out = 10 } },
    .{ .name = "gemini-2.5-flash", .e = .{ .input = 0.30, .cached = 0.03, .out = 2.50 } },
    .{ .name = "deepseek-v4-pro", .e = .{ .input = 0.66, .cached = 0.022, .out = 1.98 } },
    .{ .name = "deepseek-flash", .e = .{ .input = 0.28, .cached = 0.028, .out = 0.42 } },
    .{ .name = "deepseek-chat", .e = .{ .input = 0.28, .cached = 0.028, .out = 0.42 } },
    .{ .name = "deepseek-reasoner", .e = .{ .input = 0.66, .cached = 0.022, .out = 1.98 } },
    .{ .name = "kimi-k3", .e = .{ .input = 2.00, .cached = 0.20, .out = 10.00 } },
    .{ .name = "kimi-k2.6", .e = .{ .input = 0.60, .cached = 0.10, .out = 3.00 } },
    .{ .name = "qwen3.8-max", .e = .{ .input = 2.00, .cached = 0.25, .out = 6.00 } },
    .{ .name = "glm-5.3", .e = .{ .input = 1.40, .cached = 0.26, .out = 4.40 } },
    .{ .name = "glm-5", .e = .{ .input = 1.00, .cached = 0.20, .out = 3.20 } },
    .{ .name = "glm-4.7", .e = .{ .input = 0.60, .cached = 0.11, .out = 2.20 } },
    .{ .name = "minimax-m3", .e = .{ .input = 0.30, .cached = 0.06, .out = 1.20 } },
    .{ .name = "grok-4", .e = .{ .input = 3.00, .cached = 0.75, .out = 15.00 } },
    .{ .name = "grok-4.7", .e = .{ .input = 2.00, .cached = 0.50, .out = 6.00 } },
    .{ .name = "gpt-oss-120b", .e = .{ .input = 0.15, .cached = 0.075, .out = 0.60 } },
    .{ .name = "mistral-large-4", .e = .{ .input = 0.70, .cached = 0.07, .out = 2.10 } },
};

/// base_model(): strip "provider@" prefix and path/qualifier suffixes.
pub fn baseModel(alloc: std.mem.Allocator, model: []const u8) ![]const u8 {
    var name = model;
    if (std.mem.indexOfScalar(u8, name, '@')) |at| name = name[at + 1 ..];
    if (std.mem.lastIndexOfScalar(u8, name, '/')) |slash| name = name[slash + 1 ..];
    if (std.mem.indexOfScalar(u8, name, ':')) |colon| name = name[0..colon];
    const lower = try std.ascii.allocLowerString(alloc, name);
    return lower;
}

/// Direct PRICING hit, else longest "-suffix" family match
/// (e.g. "glm-5.3-flash" -> "glm-5.3"). Returns null when unknown.
pub fn pricingFor(model: []const u8) ?Entry {
    for (table) |row| {
        if (std.mem.eql(u8, model, row.name)) return row.e;
    }
    var best: ?Entry = null;
    var best_len: usize = 0;
    for (table) |row| {
        if (model.len < row.name.len + 1) continue;
        const start = model.len - row.name.len - 1;
        if (model[start] == '-' and std.mem.eql(u8, model[start + 1 ..], row.name) and row.name.len + 1 > best_len) {
            best = row.e;
            best_len = row.name.len + 1;
        }
    }
    return best;
}

pub const Usage = struct {
    input_tokens: u64 = 0,
    cached_tokens: u64 = 0,
    output_tokens: u64 = 0,
    /// Cost of this single call in USD.
    cost_usd: f64 = 0,
    cost_known: bool = true,
};

/// Price of a call in USD per million tokens: `override` (the config's
/// prices_usd_per_mtok) wins over the table. Null when neither knows.
pub fn priceFor(model: []const u8, override: ?[3]f64) ?Entry {
    if (override) |o| {
        if (o[0] > 0 and o[2] > 0) return .{ .input = o[0], .cached = o[1], .out = o[2] };
    }
    return pricingFor(model);
}

pub fn costFor(model: []const u8, u: Usage, override: ?[3]f64) Usage {
    const p = priceFor(model, override) orelse {
        var out = u;
        out.cost_known = false;
        return out;
    };
    var out = u;
    const billed_in: u64 = u.input_tokens -| @min(u.input_tokens, u.cached_tokens);
    out.cost_usd =
        @as(f64, @floatFromInt(billed_in)) * p.input / 1_000_000.0 +
        @as(f64, @floatFromInt(u.cached_tokens)) * p.cached / 1_000_000.0 +
        @as(f64, @floatFromInt(u.output_tokens)) * p.out / 1_000_000.0;
    out.cost_known = true;
    return out;
}

/// Very rough token estimate used before the first real usage reading:
/// ~4 characters per token plus a fixed per-item overhead.
pub fn estimateTokens(items: std.json.Array) i64 {
    var total: i64 = 0;
    for (items.items) |*it| total += itemChars(it) / 4 + 12;
    return total;
}

pub fn itemChars(v: *const std.json.Value) i64 {
    return switch (v.*) {
        .string => |s| @intCast(s.len),
        .integer => 8,
        .float => 8,
        .number_string => |s| @intCast(s.len),
        .bool => 4,
        .null => 4,
        .array => |a| blk: {
            var n: i64 = 2;
            for (a.items) |*x| n += itemChars(x);
            break :blk n;
        },
        .object => |o| blk: {
            var n: i64 = 2;
            var it = o.iterator();
            while (it.next()) |kv| {
                n += @intCast(kv.key_ptr.*.len + 4);
                n += itemChars(kv.value_ptr);
            }
            break :blk n;
        },
    };
}

/// Thousands-separated number, e.g. 1,234,567.
pub fn fmtThousands(buf: []u8, n: u64) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    if (n < 1000) {
        w.print("{d}", .{n}) catch return buf[0..0];
        return w.buffered();
    }
    var groups: [8]u16 = undefined;
    var count: usize = 0;
    var rest = n;
    while (rest > 0) : (count += 1) {
        groups[count] = @intCast(rest % 1000);
        rest /= 1000;
    }
    w.print("{d}", .{groups[count - 1]}) catch return buf[0..0];
    var i = count - 1;
    while (i > 0) : (i -= 1) {
        w.print(",{d:0>3}", .{groups[i - 1]}) catch return buf[0..0];
    }
    return w.buffered();
}

/// "[harness] turn N | context {tokens:,} tokens | total in {..:,}
/// (cached {..:,}) out {..:,} | $C.CC | M.M min elapsed"
pub fn statusLine(buf: []u8, turn: u32, last_context_tokens: i64, in_tok: u64, cached: u64, out_tok: u64, cost_usd: f64, cost_known: bool, elapsed_min: f64) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    w.print("[harness] turn {d} | ", .{turn}) catch return buf[0..0];
    if (last_context_tokens > 0) {
        w.print("context {d} tokens | ", .{last_context_tokens}) catch {};
    } else {
        w.writeAll("context ~ tokens | ") catch {};
    }
    var b1: [32]u8 = undefined;
    var b2: [32]u8 = undefined;
    var b3: [32]u8 = undefined;
    w.print("total in {s} (cached {s}) out {s} | ", .{ fmtThousands(&b1, in_tok), fmtThousands(&b2, cached), fmtThousands(&b3, out_tok) }) catch {};
    if (cost_known) {
        // Sub-cent runs are common with cheap models; two decimals would print $0.00.
        if (cost_usd > 0 and cost_usd < 0.01) {
            w.print("$" ++ "{d:.4} | ", .{cost_usd}) catch {};
        } else {
            w.print("$" ++ "{d:.2} | ", .{cost_usd}) catch {};
        }
    } else {
        w.writeAll("cost n/a | ") catch {};
    }
    w.print("{d:.1} min elapsed", .{elapsed_min}) catch {};
    return w.buffered();
}

test "status line carries turn, thousands and cost" {
    var buf: [512]u8 = undefined;
    const line = statusLine(&buf, 3, 1234, 1500, 800, 200, 0.0123, true, 0.5);
    try std.testing.expect(std.mem.indexOf(u8, line, "turn 3") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "1,500") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "$0.01") != null);
    const unknown = statusLine(&buf, 1, 10, 10, 0, 5, 0, false, 0.1);
    try std.testing.expect(std.mem.indexOf(u8, unknown, "cost n/a") != null);
    const tiny = statusLine(&buf, 1, 10, 100, 0, 5, 0.0007, true, 0.1);
    try std.testing.expect(std.mem.indexOf(u8, tiny, "$0.0007") != null);
}

test "a configured price prices a model the table does not know" {
    const usage: Usage = .{ .input_tokens = 1_000_000, .cached_tokens = 0, .output_tokens = 1_000_000 };
    // Unknown model with no override: cost stays unknown.
    try std.testing.expect(!costFor("my-local-7b", usage, null).cost_known);
    // [input, cached input, output] per million tokens.
    const with_override = costFor("my-local-7b", usage, .{ 1.0, 0.1, 2.0 });
    try std.testing.expect(with_override.cost_known);
    try std.testing.expectApproxEqAbs(@as(f64, 3.0), with_override.cost_usd, 1e-9);
    // A zero-priced input means the price is not known, not free.
    try std.testing.expect(!costFor("my-local-7b", usage, .{ 0, 0, 0 }).cost_known);
    try std.testing.expect(!costFor("my-local-7b", usage, .{ 0, 0.1, 2.0 }).cost_known);
    // A known model still costs something without an override.
    const known = costFor("gpt-6-astra", usage, null);
    try std.testing.expect(known.cost_known);
    try std.testing.expect(known.cost_usd > 0);
}
