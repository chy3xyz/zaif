//! Token and origin checks for the in-repo web gateway.
//!
//! The gateway hands out one token per session. A browser sends it in the
//! "token" query parameter of the WebSocket URL and of the preflight
//! request. Comparisons are constant time, so a wrong token cannot be
//! discovered one byte at a time.

const std = @import("std");

/// Longest token we accept from a query string. Real tokens are 64 hex
/// characters; the limit keeps a hostile client from filling a buffer.
pub const max_token_len: usize = 256;

/// Extract a query parameter, percent-decoded, into "out".
/// Returns null when the parameter is absent or does not fit in "out".
pub fn queryParam(query: []const u8, name: []const u8, out: []u8) ?[]const u8 {
    var rest = query;
    while (rest.len > 0) {
        const amp = std.mem.indexOfScalar(u8, rest, '&') orelse rest.len;
        const pair = rest[0..amp];
        rest = if (amp < rest.len) rest[amp + 1 ..] else rest[amp..];
        if (pair.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (!std.mem.eql(u8, pair[0..eq], name)) continue;
        return percentDecode(out, pair[eq + 1 ..]);
    }
    return null;
}

/// Percent-decode "input" into "out". Returns null when it does not fit.
pub fn percentDecode(out: []u8, input: []const u8) ?[]const u8 {
    var i: usize = 0;
    var o: usize = 0;
    while (i < input.len) {
        const c = input[i];
        if (c == '%' and i + 2 < input.len) {
            const hi = hexValue(input[i + 1]) orelse return null;
            const lo = hexValue(input[i + 2]) orelse return null;
            if (o >= out.len) return null;
            out[o] = hi * 16 + lo;
            o += 1;
            i += 3;
        } else {
            if (o >= out.len) return null;
            out[o] = c;
            o += 1;
            i += 1;
        }
    }
    return out[0..o];
}

fn hexValue(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

/// Constant-time comparison of two secrets of the same length.
pub fn secretsEqual(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var diff: u8 = 0;
    for (a, b) |x, y| diff |= x ^ y;
    return diff == 0;
}

/// Check the token a browser sent against the session token.
pub fn tokenAccepted(expected: []const u8, provided: ?[]const u8) bool {
    const p = provided orelse return false;
    if (expected.len == 0 or p.len == 0) return false;
    if (p.len > max_token_len) return false;
    return secretsEqual(expected, p);
}

/// True when a browser Origin header may talk to this gateway.
/// The origin host has to match the Host header the request came in on.
/// A missing Origin header is allowed: only browsers send one, and a
/// command line client has no origin to spoof.
pub fn originAllowed(origin: ?[]const u8, host: []const u8) bool {
    const o = origin orelse return true;
    if (o.len == 0) return true;
    const scheme_end = std.mem.indexOf(u8, o, "://") orelse return false;
    var host_part = o[scheme_end + 3 ..];
    if (std.mem.indexOfScalar(u8, host_part, '/')) |slash| host_part = host_part[0..slash];
    if (host_part.len == 0) return false;
    return std.ascii.eqlIgnoreCase(host_part, host);
}

// ===========================================================================
// Tests
// ===========================================================================

test "zaif web auth query parameter" {
    var buf: [64]u8 = undefined;
    const got = queryParam("token=abc&session=demo", "token", &buf).?;
    try std.testing.expectEqualStrings("abc", got);

    const missing = queryParam("token=abc", "session", &buf);
    try std.testing.expect(missing == null);

    // Percent escapes are decoded, so a token with odd characters survives.
    const decoded = queryParam("token=a%2Fb", "token", &buf).?;
    try std.testing.expectEqualStrings("a/b", decoded);

    // A value that does not fit is rejected instead of being truncated.
    var small: [2]u8 = undefined;
    try std.testing.expect(queryParam("token=abcdef", "token", &small) == null);
}

test "zaif web auth token comparison is exact" {
    try std.testing.expect(secretsEqual("abc", "abc"));
    try std.testing.expect(!secretsEqual("abc", "abd"));
    try std.testing.expect(!secretsEqual("abc", "ab"));
    try std.testing.expect(!secretsEqual("abc", ""));

    const token = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    try std.testing.expect(tokenAccepted(token, token));
    try std.testing.expect(!tokenAccepted(token, token[0..63]));
    try std.testing.expect(!tokenAccepted(token, null));
    try std.testing.expect(!tokenAccepted("", ""));
}

test "zaif web auth origin must match the host" {
    try std.testing.expect(originAllowed(null, "127.0.0.1:8080"));
    try std.testing.expect(originAllowed("http://127.0.0.1:8080", "127.0.0.1:8080"));
    try std.testing.expect(originAllowed("HTTP://127.0.0.1:8080", "127.0.0.1:8080"));
    try std.testing.expect(!originAllowed("http://evil.example", "127.0.0.1:8080"));
    try std.testing.expect(!originAllowed("http://127.0.0.1:9999", "127.0.0.1:8080"));
    try std.testing.expect(!originAllowed("not-a-url", "127.0.0.1:8080"));
}
