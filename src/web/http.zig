//! Minimal HTTP/1.1 request parsing and response writing for the in-repo
//! web gateway. No sockets, no keep-alive, no chunked bodies: the gateway only
//! needs GET/HEAD plus WebSocket upgrades, so the parser rejects everything it
//! cannot serve safely instead of guessing.

const std = @import("std");

pub const Method = enum { get, head, post, options };

pub const Request = struct {
    method: Method,
    /// Raw request target, e.g. /ws/web?token=...
    target: []const u8,
    /// Target before '?'.
    path: []const u8,
    /// Target after '?' (empty when absent).
    query: []const u8,
    /// End of the header block (start of the body).
    header_len: usize,
    /// HTTP/1.0 or HTTP/1.1.
    minor_version: u1,
};

pub const ParseError = error{
    Incomplete,
    BadRequest,
    UnsupportedMethod,
    UnsupportedVersion,
    HeaderTooLarge,
    DuplicateContentLength,
    UnsupportedTransferEncoding,
    BodyTooLarge,
};

pub const max_header_hint: usize = 16 * 1024;

pub const ParseOptions = struct {
    max_header: usize = max_header_hint,
    max_body: usize = 1 * 1024 * 1024,
};

pub fn parse(data: []const u8, opts: ParseOptions) ParseError!Request {
    // Find the end of the header block before trusting any line split.
    const header_end = std.mem.indexOf(u8, data, "\r\n\r\n") orelse {
        if (data.len > opts.max_header) return error.HeaderTooLarge;
        return error.Incomplete;
    };
    if (header_end > opts.max_header) return error.HeaderTooLarge;
    const head = data[0..header_end];

    var lines = std.mem.splitSequence(u8, head, "\r\n");
    const request_line = lines.next() orelse return error.BadRequest;
    const req = try parseRequestLine(request_line);

    var content_length: ?usize = null;
    var transfer_encoding = false;
    while (lines.next()) |line| {
        if (line.len == 0) return error.BadRequest;
        if (line[0] == ' ' or line[0] == '\t') return error.BadRequest; // obs-fold
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.BadRequest;
        const name = line[0..colon];
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (!isHeaderName(name)) return error.BadRequest;
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            if (content_length != null) return error.DuplicateContentLength;
            content_length = std.fmt.parseInt(usize, value, 10) catch return error.BadRequest;
        } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            transfer_encoding = true;
        }
    }

    if (transfer_encoding) return error.UnsupportedTransferEncoding;
    if (content_length) |n| {
        if (n > opts.max_body) return error.BodyTooLarge;
        if (data.len < header_end + 4 + n) return error.Incomplete;
    }

    var out = req;
    out.header_len = header_end + 4;
    return out;
}

fn parseRequestLine(line: []const u8) ParseError!Request {
    var it = std.mem.tokenizeScalar(u8, line, ' ');
    const method_s = it.next() orelse return error.BadRequest;
    const target = it.next() orelse return error.BadRequest;
    const version = it.next() orelse return error.BadRequest;
    if (it.next() != null) return error.BadRequest;

    const method: Method = if (std.mem.eql(u8, method_s, "GET"))
        .get
    else if (std.mem.eql(u8, method_s, "HEAD"))
        .head
    else if (std.mem.eql(u8, method_s, "POST"))
        .post
    else if (std.mem.eql(u8, method_s, "OPTIONS"))
        .options
    else
        return error.UnsupportedMethod;

    const minor: u1 = if (std.mem.eql(u8, version, "HTTP/1.1"))
        1
    else if (std.mem.eql(u8, version, "HTTP/1.0"))
        0
    else
        return error.UnsupportedVersion;

    if (target.len == 0 or target[0] != '/') return error.BadRequest;
    for (target) |c| {
        if (c <= 0x20 or c == 0x7F) return error.BadRequest;
    }

    const q = std.mem.indexOfScalar(u8, target, '?');
    return .{
        .method = method,
        .target = target,
        .path = if (q) |i| target[0..i] else target,
        .query = if (q) |i| target[i + 1 ..] else "",
        .header_len = 0,
        .minor_version = minor,
    };
}

pub fn isHeaderName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (c <= 0x20 or c >= 0x7F) return false;
        switch (c) {
            '(', ')', '<', '>', '@', ',', ';', ':', '\\', '"', '/', '[', ']', '?', '=', '{', '}' => return false,
            else => {},
        }
    }
    return true;
}

/// Case-insensitive header lookup. The parser already validated the block, so
/// this only needs the first matching line.
pub fn headerValue(data: []const u8, req: Request, name: []const u8) ?[]const u8 {
    const head = data[0..req.header_len];
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    _ = lines.next(); // request line
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(line[0..colon], name)) {
            return std.mem.trim(u8, line[colon + 1 ..], " \t");
        }
    }
    return null;
}

