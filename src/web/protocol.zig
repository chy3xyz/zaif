//! The messages the browser page sends.
//!
//! The page (src/web/assets/index.html) speaks plain JSON over the WebSocket:
//! one object per text frame, whose single key names the message. Only what a
//! terminal needs is modelled here; unknown keys are ignored, so the page can
//! grow without breaking the gateway.

const std = @import("std");

pub const Size = struct {
    cols: u32,
    rows: u32,

    /// Clamp to what a terminal can be asked for.
    pub fn clamped(self: Size) Size {
        return .{
            .cols = std.math.clamp(self.cols, 1, 1000),
            .rows = std.math.clamp(self.rows, 1, 1000),
        };
    }
};

const ResizeMsg = struct { new_size: Size };

const AttachMsg = struct {
    cli_assets: struct { terminal_window_size: Size },
};

const WriteAction = struct { bytes: []const u8 = "" };
const PasteAction = struct { chars: []const u8 = "" };

const ActionBody = struct {
    write: ?WriteAction = null,
    paste: ?PasteAction = null,
};

const ActionMsg = struct { action: ActionBody };

const KeyMsg = struct {
    key: struct {
        bare_key: std.json.Value = .null,
        key_modifiers: u32 = 0,
    },
    raw_bytes: []const u8 = "",
};

/// One text frame from the page.
pub const Message = struct {
    terminal_resize: ?ResizeMsg = null,
    attach_client: ?AttachMsg = null,
    action: ?ActionMsg = null,
    key: ?KeyMsg = null,
    client_exited: ?struct {} = null,
};

/// Parse one text frame. The caller owns the result and must call deinit():
/// the parsed message points into the parse arena.
pub fn parse(alloc: std.mem.Allocator, bytes: []const u8) !std.json.Parsed(Message) {
    return std.json.parseFromSlice(Message, alloc, bytes, .{ .ignore_unknown_fields = true });
}

/// True for the messages that carry user input: a read-only token still
/// attaches and still resizes, but nothing it types may reach the terminal.
pub fn isInput(message: Message) bool {
    return message.action != null or message.key != null;
}

