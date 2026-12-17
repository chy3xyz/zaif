//! Facets: named persona voices, stored as `<AI root>/facets/<name>.md`.
//!
//! `facet` in a session config picks one. Its text replaces the session's
//! `persona.md` (or `persona_file`) as the `## Persona` block of the system
//! prompt, and the default memory store becomes `<AI root>/memory`, shared by
//! every facet. `facets_dir` overrides where the files live.

const std = @import("std");
const Io = std.Io;
const config = @import("config.zig");
const session_mod = @import("session.zig");

pub const max_name_len: usize = 32;
pub const summary_max_chars: usize = 120;

/// Written by `zaif facet init NAME`. Like the persona template, a file that
/// is still exactly this template counts as no persona, so an unedited init
/// costs no prompt space.
pub const template =
    \\# Facet
    \\
    \\<!-- Replace this with the voice of this facet: values, tone, standing instructions.
    \\     Every line reaches the system prompt on every request, so keep it short. -->
    \\
    \\
;

/// Facet names become file names: one path component of at most 32 lowercase
/// letters, digits, dots, underscores or dashes, never starting with a dot.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_len) return false;
    if (name[0] == '.') return false;
    for (name) |c| switch (c) {
        'a'...'z', '0'...'9', '.', '_', '-' => {},
        else => return false,
    };
    return true;
}

/// The facet a config names, or null when `facet` is unset or empty.
pub fn configured(cfg: config.Config) ?[]const u8 {
    if (cfg.facet) |name| if (name.len > 0) return name;
    return null;
}

/// The facets directory: `facets_dir` when set (an absolute path, or one
/// relative to the AI directory root), else `<AI root>/facets`.
pub fn dirFor(alloc: std.mem.Allocator, base: []const u8, cfg: config.Config) ![]const u8 {
    if (cfg.facets_dir) |d| if (d.len > 0) {
        if (std.fs.path.isAbsolute(d)) return alloc.dupe(u8, d);
        return std.fmt.allocPrint(alloc, "{s}/{s}", .{ base, d });
    };
    return std.fmt.allocPrint(alloc, "{s}/facets", .{base});
}

pub fn pathIn(alloc: std.mem.Allocator, dir: []const u8, name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(alloc, "{s}/{s}.md", .{ dir, name });
}

/// The file a facet name reads: `<facets dir>/<name>.md`.
pub fn pathFor(alloc: std.mem.Allocator, base: []const u8, cfg: config.Config, name: []const u8) ![]const u8 {
    const dir = try dirFor(alloc, base, cfg);
    defer alloc.free(dir);
    return pathIn(alloc, dir, name);
}

pub const Entry = struct {
    name: []const u8,
    path: []const u8,
    summary: []const u8,
    exists: bool,
};

/// The first non-blank line of a facet file, stripped of leading heading
/// markers. An unreadable file has no summary rather than failing the list.
fn firstLine(alloc: std.mem.Allocator, io: Io, path: []const u8) ![]const u8 {
    const text = Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(4096)) catch return alloc.dupe(u8, "");
    defer alloc.free(text);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r#");
        if (trimmed.len == 0) continue;
        return alloc.dupe(u8, trimmed[0..@min(trimmed.len, summary_max_chars)]);
    }
    return alloc.dupe(u8, "");
}

/// The valid `*.md` facet files directly inside `dir`, sorted by name. A
/// missing directory means no facets, not an error.
pub fn list(alloc: std.mem.Allocator, io: Io, dir: []const u8) ![]Entry {
    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |n| alloc.free(n);
        names.deinit(alloc);
    }

    var d = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return alloc.alloc(Entry, 0);
    defer d.close(io);
    var it = d.iterate();
    while (try it.next(io)) |ent| {
        if (ent.kind != .file) continue;
        if (!std.mem.endsWith(u8, ent.name, ".md")) continue;
        const stem = ent.name[0 .. ent.name.len - 3];
        if (!validName(stem)) continue;
        try names.append(alloc, try alloc.dupe(u8, stem));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);

    var out: std.ArrayList(Entry) = .empty;
    errdefer {
        for (out.items) |e| {
            alloc.free(e.name);
            alloc.free(e.path);
            alloc.free(e.summary);
        }
        out.deinit(alloc);
    }
    for (names.items) |name| {
        const path = try pathIn(alloc, dir, name);
        errdefer alloc.free(path);
        const summary = try firstLine(alloc, io, path);
        errdefer alloc.free(summary);
        const owned = try alloc.dupe(u8, name);
        errdefer alloc.free(owned);
        try out.append(alloc, .{ .name = owned, .path = path, .summary = summary, .exists = true });
    }
    return out.toOwnedSlice(alloc);
}

