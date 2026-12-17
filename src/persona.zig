//! The persona file: the person's document of values, tone and standing instructions.
//!
//! `instruction` in config.json is one line; a persona file is the document.
//! It lives at <session dir>/persona.md, or wherever `persona_file` points
//! (relative paths resolve against the AI directory root). It is read once per
//! run and becomes a `## Persona` block of the system prompt. When the session
//! config names a facet, that facet file is the persona instead.

const std = @import("std");
const Io = std.Io;
const config = @import("config.zig");
const facet = @import("facet.zig");
const prompt_text = @import("prompt.zig");
const session_mod = @import("session.zig");

/// Written by `zaif persona --init`. A file that is still exactly this
/// template counts as no persona, so an unedited init costs no prompt space.
pub const template =
    \\# Persona
    \\
    \\<!-- Replace this with who you want the agent to be: values, tone, standing instructions.
    \\     Every line reaches the system prompt on every request, so keep it short. -->
    \\
    \\
;

pub const Note = struct {
    path: []const u8,
    chars: usize,
    truncated: bool,
    text: []const u8,
};

pub fn defaultPath(alloc: std.mem.Allocator, session_dir: []const u8) ![]const u8 {
    return std.fmt.allocPrint(alloc, "{s}/persona.md", .{session_dir});
}

/// The file this session reads: `persona_file` when set (an absolute path, or
/// one relative to the AI directory root), else <session dir>/persona.md.
pub fn pathFor(alloc: std.mem.Allocator, base: []const u8, session_dir: []const u8, cfg: config.Config) ![]const u8 {
    if (cfg.persona_file) |f| if (f.len > 0) {
        if (std.fs.path.isAbsolute(f)) return alloc.dupe(u8, f);
        return std.fmt.allocPrint(alloc, "{s}/{s}", .{ base, f });
    };
    return defaultPath(alloc, session_dir);
}

/// Read a persona file. Missing, blank and the untouched template all mean
/// "no persona" and return null; a long file is clipped with a note.
pub fn load(alloc: std.mem.Allocator, io: Io, path: []const u8, max_chars: usize) !?Note {
    const text = Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(4 << 20)) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => return err,
    };
    defer alloc.free(text);
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return null;
    if (std.mem.eql(u8, trimmed, std.mem.trim(u8, template, " \t\r\n")) or
        std.mem.eql(u8, trimmed, std.mem.trim(u8, facet.template, " \t\r\n"))) return null;
    const clipped = try prompt_text.clipProjectText(alloc, text, max_chars);
    // clipProjectText may return the input slice; the Note owns its text.
    const owned = if (clipped.ptr == text.ptr) try alloc.dupe(u8, clipped) else clipped;
    return .{ .path = path, .chars = text.len, .truncated = clipped.ptr != text.ptr, .text = owned };
}

/// Release a Note returned by load().
pub fn freeNote(alloc: std.mem.Allocator, note: Note) void {
    alloc.free(note.text);
}

/// What the model is told about the block, so it treats the file as the
/// person's standing instruction and not as a task.
pub const block_lead = "The person you work with wrote this about who they want you to be: their values, the tone they want, and standing instructions. Follow it together with the rules above; where the rules above say otherwise, they win.";

/// The system-prompt block for a loaded persona, without a trailing newline.
pub fn renderBlock(alloc: std.mem.Allocator, note: Note) ![]const u8 {
    return std.fmt.allocPrint(alloc, "\n\n## Persona\n\n{s}\n\n---\n{s}\n", .{ block_lead, note.text });
}

pub const Options = struct { session: ?[]const u8 = null, json: bool = false, init: bool = false };