/// The bytes a key message means, or an empty slice when the key has no
/// terminal representation (a lock key, an unknown tag). The caller owns the
/// result.
pub fn keyBytes(alloc: std.mem.Allocator, message: Message) ![]u8 {
    const key = message.key orelse return alloc.dupe(u8, "");
    if (key.raw_bytes.len > 0) return alloc.dupe(u8, key.raw_bytes);
    if (key.key.bare_key != .object) return alloc.dupe(u8, "");

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var it = key.key.bare_key.object.iterator();
    const entry = it.next() orelse return out.toOwnedSlice(alloc);
    const mods = key.key.key_modifiers;
    const ctrl = mods & 1 != 0;
    const alt = mods & 2 != 0;

    if (std.mem.eql(u8, entry.key_ptr.*, "char")) {
        const cp: u21 = switch (entry.value_ptr.*) {
            .integer => |i| if (i >= 0 and i <= 0x10FFFF) @intCast(i) else 0,
            else => 0,
        };
        if (cp == 0) return out.toOwnedSlice(alloc);
        if (alt) try out.append(alloc, 0x1b);
        if (ctrl and cp < 0x80) {
            // Ctrl maps an ASCII character to its control code: the low five
            // bits, with Ctrl+? (DEL) as the one exception.
            const c: u8 = @intCast(cp);
            try out.append(alloc, if (c == '?') 0x7f else c & 0x1f);
        } else {
            var buf: [4]u8 = undefined;
            const n = try std.unicode.utf8Encode(cp, &buf);
            try out.appendSlice(alloc, buf[0..n]);
        }
        return out.toOwnedSlice(alloc);
    }

    // xterm modifier parameter: 1 + shift(1) + alt(2) + ctrl(4) + meta(8).
    const xterm_mod: u8 = 1 + @as(u8, @intFromBool(mods & 4 != 0)) +
        @as(u8, @intFromBool(alt)) * 2 + @as(u8, @intFromBool(ctrl)) * 4 +
        @as(u8, @intFromBool(mods & 8 != 0)) * 8;
    const final = entry.key_ptr.*;

    // CSI sequences that take a modifier parameter.
    const csi: ?[]const u8 = if (std.mem.eql(u8, final, "up"))
        "A"
    else if (std.mem.eql(u8, final, "down"))
        "B"
    else if (std.mem.eql(u8, final, "right"))
        "C"
    else if (std.mem.eql(u8, final, "left"))
        "D"
    else if (std.mem.eql(u8, final, "home"))
        "H"
    else if (std.mem.eql(u8, final, "end"))
        "F"
    else
        null;
    if (csi) |final_byte| {
        if (xterm_mod == 1) {
            try out.appendSlice(alloc, "\x1b[");
            try out.appendSlice(alloc, final_byte);
        } else {
            try out.print(alloc, "\x1b[1;{d}{s}", .{ xterm_mod, final_byte });
        }
        return out.toOwnedSlice(alloc);
    }

    // Tilde sequences: ESC [ <number> ~ (with an optional modifier).
    const tilde: ?u8 = if (std.mem.eql(u8, final, "insert"))
        '2'
    else if (std.mem.eql(u8, final, "delete"))
        '3'
    else if (std.mem.eql(u8, final, "page_up"))
        '5'
    else if (std.mem.eql(u8, final, "page_down"))
        '6'
    else
        null;
    if (tilde) |number| {
        if (xterm_mod == 1) {
            try out.print(alloc, "\x1b[{c}~", .{number});
        } else {
            try out.print(alloc, "\x1b[{c};{d}~", .{ number, xterm_mod });
        }
        return out.toOwnedSlice(alloc);
    }

    if (std.mem.eql(u8, final, "esc")) {
        try out.append(alloc, 0x1b);
    } else if (std.mem.eql(u8, final, "enter")) {
        try out.append(alloc, '\r');
    } else if (std.mem.eql(u8, final, "tab")) {
        try out.append(alloc, '\t');
    } else if (std.mem.eql(u8, final, "backspace")) {
        try out.append(alloc, 0x7f);
    } else if (std.mem.eql(u8, final, "f")) {
        const number: u8 = switch (entry.value_ptr.*) {
            .integer => |i| if (i >= 1 and i <= 12) @intCast(i) else 0,
            else => 0,
        };
        if (number == 0) return out.toOwnedSlice(alloc);
        if (number <= 4) {
            try out.print(alloc, "\x1bO{c}", .{@as(u8, 'P') + number - 1});
        } else if (number <= 6) {
            try out.print(alloc, "\x1b[{d}~", .{number + 10});
        } else {
            try out.print(alloc, "\x1b[{d}~", .{number + 11});
        }
    }
    return out.toOwnedSlice(alloc);
}

// ===========================================================================
// Tests
// ===========================================================================

test "zaif web protocol parses the messages the page sends" {
    const alloc = std.testing.allocator;

    var resize = try parse(alloc, "{\"terminal_resize\":{\"new_size\":{\"cols\":120,\"rows\":40}}}");
    defer resize.deinit();
    try std.testing.expectEqual(@as(u32, 120), resize.value.terminal_resize.?.new_size.cols);
    try std.testing.expectEqual(@as(u32, 40), resize.value.terminal_resize.?.new_size.rows);

    var attach = try parse(alloc, "{\"attach_client\":{\"cli_assets\":{\"terminal_window_size\":{\"cols\":80,\"rows\":24}},\"is_web_client\":true}}");
    defer attach.deinit();
    try std.testing.expectEqual(@as(u32, 80), attach.value.attach_client.?.cli_assets.terminal_window_size.cols);

    var write = try parse(alloc, "{\"action\":{\"action\":{\"write\":{\"bytes\":\"ls\\n\"}},\"is_cli_client\":true}}");
    defer write.deinit();
    try std.testing.expectEqualStrings("ls\n", write.value.action.?.action.write.?.bytes);
    try std.testing.expect(isInput(write.value));
    try std.testing.expect(!isInput(attach.value));

    var paste = try parse(alloc, "{\"action\":{\"action\":{\"paste\":{\"chars\":\"hello\"}}}}");
    defer paste.deinit();
    try std.testing.expectEqualStrings("hello", paste.value.action.?.action.paste.?.chars);

    var exited = try parse(alloc, "{\"client_exited\":{}}");
    defer exited.deinit();
    try std.testing.expect(exited.value.client_exited != null);

    // A message the gateway does not model is not an error.
    var unknown = try parse(alloc, "{\"web_sticky_modifiers\":{\"ctrl\":true,\"alt\":false,\"shift\":false}}");
    defer unknown.deinit();
    try std.testing.expect(!isInput(unknown.value));
}