pub fn freeEntries(alloc: std.mem.Allocator, entries: []Entry) void {
    for (entries) |e| {
        alloc.free(e.name);
        alloc.free(e.path);
        alloc.free(e.summary);
    }
    alloc.free(entries);
}

pub const Options = struct {
    action: ?[]const u8 = null,
    name: ?[]const u8 = null,
    session: ?[]const u8 = null,
    json: bool = false,
};

fn invalidName(name: []const u8) u8 {
    std.debug.print("zaif: invalid facet name \"{s}\": use 1-32 lowercase letters, digits, '.', '_' or '-', not starting with '.'\n", .{name});
    return 2;
}

/// `zaif facet list [--json] [--session NAME]`, `zaif facet init NAME`,
/// `zaif facet use NAME --session SESSION`.
pub fn run(alloc: std.mem.Allocator, io: Io, opts: Options) !u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const action = opts.action orelse {
        std.debug.print("zaif facet: use 'list', 'init NAME' or 'use NAME --session SESSION'\n", .{});
        return 2;
    };
    const base = try session_mod.resolveBase(a);

    if (std.mem.eql(u8, action, "use")) {
        return useCommand(a, io, base, opts.name, opts.session orelse "default");
    }
    if (!std.mem.eql(u8, action, "list") and !std.mem.eql(u8, action, "init")) {
        std.debug.print("zaif facet: unknown action \"{s}\" (use list, init NAME or use NAME)\n", .{action});
        return 2;
    }

    // A session's own config can move `facets_dir` (the shared config holds
    // it for everyone else); resolve it the same way a run would.
    var cfg: config.Config = undefined;
    if (opts.session) |sname| {
        if (!session_mod.validSessionName(sname)) {
            std.debug.print("zaif: invalid session name \"{s}\"\n", .{sname});
            return 2;
        }
        const p = try std.fmt.allocPrint(a, "{s}/{s}/config.json", .{ base, sname });
        cfg = try config.loadSessionConfig(a, base, p, io);
    } else {
        const p = try std.fmt.allocPrint(a, "{s}/config.json", .{base});
        cfg = try config.loadConfig(a, p, io);
    }

    if (std.mem.eql(u8, action, "init")) return initCommand(a, io, base, cfg, opts.name);
    return listCommand(a, io, base, cfg, opts);
}

fn listCommand(a: std.mem.Allocator, io: Io, base: []const u8, cfg: config.Config, opts: Options) !u8 {
    const dir = try dirFor(a, base, cfg);
    var entries: std.ArrayList(Entry) = .empty;
    const found = try list(a, io, dir);
    try entries.appendSlice(a, found);

    const selected = configured(cfg);
    if (selected) |sel| {
        var present = false;
        for (entries.items) |e| {
            if (std.mem.eql(u8, e.name, sel)) {
                present = true;
                break;
            }
        }
        if (!present) {
            // A session can point at a facet whose file is missing; showing it
            // as missing is exactly what a list is for.
            try entries.append(a, .{
                .name = sel,
                .path = try pathFor(a, base, cfg, sel),
                .summary = "",
                .exists = false,
            });
        }
    }

    var aw: std.Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    if (opts.json) {
        var om: std.json.ObjectMap = .{};
        try om.put(a, "dir", .{ .string = dir });
        if (opts.session) |sname| try om.put(a, "session", .{ .string = sname });
        if (selected) |sel| try om.put(a, "selected", .{ .string = sel });
        var arr = std.json.Array.init(a);
        for (entries.items) |e| {
            var em: std.json.ObjectMap = .{};
            try em.put(a, "name", .{ .string = e.name });
            try em.put(a, "path", .{ .string = e.path });
            try em.put(a, "summary", .{ .string = e.summary });
            try em.put(a, "exists", .{ .bool = e.exists });
            try arr.append(.{ .object = em });
        }
        try om.put(a, "facets", .{ .array = arr });
        try std.json.Stringify.value(std.json.Value{ .object = om }, .{ .whitespace = .indent_2 }, w);
        try w.writeAll("\n");
    } else if (entries.items.len == 0) {
        try w.print("no facets in {s}\nwrite one with: zaif facet init NAME\n", .{dir});
    } else {
        try w.print("facets in {s}\n", .{dir});
        for (entries.items) |e| {
            try w.print("{s}  {s}", .{ e.name, if (e.summary.len > 0) e.summary else "(no summary)" });
            if (!e.exists) try w.writeAll("  [missing file]");
            try w.writeAll("\n");
            try w.print("  path: {s}\n", .{e.path});
        }
    }
    stdoutWrite(aw.written());
    return 0;
}