/// Percent-decode a query component. '+' becomes a space only for query
/// strings, never for paths.
pub fn percentDecode(out: []u8, input: []const u8, plus_is_space: bool) ![]const u8 {
    var i: usize = 0;
    var n: usize = 0;
    while (i < input.len) {
        if (n >= out.len) return error.NoSpace;
        const c = input[i];
        if (c == '%') {
            if (i + 2 >= input.len) return error.BadRequest;
            const hi = std.fmt.charToDigit(input[i + 1], 16) catch return error.BadRequest;
            const lo = std.fmt.charToDigit(input[i + 2], 16) catch return error.BadRequest;
            out[n] = hi * 16 + lo;
            i += 3;
        } else if (c == '+' and plus_is_space) {
            out[n] = ' ';
            i += 1;
        } else {
            out[n] = c;
            i += 1;
        }
        n += 1;
    }
    return out[0..n];
}

/// Write a complete response with Content-Length and Connection: close.
pub fn writeResponse(
    buf: []u8,
    status: u16,
    content_type: []const u8,
    body: []const u8,
    head_only: bool,
) !usize {
    const reason = reasonPhrase(status);
    const head = try std.fmt.bufPrint(buf, "HTTP/1.1 {d} {s}\r\n" ++
        "Content-Type: {s}\r\n" ++
        "Content-Length: {d}\r\n" ++
        "Connection: close\r\n" ++
        "X-Content-Type-Options: nosniff\r\n" ++
        "\r\n", .{ status, reason, content_type, body.len });
    var n = head.len;
    if (!head_only) {
        if (buf.len < n + body.len) return error.NoSpace;
        @memcpy(buf[n..][0..body.len], body);
        n += body.len;
    }
    return n;
}

pub fn reasonPhrase(status: u16) []const u8 {
    return switch (status) {
        200 => "OK",
        204 => "No Content",
        301 => "Moved Permanently",
        302 => "Found",
        304 => "Not Modified",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        413 => "Payload Too Large",
        426 => "Upgrade Required",
        429 => "Too Many Requests",
        500 => "Internal Server Error",
        501 => "Not Implemented",
        503 => "Service Unavailable",
        else => "Unknown",
    };
}

// ===========================================================================
// Tests
// ===========================================================================

test "zaif web http parses a GET with query" {
    const raw = "GET /ws/web?token=abc HTTP/1.1\r\nHost: x\r\nContent-Length: 0\r\n\r\n";
    const req = try parse(raw, .{});
    try std.testing.expectEqual(Method.get, req.method);
    try std.testing.expectEqualStrings("/ws/web", req.path);
    try std.testing.expectEqualStrings("token=abc", req.query);
    try std.testing.expectEqual(@as(u1, 1), req.minor_version);
    try std.testing.expectEqual(@as(usize, raw.len), req.header_len);
    try std.testing.expectEqualStrings("x", headerValue(raw, req, "host").?);
}

test "zaif web http rejects duplicate content-length and obs-fold" {
    try std.testing.expectError(error.DuplicateContentLength, parse(
        "POST / HTTP/1.1\r\nContent-Length: 1\r\nContent-Length: 1\r\n\r\nx",
        .{},
    ));
    try std.testing.expectError(error.BadRequest, parse(
        "GET / HTTP/1.1\r\nX: a\r\n b\r\n\r\n",
        .{},
    ));
}

test "zaif web http rejects unsupported framing and bad targets" {
    try std.testing.expectError(error.UnsupportedTransferEncoding, parse(
        "POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
        .{},
    ));
    try std.testing.expectError(error.BadRequest, parse("GET * HTTP/1.1\r\n\r\n", .{}));
    try std.testing.expectError(error.UnsupportedMethod, parse("PUT / HTTP/1.1\r\n\r\n", .{}));
    try std.testing.expectError(error.UnsupportedVersion, parse("GET / HTTP/2\r\n\r\n", .{}));
}

test "zaif web http enforces the header limit" {
    var buf: [256]u8 = undefined;
    @memset(&buf, 'A');
    @memcpy(buf[0..4], "GET ");
    const err = parse(&buf, .{ .max_header = 32 });
    try std.testing.expectError(error.HeaderTooLarge, err);
}

test "zaif web http percent and plus decoding" {
    var out: [16]u8 = undefined;
    try std.testing.expectEqualStrings("a b/c", try percentDecode(&out, "a+b%2Fc", true));
    try std.testing.expectError(error.BadRequest, percentDecode(&out, "%2", true));
    try std.testing.expectError(error.BadRequest, percentDecode(&out, "%zz", true));
}

test "zaif web http writes a response" {
    var buf: [256]u8 = undefined;
    const n = try writeResponse(&buf, 401, "text/plain", "no", false);
    const text = buf[0..n];
    try std.testing.expect(std.mem.startsWith(u8, text, "HTTP/1.1 401 Unauthorized\r\n"));
    try std.testing.expect(std.mem.endsWith(u8, text, "\r\n\r\nno"));

    const h = try writeResponse(&buf, 200, "text/plain", "body", true);
    try std.testing.expect(!std.mem.endsWith(u8, buf[0..h], "body"));
}
