//! WebSocket (RFC 6455) framing and handshake for the in-repo web gateway.
//!
//! This is the first building block of the gateway rewrite (see
//! docs/web-gateway-rewrite.md): it deliberately has no sockets and no
//! allocation, so the parser can be fuzzed and unit-tested on its own.

const std = @import("std");

pub const Opcode = enum(u4) {
    continuation = 0x0,
    text = 0x1,
    binary = 0x2,
    close = 0x8,
    ping = 0x9,
    pong = 0xA,
    _,
};

pub const Frame = struct {
    fin: bool,
    opcode: Opcode,
    /// Unmasked payload, pointing into the caller's output buffer. Valid until
    /// the next decode call that reuses that buffer.
    payload: []const u8,
    /// Bytes the frame occupied in the input buffer (header + masked payload).
    consumed: usize,
};

pub const DecodeError = error{
    /// The buffer ends in the middle of the frame; read more bytes and retry.
    NeedMore,
    /// Reserved bits, unknown opcode, unmasked client frame, bad length, ...
    ProtocolError,
    /// Payload or declared length exceeds Decoder.max_payload.
    MessageTooBig,
};

pub const Decoder = struct {
    /// Largest payload accepted. The session listener uses 256 KiB, matching
    /// the old gateway's buffer; a fragmented message is the caller's problem.
    max_payload: usize = 256 * 1024,
    /// Browser-to-server frames must be masked (RFC 6455 section 5.1).
    require_mask: bool = true,

    pub fn decode(self: Decoder, buf: []const u8, out: []u8) DecodeError!Frame {
        if (buf.len < 2) return error.NeedMore;
        const b0 = buf[0];
        const b1 = buf[1];

        if (b0 & 0x70 != 0) return error.ProtocolError; // no extensions negotiated
        const fin = b0 & 0x80 != 0;
        const opcode = opcodeFrom(@intCast(b0 & 0x0F)) orelse return error.ProtocolError;
        const masked = b1 & 0x80 != 0;
        if (masked != self.require_mask) return error.ProtocolError;

        const len7: u64 = b1 & 0x7F;
        var header: usize = 2;

        var payload_len: u64 = len7;
        if (len7 == 126) {
            if (buf.len < header + 2) return error.NeedMore;
            payload_len = std.mem.readInt(u16, buf[header..][0..2], .big);
            header += 2;
        } else if (len7 == 127) {
            if (buf.len < header + 8) return error.NeedMore;
            payload_len = std.mem.readInt(u64, buf[header..][0..8], .big);
            if (payload_len & (@as(u64, 1) << 63) != 0) return error.ProtocolError;
            header += 8;
        }

        if (payload_len > self.max_payload) return error.MessageTooBig;
        if (isControl(opcode)) {
            if (!fin) return error.ProtocolError;
            if (payload_len > 125) return error.ProtocolError;
        }
        if (!isKnown(opcode)) return error.ProtocolError;

        if (masked) {
            if (buf.len < header + 4) return error.NeedMore;
            header += 4;
        }

        const total = header + @as(usize, @intCast(payload_len));
        if (buf.len < total) return error.NeedMore;
        if (out.len < @as(usize, @intCast(payload_len))) return error.MessageTooBig;

        if (masked) {
            const mask = buf[header - 4 ..][0..4];
            for (0..@intCast(payload_len)) |i| {
                out[i] = buf[header + i] ^ mask[i % 4];
            }
        } else {
            @memcpy(out[0..@intCast(payload_len)], buf[header..][0..@intCast(payload_len)]);
        }

        return .{
            .fin = fin,
            .opcode = opcode,
            .payload = out[0..@intCast(payload_len)],
            .consumed = total,
        };
    }

    fn opcodeFrom(v: u4) ?Opcode {
        return switch (v) {
            0x0 => .continuation,
            0x1 => .text,
            0x2 => .binary,
            0x8 => .close,
            0x9 => .ping,
            0xA => .pong,
            else => null,
        };
    }

    fn isControl(op: Opcode) bool {
        return switch (op) {
            .close, .ping, .pong => true,
            else => false,
        };
    }

    fn isKnown(op: Opcode) bool {
        return switch (op) {
            .continuation, .text, .binary, .close, .ping, .pong => true,
            else => false,
        };
    }
};

