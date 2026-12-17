//! The long-term memory index: an index the agent curates across runs.
//!
//! It is `index.md` in <session dir>/memory by default (or `memory_dir` from
//! config, relative to the AI directory root). The index is small and goes
//! into the system prompt; notes on a topic are other `.md` files beside it,
//! read with the bash tool only when the index says to.

const std = @import("std");
const Io = std.Io;
const config = @import("config.zig");
const prompt_text = @import("prompt.zig");
const session_mod = @import("session.zig");

pub const index_name = "index.md";
/// Never list more than this many note files in the prompt.
pub const max_listed_notes: usize = 20;

/// Written by `zaif memory --init`. A file that is still exactly this
/// template counts as no memory.
pub const template =
    \\# Memory index
    \\
    \\<!-- One line per thing worth remembering next time: the fact and where the note is.
    \\     Keep it short: the whole index is in the system prompt on every request. -->
    \\
    \\
;

pub const Note = struct {
    path: []const u8,
    chars: usize,
    truncated: bool,
    text: []const u8,
};

/// Where this session keeps its memory: `memory_dir` when set (absolute, or
/// relative to the AI directory root), else <AI root>/memory when a facet is
/// set (facets share one store), else <session dir>/memory.
pub fn dirFor(alloc: std.mem.Allocator, base: []const u8, session_dir: []const u8, cfg: config.Config) ![]const u8 {
    if (cfg.memory_dir) |d| if (d.len > 0) {
        if (std.fs.path.isAbsolute(d)) return alloc.dupe(u8, d);
        return std.fmt.allocPrint(alloc, "{s}/{s}", .{ base, d });
    };
    if (cfg.facet) |name| if (name.len > 0) return std.fmt.allocPrint(alloc, "{s}/memory", .{base});
    return std.fmt.allocPrint(alloc, "{s}/memory", .{session_dir});
}

pub fn indexPath(alloc: std.mem.Allocator, dir: []const u8) ![]const u8 {
    return std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, index_name });
}

/// Read the index. Missing, blank and the untouched template all mean "no
/// memory yet" and return null; a long index is clipped with a note.
pub fn loadIndex(alloc: std.mem.Allocator, io: Io, dir: []const u8, max_chars: usize) !?Note {
    const path = try indexPath(alloc, dir);
    errdefer alloc.free(path);
    const text = Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => {
            alloc.free(path);
            return null;
        },
        else => return err,
    };
    defer alloc.free(text);
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0 or std.mem.eql(u8, trimmed, std.mem.trim(u8, template, " \t\r\n"))) {
        alloc.free(path);
        return null;
    }
    const clipped = try prompt_text.clipProjectText(alloc, text, max_chars);
    const owned = if (clipped.ptr == text.ptr) try alloc.dupe(u8, clipped) else clipped;
    return .{ .path = path, .chars = text.len, .truncated = clipped.ptr != text.ptr, .text = owned };
}

/// Release a Note returned by loadIndex(). The path is allocated there too.
pub fn freeNote(alloc: std.mem.Allocator, note: Note) void {
    alloc.free(note.path);
    alloc.free(note.text);
}

fn lessName(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// The `.md` note files beside the index, sorted by name; not the index itself.
pub fn listNotes(alloc: std.mem.Allocator, io: Io, dir: []const u8) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |n| alloc.free(n);
        out.deinit(alloc);
    }
    var d = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return out.toOwnedSlice(alloc);
    defer d.close(io);
    var it = d.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".md")) continue;
        if (std.mem.eql(u8, entry.name, index_name)) continue;
        try out.append(alloc, try alloc.dupe(u8, entry.name));
    }
    std.mem.sort([]u8, out.items, {}, lessName);
    return out.toOwnedSlice(alloc);
}

pub fn freeNotes(alloc: std.mem.Allocator, notes: [][]u8) void {
    for (notes) |n| alloc.free(n);
    alloc.free(notes);
}

pub const block_lead = "The memory index below is kept across runs of this session and is yours to curate: add a line when you learn something worth remembering next time (a preference, a decision, a path), remove what is stale, and keep it short. Notes on a topic are the other .md files in the same directory; read one with the bash tool only when an entry points there.";

