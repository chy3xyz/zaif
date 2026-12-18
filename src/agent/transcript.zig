//! The on-disk transcript: loading, item construction, saving and adopting an
//! externally edited transcript.json.

const std = @import("std");
const Io = std.Io;
const config = @import("../config.zig");
const session = @import("../session.zig");
const types = @import("ctx.zig");
const output = @import("output.zig");
const util = @import("util.zig");

const Agent = types.Agent;
const sha256Hex = util.sha256Hex;
const stderrPrint = output.stderrPrint;

/// Load transcript.json into ag.items (owned by the arena).
pub fn loadTranscript(ag: *Agent) !void {
    const a = ag.ta.allocator();
    const raw = Io.Dir.cwd().readFileAlloc(ag.io, ag.paths.transcript, ag.alloc, .limited(1 << 30)) catch |err| switch (err) {
        error.FileNotFound => return error.FileNotFound,
        else => return err,
    };
    defer ag.alloc.free(raw);
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{}) catch return error.BadTranscript;
    if (root != .object) return error.BadTranscript;
    switch (session.classifyVersion(root.object)) {
        .future => return error.UnsupportedSessionFormat,
        .invalid => return error.BadTranscript,
        else => {},
    }
    const items_v = root.object.get("items") orelse return error.BadTranscript;
    if (items_v != .array) return error.BadTranscript;
    ag.items = items_v.array;
}

pub fn pushUserItem(ag: *Agent, text: []const u8) !void {
    const a = ag.ta.allocator();
    var om: std.json.ObjectMap = .{};
    try om.put(a, "role", .{ .string = "user" });
    try om.put(a, "content", .{ .string = try a.dupe(u8, text) });
    try ag.items.append(.{ .object = om });
}

pub fn flushNotes(ag: *Agent, alloc: std.mem.Allocator, notes: *std.ArrayListUnmanaged([]const u8)) !void {
    for (notes.items) |n| {
        try pushUserItem(ag, n);
        alloc.free(n);
    }
    notes.clearRetainingCapacity();
}

pub fn saveTranscript(ag: *Agent, alloc: std.mem.Allocator, io: Io) !void {
    var wrapper_om: std.json.ObjectMap = .{};
    try wrapper_om.put(ag.ta.allocator(), "version", .{ .integer = session.format_version });
    try wrapper_om.put(ag.ta.allocator(), "items", .{ .array = ag.items });
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    try std.json.Stringify.value(std.json.Value{ .object = wrapper_om }, .{ .whitespace = .indent_1 }, &aw.writer);
    try aw.writer.writeAll("\n");
    const raw = aw.written();

    const tmp_path = try std.fmt.allocPrint(alloc, "{s}.tmp", .{ag.paths.transcript});
    defer alloc.free(tmp_path);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp_path, .data = raw, .flags = .{ .permissions = config.file_permissions } });
    try Io.Dir.renameAbsolute(tmp_path, ag.paths.transcript, io);

    if (ag.meta.transcript_sha.len > 0) alloc.free(ag.meta.transcript_sha);
    ag.meta.transcript_sha = try sha256Hex(alloc, raw);
    ag.meta.saved_len = ag.items.items.len;
    // last_good copy, only when no unadopted edit is pending.
    if (!ag.meta.transcript_edit_pending) {
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = ag.paths.last_good, .data = raw, .flags = .{ .permissions = config.file_permissions } });
    }
}

/// FreeHand load_transcript_if_edited: when transcript.json on disk no longer
/// matches the sha we last wrote, adopt the edit: disk items ++ our unsaved
/// tail. Requires meta.transcript_sha and meta.saved_len.
pub fn adoptEditedTranscript(ag: *Agent, alloc: std.mem.Allocator, notes: *std.ArrayListUnmanaged([]const u8)) !void {
    if (ag.meta.transcript_sha.len == 0) return;
    const raw = Io.Dir.cwd().readFileAlloc(ag.io, ag.paths.transcript, alloc, .limited(1 << 30)) catch return;
    defer alloc.free(raw);
    const disk_sha = try sha256Hex(alloc, raw);
    defer alloc.free(disk_sha);
    if (std.mem.eql(u8, disk_sha, ag.meta.transcript_sha)) return;

    const a = ag.ta.allocator();
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{}) catch {
        stderrPrint("zaif: transcript.json edit is not valid JSON; ignoring\n", .{});
        return;
    };
    if (root != .object) return;
    switch (session.classifyVersion(root.object)) {
        .future => {
            stderrPrint("zaif: transcript.json edit is from a newer format; ignoring\n", .{});
            return;
        },
        .invalid => return,
        else => {},
    }
    const items_v = root.object.get("items") orelse return;
    if (items_v != .array) return;

    const before = ag.items.items.len;
    // New agent-owned array: disk items ++ tail beyond saved_len.
    var merged = std.json.Array.init(a);
    for (items_v.array.items) |it| try merged.append(it);
    if (ag.meta.saved_len < ag.items.items.len) {
        for (ag.items.items[ag.meta.saved_len..]) |it| try merged.append(it);
    }
    ag.items = merged;
    ag.meta.transcript_edits += 1;
    ag.meta.transcript_edit_pending = true;
    ag.meta.saved_len = merged.items.len;
    const note = try std.fmt.allocPrint(alloc, "[harness] loaded your edited transcript.json ({d} -> {d} items).", .{ before, merged.items.len });
    try notes.append(alloc, note);
}