fn initCommand(a: std.mem.Allocator, io: Io, base: []const u8, cfg: config.Config, name_opt: ?[]const u8) !u8 {
    const name = name_opt orelse {
        std.debug.print("zaif facet init needs a NAME\n", .{});
        return 2;
    };
    if (!validName(name)) return invalidName(name);
    const dir = try dirFor(a, base, cfg);
    const path = try pathIn(a, dir, name);
    if (Io.Dir.cwd().access(io, path, .{})) |_| {
        std.debug.print("zaif: facet file already exists: {s}\n", .{path});
        return 1;
    } else |_| {}
    Io.Dir.cwd().createDirPath(io, dir) catch |err| {
        std.debug.print("zaif: cannot create {s}: {s}\n", .{ dir, @errorName(err) });
        return 1;
    };
    chmodOwnerOnly(a, base);
    chmodOwnerOnly(a, dir);
    Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = template, .flags = .{ .permissions = config.file_permissions } }) catch |err| {
        std.debug.print("zaif: cannot write {s}: {s}\n", .{ path, @errorName(err) });
        return 1;
    };
    std.debug.print("zaif: wrote {s}\nedit it; then: zaif facet use {s} --session SESSION\n", .{ path, name });
    return 0;
}

fn useCommand(a: std.mem.Allocator, io: Io, base: []const u8, name_opt: ?[]const u8, sname: []const u8) !u8 {
    const name = name_opt orelse {
        std.debug.print("zaif facet use needs a NAME\n", .{});
        return 2;
    };
    if (!validName(name)) return invalidName(name);
    if (!session_mod.validSessionName(sname)) {
        std.debug.print("zaif: invalid session name \"{s}\"\n", .{sname});
        return 2;
    }
    const session_dir = try std.fmt.allocPrint(a, "{s}/{s}", .{ base, sname });
    const cfg_path = try std.fmt.allocPrint(a, "{s}/config.json", .{session_dir});
    const cfg = try config.loadSessionConfig(a, base, cfg_path, io);
    const path = try pathFor(a, base, cfg, name);
    if (Io.Dir.cwd().access(io, path, .{})) |_| {} else |_| {
        std.debug.print("zaif: no facet file at {s}\nwrite one with: zaif facet init {s}\n", .{ path, name });
        return 1;
    }
    Io.Dir.cwd().createDirPath(io, session_dir) catch |err| {
        std.debug.print("zaif: cannot create {s}: {s}\n", .{ session_dir, @errorName(err) });
        return 1;
    };
    chmodOwnerOnly(a, base);
    chmodOwnerOnly(a, session_dir);
    if (!try setFacetInConfig(a, io, cfg_path, name)) return 1;
    std.debug.print("zaif: session {s} now uses facet \"{s}\"\n  config: {s}\n  reads: {s}\n", .{ sname, name, cfg_path, path });
    return 0;
}

