//! Images named in a prompt: discovering, validating, resizing and attaching
//! them as provider-neutral input_image parts, and stripping them on rejection.

const std = @import("std");
const Io = std.Io;
const bash_tool = @import("../bash_tool.zig");
const types = @import("ctx.zig");
const transcript = @import("transcript.zig");

const Agent = types.Agent;
const pushUserItem = transcript.pushUserItem;

pub fn bodyHasImage(body: []const u8) bool {
    const needle = "image";
    if (body.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= body.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(body[i .. i + needle.len], needle)) return true;
    }
    return false;
}

const IMAGE_REMOVED_TEXT = "[harness] an attached image was removed because the API rejected it as invalid image data]";

const IMAGE_EXTS = [_][]const u8{ ".png", ".jpg", ".jpeg", ".gif", ".webp" };

fn imageMime(data: []const u8) ?[]const u8 {
    if (data.len >= 8 and std.mem.eql(u8, data[0..8], "\x89PNG\r\n\x1a\n")) return "image/png";
    if (data.len >= 6 and (std.mem.eql(u8, data[0..6], "GIF87a") or std.mem.eql(u8, data[0..6], "GIF89a"))) return "image/gif";
    if (data.len >= 3 and data[0] == 0xff and data[1] == 0xd8 and data[2] == 0xff) return "image/jpeg";
    if (data.len >= 12 and std.mem.eql(u8, data[0..4], "RIFF") and std.mem.eql(u8, data[8..12], "WEBP")) return "image/webp";
    return null;
}

fn hasImageExt(path: []const u8) bool {
    for (IMAGE_EXTS) |ext| {
        if (path.len >= ext.len and std.ascii.eqlIgnoreCase(path[path.len - ext.len ..], ext)) return true;
    }
    return false;
}

/// FreeHand find_images: image files named in the message text (quoted, or
/// bare tokens ending in an image extension). Paths resolve against the
/// working directory; -i/--image paths are passed explicitly.
fn scanPromptImages(a: std.mem.Allocator, text: []const u8, out: *std.ArrayListUnmanaged([]const u8)) !void {
    var it = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (it.next()) |tok_raw| {
        var tok = tok_raw;
        if (tok.len >= 2 and (tok[0] == '\'' or tok[0] == '"') and tok[tok.len - 1] == tok[0]) {
            tok = tok[1 .. tok.len - 1];
        } else if (tok.len >= 2 and (tok[0] == '\'' or tok[0] == '"')) {
            tok = tok[1..];
        }
        while (tok.len > 1) {
            const last = tok[tok.len - 1];
            if (last == '.' or last == ',' or last == ';' or last == ':' or last == ')' or last == '!' or last == '?') {
                tok = tok[0 .. tok.len - 1];
            } else break;
        }
        if (!hasImageExt(tok)) continue;
        if (std.mem.startsWith(u8, tok, "http://") or std.mem.startsWith(u8, tok, "https://")) continue;
        var path: std.ArrayListUnmanaged(u8) = .empty;
        var k: usize = 0;
        while (k < tok.len) : (k += 1) {
            if (tok[k] == '\\' and k + 1 < tok.len) k += 1;
            try path.append(a, tok[k]);
        }
        var dup = false;
        for (out.items) |p| {
            if (std.mem.eql(u8, p, path.items)) dup = true;
        }
        if (!dup) try out.append(a, path.items);
    }
}

/// One image part (FreeHand image_part): a provider-neutral input_image part
/// with a data: URL, or a problem note pushed as its own user item.
const ImageSize = struct { w: u32, h: u32 };

/// Read pixel dimensions straight from the file header, without decoding. That is
/// enough to decide whether an image is worth resizing before it costs vision
/// tokens, and it keeps the dependency surface at zero.
fn imageSize(data: []const u8) ?ImageSize {
    if (data.len >= 24 and std.mem.eql(u8, data[0..8], "\x89PNG\r\n\x1a\n")) {
        return .{ .w = std.mem.readInt(u32, data[16..20], .big), .h = std.mem.readInt(u32, data[20..24], .big) };
    }
    if (data.len >= 10 and (std.mem.eql(u8, data[0..6], "GIF87a") or std.mem.eql(u8, data[0..6], "GIF89a"))) {
        return .{ .w = std.mem.readInt(u16, data[6..8], .little), .h = std.mem.readInt(u16, data[8..10], .little) };
    }
    if (data.len >= 30 and std.mem.eql(u8, data[0..4], "RIFF") and std.mem.eql(u8, data[8..12], "WEBP") and
        std.mem.eql(u8, data[12..16], "VP8X"))
    {
        const w = @as(u32, data[24]) | (@as(u32, data[25]) << 8) | (@as(u32, data[26]) << 16);
        const h = @as(u32, data[27]) | (@as(u32, data[28]) << 8) | (@as(u32, data[29]) << 16);
        return .{ .w = w + 1, .h = h + 1 };
    }
    if (data.len >= 4 and data[0] == 0xff and data[1] == 0xd8) {
        var i: usize = 2;
        while (i + 9 < data.len) {
            if (data[i] != 0xff) {
                i += 1;
                continue;
            }
            const marker = data[i + 1];
            if (marker == 0xd8 or marker == 0x01 or (marker >= 0xd0 and marker <= 0xd7)) {
                i += 2;
                continue;
            }
            const len = std.mem.readInt(u16, data[i + 2 ..][0..2], .big);
            if (marker >= 0xc0 and marker <= 0xcf and marker != 0xc4 and marker != 0xc8 and marker != 0xcc) {
                const h = std.mem.readInt(u16, data[i + 5 ..][0..2], .big);
                const w = std.mem.readInt(u16, data[i + 7 ..][0..2], .big);
                return .{ .w = w, .h = h };
            }
            i += 2 + len;
        }
        return null;
    }
    return null;
}