test "zaif web protocol clamps a hostile window size" {
    const alloc = std.testing.allocator;
    var resize = try parse(alloc, "{\"terminal_resize\":{\"new_size\":{\"cols\":0,\"rows\":999999}}}");
    defer resize.deinit();
    const size = resize.value.terminal_resize.?.new_size.clamped();
    try std.testing.expectEqual(@as(u32, 1), size.cols);
    try std.testing.expectEqual(@as(u32, 1000), size.rows);
}

test "zaif web protocol turns a key into terminal bytes" {
    const alloc = std.testing.allocator;

    // raw_bytes wins: the page sends what the browser produced.
    var raw = try parse(alloc, "{\"key\":{\"key\":{\"bare_key\":{\"char\":116},\"key_modifiers\":0},\"raw_bytes\":\"t\"}}");
    defer raw.deinit();
    const raw_bytes = try keyBytes(alloc, raw.value);
    defer alloc.free(raw_bytes);
    try std.testing.expectEqualStrings("t", raw_bytes);

    var plain = try parse(alloc, "{\"key\":{\"key\":{\"bare_key\":{\"char\":116},\"key_modifiers\":0}}}");
    defer plain.deinit();
    const plain_bytes = try keyBytes(alloc, plain.value);
    defer alloc.free(plain_bytes);
    try std.testing.expectEqualStrings("t", plain_bytes);

    var ctrl = try parse(alloc, "{\"key\":{\"key\":{\"bare_key\":{\"char\":99},\"key_modifiers\":1}}}");
    defer ctrl.deinit();
    const ctrl_bytes = try keyBytes(alloc, ctrl.value);
    defer alloc.free(ctrl_bytes);
    try std.testing.expectEqualStrings("\x03", ctrl_bytes);

    var alt = try parse(alloc, "{\"key\":{\"key\":{\"bare_key\":{\"char\":120},\"key_modifiers\":2}}}");
    defer alt.deinit();
    const alt_bytes = try keyBytes(alloc, alt.value);
    defer alloc.free(alt_bytes);
    try std.testing.expectEqualStrings("\x1bx", alt_bytes);

    var up = try parse(alloc, "{\"key\":{\"key\":{\"bare_key\":{\"up\":{}},\"key_modifiers\":0}}}");
    defer up.deinit();
    const up_bytes = try keyBytes(alloc, up.value);
    defer alloc.free(up_bytes);
    try std.testing.expectEqualStrings("\x1b[A", up_bytes);

    var ctrl_right = try parse(alloc, "{\"key\":{\"key\":{\"bare_key\":{\"right\":{}},\"key_modifiers\":1}}}");
    defer ctrl_right.deinit();
    const ctrl_right_bytes = try keyBytes(alloc, ctrl_right.value);
    defer alloc.free(ctrl_right_bytes);
    try std.testing.expectEqualStrings("\x1b[1;5C", ctrl_right_bytes);

    var enter = try parse(alloc, "{\"key\":{\"key\":{\"bare_key\":{\"enter\":{}},\"key_modifiers\":0}}}");
    defer enter.deinit();
    const enter_bytes = try keyBytes(alloc, enter.value);
    defer alloc.free(enter_bytes);
    try std.testing.expectEqualStrings("\r", enter_bytes);

    var f5 = try parse(alloc, "{\"key\":{\"key\":{\"bare_key\":{\"f\":5},\"key_modifiers\":0}}}");
    defer f5.deinit();
    const f5_bytes = try keyBytes(alloc, f5.value);
    defer alloc.free(f5_bytes);
    try std.testing.expectEqualStrings("\x1b[15~", f5_bytes);

    // A key with no terminal meaning produces nothing.
    var lock = try parse(alloc, "{\"key\":{\"key\":{\"bare_key\":{\"caps_lock\":{}},\"key_modifiers\":0}}}");
    defer lock.deinit();
    const lock_bytes = try keyBytes(alloc, lock.value);
    defer alloc.free(lock_bytes);
    try std.testing.expectEqual(@as(usize, 0), lock_bytes.len);
}
