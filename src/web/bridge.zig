//! WebSocket frame reader and writer for a browser connection.
//!
//! The page speaks WebSocket text frames that carry one JSON message each.
//! These two types move those frames in and out of a stream: FrameReader
//! decodes what the browser sends (masked, per RFC 6455), FrameWriter encodes
//! what the gateway answers (unmasked). The frame codec itself lives in
//! ws.zig; this module only owns the buffers and the socket I/O.

const std = @import("std");
const ws = @import("ws.zig");

/// Largest WebSocket payload accepted from a browser.
pub const max_ws_payload: usize = 256 * 1024;

/// Reads WebSocket frames from a browser connection.
pub const FrameReader = struct {
    io: std.Io,
    stream: *std.Io.net.Stream,
    decoder: ws.Decoder,
    buf: []u8,
    start: usize = 0,
    end: usize = 0,
    payload: []u8,

    pub fn init(
        alloc: std.mem.Allocator,
        io: std.Io,
        stream: *std.Io.net.Stream,
        max_payload: usize,
    ) !FrameReader {
        const buf = try alloc.alloc(u8, max_payload + 16);
        errdefer alloc.free(buf);
        const payload = try alloc.alloc(u8, max_payload);
        return .{
            .io = io,
            .stream = stream,
            .decoder = .{ .max_payload = max_payload },
            .buf = buf,
            .payload = payload,
        };
    }

    pub fn deinit(self: *FrameReader, alloc: std.mem.Allocator) void {
        alloc.free(self.buf);
        alloc.free(self.payload);
    }

    /// Next complete frame, or null when the browser closed the connection.
    pub fn next(self: *FrameReader) !?ws.Frame {
        while (true) {
            if (self.start < self.end) {
                if (self.decoder.decode(self.buf[self.start..self.end], self.payload)) |frame| {
                    self.start += frame.consumed;
                    return frame;
                } else |err| switch (err) {
                    error.NeedMore => {},
                    else => return err,
                }
            }
            if (self.end == self.buf.len) {
                if (self.start == 0) return error.FrameTooBig;
                std.mem.copyForwards(u8, self.buf[0 .. self.end - self.start], self.buf[self.start..self.end]);
                self.end -= self.start;
                self.start = 0;
            }
            var iov = [_][]u8{self.buf[self.end..]};
            const n = self.stream.read(self.io, iov[0..]) catch return error.ReadFailed;
            if (n == 0) return null;
            self.end += n;
        }
    }

    /// Hand over bytes that were already read from the socket: a browser may
    /// send its first frame in the same packet as the upgrade request.
    pub fn prime(self: *FrameReader, bytes: []const u8) void {
        const n = @min(bytes.len, self.buf.len);
        @memcpy(self.buf[0..n], bytes[0..n]);
        self.start = 0;
        self.end = n;
    }
};

/// Writes WebSocket frames to a browser connection.
pub const FrameWriter = struct {
    alloc: std.mem.Allocator,
    writer: std.Io.net.Stream.Writer,
    scratch: []u8,
    write_buffer: []u8,

    pub fn init(
        alloc: std.mem.Allocator,
        io: std.Io,
        stream: *std.Io.net.Stream,
        max_payload: usize,
    ) !FrameWriter {
        const scratch = try alloc.alloc(u8, max_payload + 16);
        errdefer alloc.free(scratch);
        const write_buffer = try alloc.alloc(u8, 4096);
        return .{
            .alloc = alloc,
            .writer = stream.writer(io, write_buffer),
            .scratch = scratch,
            .write_buffer = write_buffer,
        };
    }

    pub fn deinit(self: *FrameWriter, alloc: std.mem.Allocator) void {
        alloc.free(self.scratch);
        alloc.free(self.write_buffer);
    }

    /// A render frame can be much larger than a browser frame, so the
    /// scratch buffer grows on demand instead of reserving the limit for
    /// every connection.
    pub fn writeFrame(self: *FrameWriter, opcode: ws.Opcode, payload: []const u8) !void {
        const needed = payload.len + 16;
        if (needed > self.scratch.len) {
            const bigger = try self.alloc.alloc(u8, needed);
            self.alloc.free(self.scratch);
            self.scratch = bigger;
        }
        const n = ws.encode(self.scratch, opcode, true, payload) catch return error.NoSpace;
        try self.writer.interface.writeAll(self.scratch[0..n]);
        try self.writer.interface.flush();
    }
};

// ===========================================================================
// Tests
// ===========================================================================

test "zaif web bridge frames survive a writer to reader round trip" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const addr = try std.Io.net.IpAddress.parseLiteral("127.0.0.1:0");
    var server = try addr.listen(io, .{ .reuse_address = true, .kernel_backlog = 4 });
    defer server.deinit(io);

    const connect_addr = try std.Io.net.IpAddress.parse("127.0.0.1", server.socket.address.getPort());
    var client = try connect_addr.connect(io, .{ .mode = .stream });
    defer client.close(io);
    var accepted = try server.accept(io);

    var writer = try FrameWriter.init(alloc, io, &accepted, max_ws_payload);
    defer writer.deinit(alloc);
    var reader = try FrameReader.init(alloc, io, &client, max_ws_payload);
    defer reader.deinit(alloc);
    // A server never masks, so this reader has to accept unmasked frames.
    reader.decoder.require_mask = false;

    // A frame the gateway wrote is decoded on the browser side.
    try writer.writeFrame(.text, "{\"render\":{\"content\":\"hi\"}}");
    const frame = (try reader.next()).?;
    try std.testing.expectEqual(ws.Opcode.text, frame.opcode);
    try std.testing.expectEqualStrings("{\"render\":{\"content\":\"hi\"}}", frame.payload);

    // Bytes handed over with prime() are decoded before the socket is read:
    // a browser may send its first frame in the handshake packet.
    var encoded: [64]u8 = undefined;
    const n = try ws.encode(&encoded, .text, true, "primed");
    reader.prime(encoded[0..n]);
    const primed = (try reader.next()).?;
    try std.testing.expectEqualStrings("primed", primed.payload);

    // The end of the connection is reported, not retried.
    accepted.close(io);
    try std.testing.expect((try reader.next()) == null);
}