/// The system-prompt block for the memory index: an empty hint when there is
/// no memory yet, otherwise the index and the names of the note files.
pub fn renderBlock(alloc: std.mem.Allocator, dir: []const u8, note: ?Note, notes: []const []const u8) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("\n\n## Memory index\n\n");
    try w.writeAll(block_lead);
    try w.writeAll("\n\n`zaif recall <words>` searches your memory, notes, transcript and life log; add --session NAME to search a session other than default.\n");
    try w.print("\nDirectory: {s}\n", .{dir});
    if (notes.len > 0) {
        try w.writeAll("Notes:");
        for (notes[0..@min(notes.len, max_listed_notes)]) |n| try w.print(" {s}", .{n});
        if (notes.len > max_listed_notes) try w.print(" (+{d} more)", .{notes.len - max_listed_notes});
        try w.writeAll("\n");
    }
    if (note) |n| {
        try w.writeAll("\n---\n");
        try w.writeAll(n.text);
        if (!std.mem.endsWith(u8, n.text, "\n")) try w.writeAll("\n");
    } else {
        try w.print("\nNo memory yet. Write an index to {s}/{s} when something is worth keeping.\n", .{ dir, index_name });
    }
    return aw.toOwnedSlice();
}

pub const Options = struct { session: ?[]const u8 = null, json: bool = false, init: bool = false };

/// `zaif memory [--session NAME] [--json] [--init]`.
///
/// Shows the index and note files a run of that session would read (same
/// config merge as a run), or writes a starter index with --init.
pub fn run(alloc: std.mem.Allocator, io: Io, opts: Options) !u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const base = try session_mod.resolveBase(a);
    const name = opts.session orelse "default";
    if (!session_mod.validSessionName(name)) {
        std.debug.print("zaif: invalid session name \"{s}\"\n", .{name});
        return 2;
    }
    const session_dir = try std.fmt.allocPrint(a, "{s}/{s}", .{ base, name });
    const cfg_path = try std.fmt.allocPrint(a, "{s}/config.json", .{session_dir});
    const cfg = try config.loadSessionConfig(a, base, cfg_path, io);
    const dir = try dirFor(a, base, session_dir, cfg);
    const from_config = cfg.memory_dir != null and cfg.memory_dir.?.len > 0;
    const via_facet = !from_config and cfg.facet != null and cfg.facet.?.len > 0;
    const index_path = try indexPath(a, dir);

    if (opts.init) {
        if (Io.Dir.cwd().access(io, index_path, .{})) |_| {
            std.debug.print("zaif: memory index already exists: {s}\n", .{index_path});
            return 1;
        } else |_| {}
        Io.Dir.cwd().createDirPath(io, dir) catch |err| {
            std.debug.print("zaif: cannot create {s}: {s}\n", .{ dir, @errorName(err) });
            return 1;
        };
        chmodOwnerOnly(a, dir);
        Io.Dir.cwd().writeFile(io, .{ .sub_path = index_path, .data = template, .flags = .{ .permissions = config.file_permissions } }) catch |err| {
            std.debug.print("zaif: cannot write {s}: {s}\n", .{ index_path, @errorName(err) });
            return 1;
        };
        std.debug.print("zaif: wrote {s}\nwrite one line per memory; the next run reads it as the memory index of session {s}\n", .{ index_path, name });
        return 0;
    }

    const note: ?Note = loadIndex(a, io, dir, cfg.memory_max_chars) catch |err| {
        std.debug.print("zaif: cannot read the memory index in {s}: {s}\n", .{ dir, @errorName(err) });
        return 1;
    };
    const notes = try listNotes(a, io, dir);
    const file_exists = if (Io.Dir.cwd().access(io, index_path, .{})) |_| true else |_| false;

    var aw: std.Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    if (opts.json) {
        var om: std.json.ObjectMap = .{};
        try om.put(a, "session", .{ .string = name });
        try om.put(a, "dir", .{ .string = dir });
        try om.put(a, "index_path", .{ .string = index_path });
        try om.put(a, "source", .{ .string = if (from_config) "memory_dir" else if (via_facet) "facet" else "session" });
        try om.put(a, "exists", .{ .bool = file_exists });
        try om.put(a, "has_memory", .{ .bool = note != null });
        if (note) |n| {
            try om.put(a, "chars", .{ .integer = @intCast(n.chars) });
            try om.put(a, "truncated", .{ .bool = n.truncated });
            try om.put(a, "text", .{ .string = n.text });
        }
        var na = std.json.Array.init(a);
        for (notes) |n| try na.append(.{ .string = n });
        try om.put(a, "notes", .{ .array = na });
        try std.json.Stringify.value(std.json.Value{ .object = om }, .{ .whitespace = .indent_2 }, w);
        try w.writeAll("\n");
    } else if (note) |n| {
        try w.print("memory index: {s}\n", .{n.path});
        try w.print("source: {s}\n", .{if (from_config) "memory_dir in config.json" else if (via_facet) "facet (shared memory store)" else "<session dir>/memory"});
        try w.print("chars: {d}{s}\n", .{ n.chars, if (n.truncated) " (clipped to memory_max_chars)" else "" });
        if (notes.len > 0) {
            try w.writeAll("notes:");
            for (notes) |nm| try w.print(" {s}", .{nm});
            try w.writeAll("\n");
        }
        try w.writeAll("\n");
        try w.writeAll(n.text);
        if (!std.mem.endsWith(u8, n.text, "\n")) try w.writeAll("\n");
    } else if (file_exists) {
        try w.print("the memory index at {s} is blank or still the --init template\n", .{index_path});
        try w.print("edit it to give session {s} a memory index\n", .{name});
    } else {
        try w.print("no memory index at {s}\n", .{index_path});
        try w.print("write one with: zaif memory --init --session {s}\n", .{name});
    }
    stdoutWrite(aw.written());
    return 0;
}