fn runQuiet(ag: *Agent, argv: []const []const u8) bool {
    var child = std.process.spawn(ag.io, .{
        .argv = argv,
        .environ_map = null,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return false;
    const term = child.wait(ag.io) catch return false;
    return term == .exited and term.exited == 0;
}

/// Shrink an oversized image with whatever the platform already has (sips on
/// macOS, ImageMagick elsewhere). No image codec is linked into zaif, and when no
/// tool exists the original is sent unchanged.
fn resizeImage(ag: *Agent, path: []const u8, max_pixels: usize) !?[]const u8 {
    const a = ag.ta.allocator();
    const side: u32 = @intFromFloat(@sqrt(@as(f64, @floatFromInt(max_pixels))));
    var side_buf: [16]u8 = undefined;
    const side_s = try std.fmt.bufPrint(&side_buf, "{d}", .{side});
    var box_buf: [32]u8 = undefined;
    const box_s = try std.fmt.bufPrint(&box_buf, "{d}x{d}", .{ side, side });
    const out = try std.fmt.allocPrint(a, "{s}/resized-{s}", .{ ag.paths.log_dir, std.fs.path.basename(path) });

    if (bash_tool.resolveExecutable(ag.alloc, ag.io, "sips", null) catch null) |exe| {
        defer ag.alloc.free(exe);
        const argv = [_][]const u8{ exe, "-Z", side_s, path, "--out", out };
        if (runQuiet(ag, &argv)) return out;
    }
    if (bash_tool.resolveExecutable(ag.alloc, ag.io, "magick", null) catch null) |exe| {
        defer ag.alloc.free(exe);
        const argv = [_][]const u8{ exe, path, "-resize", box_s, out };
        if (runQuiet(ag, &argv)) return out;
    }
    return null;
}

fn attachImage(ag: *Agent, path: []const u8) !?std.json.Value {
    const a = ag.ta.allocator();
    const data = Io.Dir.cwd().readFileAlloc(ag.io, path, a, .limited(4_000_001)) catch {
        try pushUserItem(ag, try std.fmt.allocPrint(a, "[harness] {s} was not attached (cannot be read)", .{path}));
        return null;
    };
    if (data.len > 4_000_000) {
        try pushUserItem(ag, try std.fmt.allocPrint(a, "[harness] {s} was not attached (too large: {d} bytes)", .{ path, data.len }));
        return null;
    }
    const mime = imageMime(data) orelse {
        try pushUserItem(ag, try std.fmt.allocPrint(a, "[harness] {s} was not attached (not a valid image)", .{path}));
        return null;
    };

    // Large images are pure token cost: shrink before attaching when the config
    // says the pixel budget is lower than the file.
    var payload: []const u8 = data;
    var payload_mime: []const u8 = mime;
    if (ag.cfg.image_max_pixels > 0) {
        if (imageSize(data)) |size| {
            const pixels = @as(usize, size.w) * @as(usize, size.h);
            if (pixels > ag.cfg.image_max_pixels) {
                if (try resizeImage(ag, path, ag.cfg.image_max_pixels)) |resized| {
                    const shrunk = Io.Dir.cwd().readFileAlloc(ag.io, resized, a, .limited(4_000_001)) catch null;
                    if (shrunk) |rd| {
                        if (imageMime(rd)) |new_mime| {
                            payload = rd;
                            payload_mime = new_mime;
                            if (imageSize(rd)) |after| {
                                try pushUserItem(ag, try std.fmt.allocPrint(a, "[harness] {s} resized from {d}x{d} to {d}x{d} (image_max_pixels)", .{ path, size.w, size.h, after.w, after.h }));
                            }
                        }
                    }
                } else {
                    try pushUserItem(ag, try std.fmt.allocPrint(a, "[harness] {s} is {d}x{d} and no image tool is installed to shrink it; sending as is", .{ path, size.w, size.h }));
                }
            }
        }
    }
    const enc = std.base64.standard.Encoder;
    const b64 = try a.alloc(u8, enc.calcSize(payload.len));
    _ = enc.encode(b64, payload);
    var om: std.json.ObjectMap = .{};
    try om.put(a, "type", .{ .string = "input_image" });
    try om.put(a, "image_url", .{ .string = try std.fmt.allocPrint(a, "data:{s};base64,{s}", .{ payload_mime, b64 }) });
    try om.put(a, "detail", .{ .string = "auto" });
    return .{ .object = om };
}

/// pushUserItem with image attachment: the prompt text plus every image file
/// named in it (and the -i/--image paths) becomes an array-content user item
/// of input_text + input_image parts.
pub fn pushUserItemWithImages(ag: *Agent, alloc: std.mem.Allocator, prompt: []const u8, extra: []const []const u8) !void {
    _ = alloc;
    const a = ag.ta.allocator();
    var paths: std.ArrayListUnmanaged([]const u8) = .empty;
    for (extra) |p| {
        var dup = false;
        for (paths.items) |q| {
            if (std.mem.eql(u8, p, q)) dup = true;
        }
        if (!dup) try paths.append(a, try a.dupe(u8, p));
    }
    try scanPromptImages(a, prompt, &paths);

    if (paths.items.len == 0) {
        try pushUserItem(ag, prompt);
        return;
    }
    var content = std.json.Array.init(a);
    try content.append(blk: {
        var tom: std.json.ObjectMap = .{};
        try tom.put(a, "type", .{ .string = "input_text" });
        try tom.put(a, "text", .{ .string = try a.dupe(u8, prompt) });
        break :blk .{ .object = tom };
    });
    for (paths.items) |p| {
        if (try attachImage(ag, p)) |part| try content.append(part);
    }
    var om: std.json.ObjectMap = .{};
    try om.put(a, "role", .{ .string = "user" });
    try om.put(a, "content", .{ .array = content });
    try ag.items.append(.{ .object = om });
}

/// FreeHand strip_images: replace every image part in the transcript with the
/// removal note; returns how many were removed.
pub fn stripImages(ag: *Agent) !u32 {
    var removed: u32 = 0;
    for (ag.items.items) |*it| {
        if (it.* != .object) continue;
        const cv = it.object.get("content") orelse continue;
        if (cv != .array) continue;
        for (cv.array.items) |*part| {
            if (part.* != .object) continue;
            const t = part.object.get("type") orelse continue;
            const is_img = switch (t) {
                .string => |s| std.mem.eql(u8, s, "input_image") or std.mem.eql(u8, s, "image_url") or std.mem.eql(u8, s, "image"),
                else => false,
            };
            if (!is_img) continue;
            var nom: std.json.ObjectMap = .{};
            try nom.put(ag.ta.allocator(), "type", .{ .string = "input_text" });
            try nom.put(ag.ta.allocator(), "text", .{ .string = IMAGE_REMOVED_TEXT });
            part.* = .{ .object = nom };
            removed += 1;
        }
    }
    return removed;
}

test "imageMime recognises the formats we accept" {
    try std.testing.expectEqualStrings("image/png", imageMime("\x89PNG\r\n\x1a\n").?);
    try std.testing.expectEqualStrings("image/gif", imageMime("GIF89a").?);
    try std.testing.expectEqualStrings("image/jpeg", imageMime("\xff\xd8\xff\xe0").?);
    try std.testing.expectEqualStrings("image/webp", imageMime("RIFF\x00\x00\x00\x00WEBP").?);
    try std.testing.expect(imageMime("definitely not an image") == null);
}

test "scanPromptImages takes bare paths, skips urls and other files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    try scanPromptImages(arena.allocator(), "look at ./chart.png and photo.JPG, ignore https://x/y.png and notes.md", &out);
    try std.testing.expectEqual(@as(usize, 2), out.items.len);
    try std.testing.expectEqualStrings("./chart.png", out.items[0]);
    try std.testing.expectEqualStrings("photo.JPG", out.items[1]);
}

test "imageSize reads headers without decoding" {
    var png: [24]u8 = @splat(0);
    @memcpy(png[0..8], "\x89PNG\r\n\x1a\n");
    @memcpy(png[12..16], "IHDR");
    std.mem.writeInt(u32, png[16..20], 1920, .big);
    std.mem.writeInt(u32, png[20..24], 1080, .big);
    try std.testing.expectEqual(@as(u32, 1920), imageSize(&png).?.w);
    try std.testing.expectEqual(@as(u32, 1080), imageSize(&png).?.h);

    var gif: [10]u8 = @splat(0);
    @memcpy(gif[0..6], "GIF89a");
    std.mem.writeInt(u16, gif[6..8], 320, .little);
    std.mem.writeInt(u16, gif[8..10], 200, .little);
    try std.testing.expectEqual(@as(u32, 320), imageSize(&gif).?.w);

    const jpeg = [_]u8{ 0xff, 0xd8, 0xff, 0xc0, 0x00, 0x11, 0x08, 0x02, 0x58, 0x03, 0x84, 0, 0, 0, 0 };
    try std.testing.expectEqual(@as(u32, 600), imageSize(&jpeg).?.h);
    try std.testing.expectEqual(@as(u32, 900), imageSize(&jpeg).?.w);

    try std.testing.expect(imageSize("not an image at all") == null);
}
