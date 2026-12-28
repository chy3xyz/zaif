//! The person-dependent blocks of the system prompt: the persona (a named
//! facet, persona_file or persona.md) and the memory index whose default
//! directory follows the facet.

const std = @import("std");
const Io = std.Io;
const facet = @import("../facet.zig");
const memory = @import("../memory.zig");
const persona = @import("../persona.zig");
const session = @import("../session.zig");
const config = @import("../config.zig");
const output = @import("output.zig");
const util = @import("util.zig");

const Config = config.Config;
const Paths = session.Paths;
const stderrPrint = output.stderrPrint;
const ensureDirAll = util.ensureDirAll;
const chmodOwnerOnly = util.chmodOwnerOnly;

/// The person-dependent blocks of the system prompt: the persona (a named
/// facet, persona_file or persona.md) and the memory index whose default
/// directory follows the facet. Reads those files again on every call, so a
/// REPL /facet switch takes effect on the next request. `lead` is the rules
/// and tools note; `tail` is the project instructions.
pub fn composeSystemPrompt(
    alloc: std.mem.Allocator,
    io: Io,
    paths: Paths,
    cfg: Config,
    lead: []const u8,
    tail: []const u8,
) ![]const u8 {
    const memory_dir = try memory.dirFor(alloc, paths.base, paths.dir, cfg);
    defer alloc.free(memory_dir);
    ensureDirAll(alloc, memory_dir);
    chmodOwnerOnly(alloc, memory_dir);

    var out = try alloc.dupe(u8, lead);

    // The persona document: a named facet when the config says so, else the
    // session's persona.md or persona_file. A facet also moves the default
    // memory store to <AI root>/memory (memory.dirFor).
    {
        const facet_name = facet.configured(cfg);
        const persona_path = if (facet_name) |fname|
            try facet.pathFor(alloc, paths.base, cfg, fname)
        else
            try persona.pathFor(alloc, paths.base, paths.dir, cfg);
        defer alloc.free(persona_path);
        const persona_note: ?persona.Note = persona.load(alloc, io, persona_path, cfg.persona_max_chars) catch |err| blk: {
            stderrPrint("zaif: cannot read {s} {s}: {s}\n", .{ if (facet_name != null) "facet file" else "persona file", persona_path, @errorName(err) });
            break :blk null;
        };
        defer if (persona_note) |p| alloc.free(p.text);
        if (persona_note) |p| {
            stderrPrint("[harness] {s}: {s} ({d} chars{s})\n", .{
                if (facet_name != null) "facet" else "persona",
                p.path,
                p.chars,
                if (p.truncated) ", truncated" else "",
            });
            const block = try persona.renderBlock(alloc, p);
            const joined = try std.fmt.allocPrint(alloc, "{s}{s}", .{ out, block });
            alloc.free(block);
            alloc.free(out);
            out = joined;
        } else if (facet_name) |fname| {
            // A configured facet that is missing or blank is worth a note: the run
            // still works, but the voice the settings promise is not there.
            if (Io.Dir.cwd().access(io, persona_path, .{})) |_| {
                stderrPrint("[harness] facet \"{s}\": {s} is blank or still the --init template; no persona block\n", .{ fname, persona_path });
            } else |_| {
                stderrPrint("[harness] facet \"{s}\": no file at {s}; no persona block\n", .{ fname, persona_path });
            }
        }
    }

    // The long-term memory index the agent curates across runs, plus the
    // names of the note files beside it.
    {
        const memory_note: ?memory.Note = memory.loadIndex(alloc, io, memory_dir, cfg.memory_max_chars) catch |err| blk: {
            stderrPrint("zaif: cannot read the memory index in {s}: {s}\n", .{ memory_dir, @errorName(err) });
            break :blk null;
        };
        defer if (memory_note) |n| memory.freeNote(alloc, n);
        const memory_notes = memory.listNotes(alloc, io, memory_dir) catch |err| blk: {
            stderrPrint("zaif: cannot list the memory notes in {s}: {s}\n", .{ memory_dir, @errorName(err) });
            break :blk try alloc.alloc([]u8, 0);
        };
        defer memory.freeNotes(alloc, memory_notes);
        const mem_block = try memory.renderBlock(alloc, memory_dir, memory_note, memory_notes);
        const joined = try std.fmt.allocPrint(alloc, "{s}{s}", .{ out, mem_block });
        alloc.free(mem_block);
        alloc.free(out);
        out = joined;
    }

    if (tail.len == 0) return out;
    const finished = try std.fmt.allocPrint(alloc, "{s}{s}", .{ out, tail });
    alloc.free(out);
    return finished;
}