/// Set only the `facet` key of a session's config.json, leaving every other
/// field (and any key this build does not know) as it was. A new file holds
/// just that key: the shared config still supplies the rest.
fn setFacetInConfig(a: std.mem.Allocator, io: Io, cfg_path: []const u8, name: []const u8) !bool {
    var om: std.json.ObjectMap = .{};
    if (Io.Dir.cwd().readFileAlloc(io, cfg_path, a, .limited(1 << 20))) |raw| {
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{}) catch {
            std.debug.print("zaif: {s} is not valid JSON; refusing to change it\n", .{cfg_path});
            return false;
        };
        if (parsed != .object) {
            std.debug.print("zaif: {s} is not a JSON object; refusing to change it\n", .{cfg_path});
            return false;
        }
        om = parsed.object;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
    try om.put(a, "facet", .{ .string = name });
    var aw: std.Io.Writer.Allocating = .init(a);
    try std.json.Stringify.value(std.json.Value{ .object = om }, .{ .whitespace = .indent_1 }, &aw.writer);
    try aw.writer.writeAll("\n");
    Io.Dir.cwd().writeFile(io, .{ .sub_path = cfg_path, .data = aw.written(), .flags = .{ .permissions = config.file_permissions } }) catch |err| {
        std.debug.print("zaif: cannot write {s}: {s}\n", .{ cfg_path, @errorName(err) });
        return false;
    };
    return true;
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

test "facet names are one safe file name" {
    try std.testing.expect(validName("engineer"));
    try std.testing.expect(validName("a"));
    try std.testing.expect(validName("release.manager_2-x"));
    var longest: [max_name_len]u8 = undefined;
    @memset(&longest, 'a');
    try std.testing.expect(validName(longest[0..]));
    var too_long: [max_name_len + 1]u8 = undefined;
    @memset(&too_long, 'a');
    try std.testing.expect(!validName(&too_long));

    try std.testing.expect(!validName(""));
    try std.testing.expect(!validName(".hidden"));
    try std.testing.expect(!validName(".."));
    try std.testing.expect(!validName("a/b"));
    try std.testing.expect(!validName("a\\b"));
    try std.testing.expect(!validName("Engineer"));
    try std.testing.expect(!validName("with space"));
}

test "facet paths follow facets_dir, relative to the AI directory root" {
    const gpa = std.testing.allocator;
    var cfg: config.Config = .{};
    const by_default = try pathFor(gpa, "/ai", cfg, "engineer");
    defer gpa.free(by_default);
    try std.testing.expectEqualStrings("/ai/facets/engineer.md", by_default);

    cfg.facets_dir = "voices";
    const relative = try pathFor(gpa, "/ai", cfg, "engineer");
    defer gpa.free(relative);
    try std.testing.expectEqualStrings("/ai/voices/engineer.md", relative);

    cfg.facets_dir = "/etc/zaif/facets";
    const absolute = try pathFor(gpa, "/ai", cfg, "engineer");
    defer gpa.free(absolute);
    try std.testing.expectEqualStrings("/etc/zaif/facets/engineer.md", absolute);

    const d = try dirFor(gpa, "/ai", .{});
    defer gpa.free(d);
    try std.testing.expectEqualStrings("/ai/facets", d);
}

test "facet listing is sorted, valid and carries the first line" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dir = ".zig-cache/zaif-facet-list";
    try Io.Dir.cwd().createDirPath(io, dir);
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = dir ++ "/b.md", .data = "\n# Second voice\nmore\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = dir ++ "/a.md", .data = "# First voice\nmore\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = dir ++ "/x.txt", .data = "not a facet" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = dir ++ "/.hidden.md", .data = "hidden" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = dir ++ "/BAD.md", .data = "uppercase is not a name" });

    const entries = try list(gpa, io, dir);
    defer freeEntries(gpa, entries);
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("a", entries[0].name);
    try std.testing.expectEqualStrings("First voice", entries[0].summary);
    try std.testing.expect(entries[0].exists);
    try std.testing.expect(std.mem.endsWith(u8, entries[0].path, "/a.md"));
    try std.testing.expectEqualStrings("b", entries[1].name);
    try std.testing.expectEqualStrings("Second voice", entries[1].summary);

    // A missing facets directory is no facets, not an error.
    const none = try list(gpa, io, dir ++ "/nope");
    defer freeEntries(gpa, none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "the facet starter template is not a persona" {
    const persona = @import("persona.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dir = ".zig-cache/zaif-facet-template";
    try Io.Dir.cwd().createDirPath(io, dir);
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    const path = dir ++ "/engineer.md";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = template });
    try std.testing.expect((try persona.load(gpa, io, path, 0)) == null);
}