fn chmodOwnerOnly(alloc: std.mem.Allocator, path: []const u8) void {
    if (path.len == 0) return;
    const z = alloc.dupeSentinel(u8, path, 0) catch return;
    defer alloc.free(z);
    _ = std.c.chmod(z.ptr, 0o700);
}

fn stdoutWrite(text: []const u8) void {
    const Cw = struct {
        extern "c" fn write(fd: i32, buf: [*]const u8, count: usize) isize;
    };
    var written: usize = 0;
    while (written < text.len) {
        const n = Cw.write(1, text.ptr + written, text.len - written);
        if (n <= 0) return;
        written += @intCast(n);
    }
}

test "the memory directory defaults to the session's memory folder" {
    const gpa = std.testing.allocator;
    var cfg: config.Config = .{};
    const by_default = try dirFor(gpa, "/ai", "/ai/work", cfg);
    defer gpa.free(by_default);
    try std.testing.expectEqualStrings("/ai/work/memory", by_default);

    cfg.memory_dir = "shared-memory";
    const relative = try dirFor(gpa, "/ai", "/ai/work", cfg);
    defer gpa.free(relative);
    try std.testing.expectEqualStrings("/ai/shared-memory", relative);

    cfg.memory_dir = "/var/lib/zaif/memory";
    const absolute = try dirFor(gpa, "/ai", "/ai/work", cfg);
    defer gpa.free(absolute);
    try std.testing.expectEqualStrings("/var/lib/zaif/memory", absolute);

    // A facet shares one store at the AI root; an explicit memory_dir still wins.
    cfg = .{ .facet = "engineer" };
    const facet_shared = try dirFor(gpa, "/ai", "/ai/work", cfg);
    defer gpa.free(facet_shared);
    try std.testing.expectEqualStrings("/ai/memory", facet_shared);

    cfg.memory_dir = "/var/lib/zaif/memory";
    const facet_explicit = try dirFor(gpa, "/ai", "/ai/work", cfg);
    defer gpa.free(facet_explicit);
    try std.testing.expectEqualStrings("/var/lib/zaif/memory", facet_explicit);
}

test "the index is loaded, clipped, and the template is not a memory" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dir = ".zig-cache/zaif-memory-test";
    try Io.Dir.cwd().createDirPath(io, dir);
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};

    try std.testing.expect((try loadIndex(gpa, io, dir, 0)) == null);
    const ip = try indexPath(gpa, dir);
    defer gpa.free(ip);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = ip, .data = "- prefers terse answers\n" });
    const note = (try loadIndex(gpa, io, dir, 0)).?;
    defer freeNote(gpa, note);
    try std.testing.expect(std.mem.indexOf(u8, note.text, "terse") != null);
    try std.testing.expect(!note.truncated);

    try Io.Dir.cwd().writeFile(io, .{ .sub_path = ip, .data = template });
    try std.testing.expect((try loadIndex(gpa, io, dir, 0)) == null);

    try Io.Dir.cwd().writeFile(io, .{ .sub_path = ip, .data = "- a memory that is too long to include whole in the prompt" });
    const clipped = (try loadIndex(gpa, io, dir, 10)).?;
    defer freeNote(gpa, clipped);
    try std.testing.expect(clipped.truncated);
}

test "note files are listed by name and the index is not a note" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dir = ".zig-cache/zaif-memory-notes";
    try Io.Dir.cwd().createDirPath(io, dir);
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = dir ++ "/index.md", .data = "- x" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = dir ++ "/b.md", .data = "b" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = dir ++ "/a.md", .data = "a" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = dir ++ "/x.txt", .data = "x" });
    const notes = try listNotes(gpa, io, dir);
    defer freeNotes(gpa, notes);
    try std.testing.expectEqual(@as(usize, 2), notes.len);
    try std.testing.expectEqualStrings("a.md", notes[0]);
    try std.testing.expectEqualStrings("b.md", notes[1]);
}