/// Encode a server-to-client frame (never masked). Returns bytes written.
pub fn encode(out: []u8, opcode: Opcode, fin: bool, payload: []const u8) !usize {
    var header: usize = 2;
    const len = payload.len;
    if (len > 125) header += if (len <= 0xFFFF) 2 else 8;
    if (out.len < header + len) return error.NoSpace;

    out[0] = (if (fin) @as(u8, 0x80) else 0) | @backingInt(opcode);
    if (len <= 125) {
        out[1] = @intCast(len);
    } else if (len <= 0xFFFF) {
        out[1] = 126;
        std.mem.writeInt(u16, out[2..4], @intCast(len), .big);
    } else {
        out[1] = 127;
        std.mem.writeInt(u64, out[2..10], @intCast(len), .big);
    }
    @memcpy(out[header..][0..len], payload);
    return header + len;
}

/// RFC 6455 section 4.2.2 accept key for the Sec-WebSocket-Key header.
pub fn acceptKey(key: []const u8) [28]u8 {
    const guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
    var h = std.crypto.hash.Sha1.init(.{});
    h.update(key);
    h.update(guid);
    var digest: [20]u8 = undefined;
    h.final(&digest);
    var out: [28]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&out, &digest);
    return out;
}

// ===========================================================================
// Tests
// ===========================================================================

test "zaif web ws accept key RFC 6455 vector" {
    const got = acceptKey("dGhlIHNhbXBsZSBub25jZQ==");
    try std.testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", &got);
}

test "zaif web ws decodes a masked text frame" {
    const frame = [_]u8{
        0x81, 0x85, 0x37, 0xfa, 0x21, 0x3d, 0x7f, 0x9f, 0x4d, 0x51, 0x58,
    };
    var out: [64]u8 = undefined;
    const d = Decoder{};
    const f = try d.decode(&frame, &out);
    try std.testing.expect(f.fin);
    try std.testing.expectEqual(Opcode.text, f.opcode);
    try std.testing.expectEqualStrings("Hello", f.payload);
    try std.testing.expectEqual(@as(usize, frame.len), f.consumed);
}

test "zaif web ws rejects unmasked client frame" {
    const frame = [_]u8{ 0x81, 0x01, 'x' };
    var out: [8]u8 = undefined;
    const d = Decoder{};
    try std.testing.expectError(error.ProtocolError, d.decode(&frame, &out));
}

test "zaif web ws reports need-more separately" {
    const frame = [_]u8{ 0x81, 0x85, 0x37, 0xfa };
    var out: [8]u8 = undefined;
    const d = Decoder{};
    try std.testing.expectError(error.NeedMore, d.decode(&frame, &out));
}

test "zaif web ws rejects oversized payload before buffering" {
    const frame = [_]u8{ 0x82, 0xFE, 0x01, 0x00 }; // 256 bytes declared
    var out: [512]u8 = undefined;
    const d = Decoder{};
    try std.testing.expectError(error.NeedMore, d.decode(&frame, &out));
    const small = Decoder{ .max_payload = 128 };
    try std.testing.expectError(error.MessageTooBig, small.decode(&frame, &out));
}

test "zaif web ws control frames must be short and final" {
    // Ping with FIN=0 is invalid.
    const fragmented = [_]u8{ 0x09, 0x80, 1, 2, 3, 4 };
    var out: [8]u8 = undefined;
    const d2 = Decoder{};
    try std.testing.expectError(error.ProtocolError, d2.decode(&fragmented, &out));

    // Close with a 126-byte payload is invalid.
    const big = [_]u8{ 0x88, 0xFE, 0x00, 0x7E };
    try std.testing.expectError(error.ProtocolError, d2.decode(&big, &out));
}

test "zaif web ws encode roundtrips through a client decoder" {
    var out: [32]u8 = undefined;
    const n = try encode(&out, .text, true, "hi");
    try std.testing.expectEqual(@as(usize, 4), n);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x81, 0x02, 'h', 'i' }, out[0..n]);

    // Masked frame built by hand decodes with require_mask = true.
    const masked = [_]u8{ 0x81, 0x82, 0x01, 0x02, 0x03, 0x04, 'h' ^ 1, 'i' ^ 2 };
    var payload: [8]u8 = undefined;
    const d3 = Decoder{};
    const f = try d3.decode(&masked, &payload);
    try std.testing.expectEqualStrings("hi", f.payload);
}
