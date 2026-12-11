//! Turn a byte stream from a terminal into text a JSON string can carry.
//!
//! A PTY hands over whatever the program wrote, which can split a UTF-8
//! sequence across two reads. The page only accepts render.content as a
//! string, so a frame has to end on a character boundary: complete sequences
//! are emitted, an incomplete tail waits for the next read, and a byte that
//! cannot start (or complete) a sequence is replaced with U+FFFD.

const std = @import("std");

pub const Stream = struct {
    /// Bytes of a sequence that arrived incomplete, at most three.
    tail: [3]u8 = undefined,
    tail_len: usize = 0,

    /// Consume "bytes" and return the text that is ready to send. The caller
    /// owns the result.
    pub fn take(self: *Stream, alloc: std.mem.Allocator, bytes: []const u8) ![]u8 {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(alloc);
        try buf.appendSlice(alloc, self.tail[0..self.tail_len]);
        try buf.appendSlice(alloc, bytes);
        self.tail_len = 0;

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(alloc);

        var index: usize = 0;
        while (index < buf.items.len) {
            const len = std.unicode.utf8ByteSequenceLength(buf.items[index]) catch {
                try out.appendSlice(alloc, "\u{FFFD}");
                index += 1;
                continue;
            };
            if (index + len > buf.items.len) {
                // Incomplete: keep it for the next read.
                const rest = buf.items[index..];
                @memcpy(self.tail[0..rest.len], rest);
                self.tail_len = rest.len;
                break;
            }
            const seq = buf.items[index..][0..len];
            if (std.unicode.utf8ValidateSlice(seq)) {
                try out.appendSlice(alloc, seq);
                index += len;
            } else {
                try out.appendSlice(alloc, "\u{FFFD}");
                index += 1;
            }
        }
        return out.toOwnedSlice(alloc);
    }
};

// ===========================================================================
// Tests
// ===========================================================================

test "zaif web utf8 passes complete text through" {
    const alloc = std.testing.allocator;
    var stream = Stream{};
    const out = try stream.take(alloc, "héllo ✓\n");
    defer alloc.free(out);
    try std.testing.expectEqualStrings("héllo ✓\n", out);
    try std.testing.expectEqual(@as(usize, 0), stream.tail_len);
}

test "zaif web utf8 holds back a sequence split across reads" {
    const alloc = std.testing.allocator;
    var stream = Stream{};

    // "é" is 0xC3 0xA9; only the first byte arrives.
    const first = try stream.take(alloc, "a\xC3");
    defer alloc.free(first);
    try std.testing.expectEqualStrings("a", first);
    try std.testing.expectEqual(@as(usize, 1), stream.tail_len);

    const second = try stream.take(alloc, "\xA9b");
    defer alloc.free(second);
    try std.testing.expectEqualStrings("éb", second);
    try std.testing.expectEqual(@as(usize, 0), stream.tail_len);
}

test "zaif web utf8 replaces bytes that cannot start a sequence" {
    const alloc = std.testing.allocator;
    var stream = Stream{};
    const out = try stream.take(alloc, "a\xFFb");
    defer alloc.free(out);
    try std.testing.expectEqualStrings("a\u{FFFD}b", out);
    try std.testing.expect(std.unicode.utf8ValidateSlice(out));
}

test "zaif web utf8 keeps the bytes after a broken sequence" {
    const alloc = std.testing.allocator;
    var stream = Stream{};
    // 0xC3 announces a two byte sequence, but 0x61 is not a continuation
    // byte: the lead byte is replaced and "a" survives.
    const out = try stream.take(alloc, "\xC3ab");
    defer alloc.free(out);
    try std.testing.expectEqualStrings("\u{FFFD}ab", out);
}