test "a prompt rebuild picks up the facet and the shared memory store" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dir = ".zig-cache/zaif-facet-switch-test";
    const session_dir = dir ++ "/session";
    Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};

    try Io.Dir.cwd().createDirPath(io, session_dir ++ "/memory");
    try Io.Dir.cwd().createDirPath(io, dir ++ "/memory");
    try Io.Dir.cwd().createDirPath(io, dir ++ "/facets");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = session_dir ++ "/persona.md", .data = "You are a patient teacher.\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = session_dir ++ "/memory/index.md", .data = "- SESSION-ONLY fact\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = dir ++ "/memory/index.md", .data = "- SHARED-FACET fact\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = dir ++ "/facets/engineer.md", .data = "You are a terse engineer.\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = dir ++ "/facets/poet.md", .data = "You are a short-verse poet.\n" });

    const paths = Paths{
        .base = dir,
        .dir = session_dir,
        .transcript = session_dir ++ "/transcript.json",
        .config = session_dir ++ "/config.json",
        .meta = session_dir ++ "/state/meta.json",
        .last_good = session_dir ++ "/state/transcript.last_good.json",
        .lock = session_dir ++ "/state/lock",
        .log_dir = session_dir ++ "/log",
        .result = session_dir ++ "/log/result.md",
    };
    var cfg: Config = .{};

    // No facet: the session persona and its own memory store.
    const before = try composeSystemPrompt(gpa, io, paths, cfg, "LEAD", "TAIL");
    defer gpa.free(before);
    try std.testing.expect(std.mem.indexOf(u8, before, "patient teacher") != null);
    try std.testing.expect(std.mem.indexOf(u8, before, "SESSION-ONLY fact") != null);
    try std.testing.expect(std.mem.indexOf(u8, before, "SHARED-FACET fact") == null);
    try std.testing.expect(std.mem.startsWith(u8, before, "LEAD"));
    try std.testing.expect(std.mem.endsWith(u8, before, "TAIL"));

    // A facet replaces the persona and moves the default memory store to
    // <AI root>/memory; the next rebuild picks up a different facet.
    cfg.facet = "engineer";
    const eng = try composeSystemPrompt(gpa, io, paths, cfg, "LEAD", "TAIL");
    defer gpa.free(eng);
    try std.testing.expect(std.mem.indexOf(u8, eng, "terse engineer") != null);
    try std.testing.expect(std.mem.indexOf(u8, eng, "patient teacher") == null);
    try std.testing.expect(std.mem.indexOf(u8, eng, "SHARED-FACET fact") != null);
    try std.testing.expect(std.mem.indexOf(u8, eng, "SESSION-ONLY fact") == null);
    try std.testing.expect(std.mem.indexOf(u8, eng, "Directory: $ZAIF_MEMORY_DIR") != null);
    try std.testing.expect(std.mem.indexOf(u8, eng, dir) == null);

    cfg.facet = "poet";
    const poet = try composeSystemPrompt(gpa, io, paths, cfg, "LEAD", "TAIL");
    defer gpa.free(poet);
    try std.testing.expect(std.mem.indexOf(u8, poet, "short-verse poet") != null);
    try std.testing.expect(std.mem.indexOf(u8, poet, "terse engineer") == null);
    try std.testing.expect(std.mem.indexOf(u8, poet, "SHARED-FACET fact") != null);
}