/// `zaif persona [--session NAME] [--json] [--init]`.
///
/// Shows the persona file a run of that session would read (same config merge
/// as a run), or writes a starter file with --init.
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
    const facet_name = facet.configured(cfg);
    if (facet_name) |fname| {
        if (!facet.validName(fname)) {
            std.debug.print("zaif: invalid facet name \"{s}\": use 1-32 lowercase letters, digits, '.', '_' or '-', not starting with '.'\n", .{fname});
            return 2;
        }
    }
    const path = if (facet_name) |fname| try facet.pathFor(a, base, cfg, fname) else try pathFor(a, base, session_dir, cfg);
    const from_config = facet_name == null and cfg.persona_file != null and cfg.persona_file.?.len > 0;
    const source: []const u8 = if (facet_name != null) "facet" else if (from_config) "persona_file" else "session";

    if (opts.init) {
        if (facet_name) |fname| {
            std.debug.print("zaif: session {s} uses facet \"{s}\"; write it with: zaif facet init {s}\n", .{ name, fname, fname });
            return 1;
        }
        if (Io.Dir.cwd().access(io, path, .{})) |_| {
            std.debug.print("zaif: persona file already exists: {s}\n", .{path});
            return 1;
        } else |_| {}
        Io.Dir.cwd().createDirPath(io, session_dir) catch |err| {
            std.debug.print("zaif: cannot create {s}: {s}\n", .{ session_dir, @errorName(err) });
            return 1;
        };
        // A session directory can hold transcripts; make it owner-only like
        // the directories a run creates (mkdir keeps whatever the umask gave).
        chmodOwnerOnly(a, base);
        chmodOwnerOnly(a, session_dir);
        Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = template, .flags = .{ .permissions = config.file_permissions } }) catch |err| {
            std.debug.print("zaif: cannot write {s}: {s}\n", .{ path, @errorName(err) });
            return 1;
        };
        std.debug.print("zaif: wrote {s}\nedit it; the next run reads it as the persona of session {s}\n", .{ path, name });
        return 0;
    }

    const note: ?Note = load(a, io, path, cfg.persona_max_chars) catch |err| {
        std.debug.print("zaif: cannot read persona file {s}: {s}\n", .{ path, @errorName(err) });
        return 1;
    };

    const file_exists = if (Io.Dir.cwd().access(io, path, .{})) |_| true else |_| false;

    var aw: std.Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    if (opts.json) {
        var om: std.json.ObjectMap = .{};
        try om.put(a, "path", .{ .string = path });
        try om.put(a, "session", .{ .string = name });
        try om.put(a, "exists", .{ .bool = file_exists });
        try om.put(a, "has_persona", .{ .bool = note != null });
        try om.put(a, "source", .{ .string = source });
        if (facet_name) |fname| try om.put(a, "facet", .{ .string = fname });
        if (note) |n| {
            try om.put(a, "chars", .{ .integer = @intCast(n.chars) });
            try om.put(a, "truncated", .{ .bool = n.truncated });
            try om.put(a, "text", .{ .string = n.text });
        }
        try std.json.Stringify.value(std.json.Value{ .object = om }, .{ .whitespace = .indent_2 }, w);
        try w.writeAll("\n");
    } else if (note) |n| {
        try w.print("persona: {s}\n", .{n.path});
        if (facet_name) |fname| {
            try w.print("source: facet \"{s}\" ({s})\n", .{ fname, path });
        } else if (from_config) {
            try w.writeAll("source: persona_file in config.json\n");
        } else {
            try w.writeAll("source: <session dir>/persona.md\n");
        }
        try w.print("chars: {d}{s}\n\n", .{ n.chars, if (n.truncated) " (clipped to persona_max_chars)" else "" });
        try w.writeAll(n.text);
        if (!std.mem.endsWith(u8, n.text, "\n")) try w.writeAll("\n");
    } else if (file_exists) {
        try w.print("the persona file at {s} is blank or still the --init template\n", .{path});
        try w.print("edit it to give session {s} a persona\n", .{name});
    } else {
        if (facet_name) |fname| {
            try w.print("no facet file at {s}\n", .{path});
            try w.print("write one with: zaif facet init {s}\n", .{fname});
        } else {
            try w.print("no persona file at {s}\n", .{path});
            try w.print("write one with: zaif persona --init --session {s}\n", .{name});
        }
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

test "the default persona file is the session's own persona.md" {
    const gpa = std.testing.allocator;
    const got = try defaultPath(gpa, "/ai/work");
    defer gpa.free(got);
    try std.testing.expectEqualStrings("/ai/work/persona.md", got);
}

test "a relative persona_file resolves against the AI directory root" {
    const gpa = std.testing.allocator;
    var cfg: config.Config = .{};
    const by_default = try pathFor(gpa, "/ai", "/ai/work", cfg);
    defer gpa.free(by_default);
    try std.testing.expectEqualStrings("/ai/work/persona.md", by_default);

    cfg.persona_file = "house/persona.md";
    const relative = try pathFor(gpa, "/ai", "/ai/work", cfg);
    defer gpa.free(relative);
    try std.testing.expectEqualStrings("/ai/house/persona.md", relative);

    cfg.persona_file = "/etc/zaif/persona.md";
    const absolute = try pathFor(gpa, "/ai", "/ai/work", cfg);
    defer gpa.free(absolute);
    try std.testing.expectEqualStrings("/etc/zaif/persona.md", absolute);
}

test "load reads a persona file, clips a long one and ignores the template" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dir = ".zig-cache/zaif-persona-test";
    try Io.Dir.cwd().createDirPath(io, dir);
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    const path = dir ++ "/persona.md";

    // Missing file: no persona, not an error.
    try std.testing.expect((try load(gpa, io, dir ++ "/nope.md", 0)) == null);

    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "# Tone\nBe brief.\n" });
    const note = (try load(gpa, io, path, 0)).?;
    defer freeNote(gpa, note);
    try std.testing.expect(std.mem.indexOf(u8, note.text, "Be brief.") != null);
    try std.testing.expect(!note.truncated);

    // The template is not a persona: an unedited --init costs no prompt space.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = template });
    try std.testing.expect((try load(gpa, io, path, 0)) == null);

    var long: [80]u8 = undefined;
    @memset(&long, 'x');
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = &long });
    const clipped = (try load(gpa, io, path, 10)).?;
    defer freeNote(gpa, clipped);
    try std.testing.expect(clipped.truncated);
    try std.testing.expect(std.mem.indexOf(u8, clipped.text, "[harness] the file is 80 chars") != null);
}
