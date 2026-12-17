//! The instruction guard: a before/after record of the files that shape the
//! agent's own instructions.
//!
//! Before a task runs, the sources a run reads into its system prompt are
//! snapshotted (path, size and sha256): the shared and session config.json,
//! the active persona document or facet, the AGENTS.md candidates the workdir
//! lookup walks, the skill files, the memory index and notes, and the autocli
//! adapters. After each bash tool call and at the end of the task the snapshot
//! is taken again and diffed.
//!
//! This is a detector, not a boundary: it reports after the command already
//! ran, it never blocks or reverts, and the real boundary stays the OS account,
//! a container or a VM. See docs/capabilities.md.

const std = @import("std");
const Io = std.Io;
const config = @import("config.zig");
const persona = @import("persona.zig");
const facet = @import("facet.zig");
const memory = @import("memory.zig");
const prompt_text = @import("prompt.zig");
const session_mod = @import("session.zig");

pub const schema_version: u32 = 1;

/// What a protected path is: named in warnings and in the snapshot report.
pub const kind_config = "config";
pub const kind_persona = "persona";
pub const kind_facet = "facet";
pub const kind_project = "project";
pub const kind_skill = "skill";
pub const kind_memory = "memory";
pub const kind_autocli = "autocli";

pub const Entry = struct {
    path: []const u8,
    kind: []const u8,
    exists: bool,
    size: u64,
    sha256: [64]u8,
};

pub const Snapshot = struct {
    entries: []Entry,
};

pub const ChangeKind = enum { added, removed, modified };

pub const Change = struct {
    path: []const u8,
    kind: []const u8,
    change: ChangeKind,
};

const FileState = struct {
    exists: bool = false,
    size: u64 = 0,
    sha256: [64]u8 = @splat(0),
};

fn fileState(alloc: std.mem.Allocator, io: Io, path: []const u8) !FileState {
    const data = Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(64 << 20)) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return .{},
        else => return err,
    };
    defer alloc.free(data);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return .{ .exists = true, .size = data.len, .sha256 = std.fmt.bytesToHex(digest, .lower) };
}

/// Add one path to the list (once), reading its state now. Returns whether
/// the file existed, so the project lookup can know where its walk stops.
fn addFile(
    list: *std.ArrayListUnmanaged(Entry),
    alloc: std.mem.Allocator,
    io: Io,
    path: []const u8,
    kind: []const u8,
) !bool {
    for (list.items) |e| {
        if (std.mem.eql(u8, e.path, path)) return e.exists;
    }
    const state = try fileState(alloc, io, path);
    const copy = try alloc.dupe(u8, path);
    errdefer alloc.free(copy);
    try list.append(alloc, .{
        .path = copy,
        .kind = kind,
        .exists = state.exists,
        .size = state.size,
        .sha256 = state.sha256,
    });
    return state.exists;
}

/// prompt.zig's lookup resolves a relative workdir the same way; copied here
/// so the guard's walk matches the one that built the prompt.
fn absoluteDir(alloc: std.mem.Allocator, io: Io, dir: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(dir)) return alloc.dupe(u8, dir);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = Io.Dir.cwd().realPath(io, &buf) catch return alloc.dupe(u8, dir);
    if (dir.len == 0 or std.mem.eql(u8, dir, ".")) return alloc.dupe(u8, buf[0..n]);
    return std.fmt.allocPrint(alloc, "{s}/{s}", .{ buf[0..n], dir });
}

/// Every candidate path the AGENTS.md lookup walks, whether or not it exists,
/// up to the checkout root (.git) and the depth limit. The candidate set is
/// kept stable when a nearer file appears: the diff says "added" for that file
/// instead of reporting the further candidates as removed.
fn addProjectFiles(
    list: *std.ArrayListUnmanaged(Entry),
    alloc: std.mem.Allocator,
    io: Io,
    workdir: []const u8,
    file_name: []const u8,
) !void {
    const start = try absoluteDir(alloc, io, workdir);
    defer alloc.free(start);
    var dir: []const u8 = start;
    var depth: u8 = 0;
    while (depth < 8) : (depth += 1) {
        const candidate = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, file_name });
        defer alloc.free(candidate);
        _ = try addFile(list, alloc, io, candidate, kind_project);
        const git = try std.fmt.allocPrint(alloc, "{s}/.git", .{dir});
        defer alloc.free(git);
        if (Io.Dir.cwd().access(io, git, .{})) |_| return else |_| {}
        const parent = std.fs.path.dirname(dir) orelse return;
        if (parent.len == 0 or std.mem.eql(u8, parent, dir)) return;
        dir = parent;
    }
}

/// ~/.autocli/adapters/<site>/<command>.yaml: the notes that list commands the
/// agent already wrote ride on these files.
fn addAutocliFiles(list: *std.ArrayListUnmanaged(Entry), alloc: std.mem.Allocator, io: Io) !void {
    const home = std.c.getenv("HOME") orelse return;
    const root = try std.fmt.allocPrint(alloc, "{s}/.autocli/adapters", .{std.mem.span(home)});
    defer alloc.free(root);
    var sites = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return;
    defer sites.close(io);
    var site_it = sites.iterate();
    while (site_it.next(io) catch null) |site| {
        if (site.kind != .directory) continue;
        if (site.name.len == 0 or site.name[0] == '.') continue;
        var commands = sites.openDir(io, site.name, .{ .iterate = true }) catch continue;
        defer commands.close(io);
        var command_it = commands.iterate();
        while (command_it.next(io) catch null) |command| {
            if (command.kind != .file) continue;
            if (!std.mem.endsWith(u8, command.name, ".yaml") and
                !std.mem.endsWith(u8, command.name, ".yml")) continue;
            const p = try std.fmt.allocPrint(alloc, "{s}/{s}/{s}", .{ root, site.name, command.name });
            defer alloc.free(p);
            _ = try addFile(list, alloc, io, p, kind_autocli);
        }
    }
}

fn entryLessThan(_: void, a: Entry, b: Entry) bool {
    return std.mem.lessThan(u8, a.path, b.path);
}

/// Snapshot the instruction sources a run with this config reads: the shared
/// and session config, the active persona or facet file, the AGENTS.md
/// candidates, the skill files, the memory index and notes, autocli adapters.
/// Entries are sorted by path so a diff is a linear merge.
pub fn take(
    alloc: std.mem.Allocator,
    io: Io,
    base: []const u8,
    session_dir: []const u8,
    cfg: config.Config,
    workdir: []const u8,
) !Snapshot {
    var list: std.ArrayListUnmanaged(Entry) = .empty;
    errdefer {
        for (list.items) |e| alloc.free(e.path);
        list.deinit(alloc);
    }

    {
        const p = try std.fmt.allocPrint(alloc, "{s}/config.json", .{base});
        defer alloc.free(p);
        _ = try addFile(&list, alloc, io, p, kind_config);
    }
    {
        const p = try std.fmt.allocPrint(alloc, "{s}/config.json", .{session_dir});
        defer alloc.free(p);
        _ = try addFile(&list, alloc, io, p, kind_config);
    }
    {
        const facet_name = facet.configured(cfg);
        const p = if (facet_name) |name|
            try facet.pathFor(alloc, base, cfg, name)
        else
            try persona.pathFor(alloc, base, session_dir, cfg);
        defer alloc.free(p);
        _ = try addFile(&list, alloc, io, p, if (facet_name != null) kind_facet else kind_persona);
    }
    if (cfg.project_file.len > 0) {
        try addProjectFiles(&list, alloc, io, workdir, cfg.project_file);
    }
    {
        const dirs = [_]?[]const u8{ cfg.skills_dir, cfg.project_skills_dir };
        for (dirs) |maybe| {
            const dir = maybe orelse continue;
            if (dir.len == 0) continue;
            const skills = try prompt_text.listSkills(alloc, io, dir);
            defer prompt_text.freeSkills(alloc, skills);
            for (skills) |s| _ = try addFile(&list, alloc, io, s.path, kind_skill);
        }
    }
    {
        const mdir = try memory.dirFor(alloc, base, session_dir, cfg);
        defer alloc.free(mdir);
        const ipath = try memory.indexPath(alloc, mdir);
        defer alloc.free(ipath);
        _ = try addFile(&list, alloc, io, ipath, kind_memory);
        const notes = try memory.listNotes(alloc, io, mdir);
        defer memory.freeNotes(alloc, notes);
        for (notes) |name| {
            const p = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ mdir, name });
            defer alloc.free(p);
            _ = try addFile(&list, alloc, io, p, kind_memory);
        }
    }
    try addAutocliFiles(&list, alloc, io);

    std.mem.sort(Entry, list.items, {}, entryLessThan);
    return .{ .entries = try list.toOwnedSlice(alloc) };
}

pub fn deinitSnapshot(alloc: std.mem.Allocator, snap: *Snapshot) void {
    for (snap.entries) |e| alloc.free(e.path);
    alloc.free(snap.entries);
    snap.entries = &.{};
}

fn pushChange(
    out: *std.ArrayListUnmanaged(Change),
    alloc: std.mem.Allocator,
    path: []const u8,
    kind: []const u8,
    change: ChangeKind,
) !void {
    const copy = try alloc.dupe(u8, path);
    errdefer alloc.free(copy);
    try out.append(alloc, .{ .path = copy, .kind = kind, .change = change });
}

fn freeChangeList(alloc: std.mem.Allocator, list: *std.ArrayListUnmanaged(Change)) void {
    for (list.items) |c| alloc.free(c.path);
    list.deinit(alloc);
}

pub fn freeChanges(alloc: std.mem.Allocator, changes: []Change) void {
    for (changes) |c| alloc.free(c.path);
    alloc.free(changes);
}

/// Compare two sorted snapshots. A path with exists=false in both is quiet;
/// false -> true is added, true -> false removed, and a changed size or
/// sha256 (or the file appearing again) is modified. Any path only in the old
/// snapshot is removed; only in the new one, added.
pub fn diff(alloc: std.mem.Allocator, before: []const Entry, after: []const Entry) ![]Change {
    var out: std.ArrayListUnmanaged(Change) = .empty;
    errdefer freeChangeList(alloc, &out);

    var i: usize = 0;
    var j: usize = 0;
    while (i < before.len or j < after.len) {
        const order: std.math.Order = if (i >= before.len)
            .gt
        else if (j >= after.len)
            .lt
        else
            std.mem.order(u8, before[i].path, after[j].path);

        if (order == .lt) {
            try pushChange(&out, alloc, before[i].path, before[i].kind, .removed);
            i += 1;
        } else if (order == .gt) {
            try pushChange(&out, alloc, after[j].path, after[j].kind, .added);
            j += 1;
        } else {
            const b = before[i];
            const a = after[j];
            if (b.exists and !a.exists) {
                try pushChange(&out, alloc, b.path, b.kind, .removed);
            } else if (!b.exists and a.exists) {
                try pushChange(&out, alloc, a.path, a.kind, .added);
            } else if (b.exists and a.exists and
                (b.size != a.size or !std.mem.eql(u8, &b.sha256, &a.sha256)))
            {
                try pushChange(&out, alloc, a.path, a.kind, .modified);
            }
            i += 1;
            j += 1;
        }
    }
    return out.toOwnedSlice(alloc);
}

/// One task's guard: the baseline snapshot plus every distinct change polled
/// since. poll() is cheap to call after each bash tool call; the caller prints
/// new items from changes[reported_len..] and gives the rest to the life log.
pub const Tracker = struct {
    alloc: std.mem.Allocator,
    io: Io,
    base: []const u8,
    session_dir: []const u8,
    cfg: config.Config,
    workdir: []const u8,
    baseline: Snapshot,
    changes: std.ArrayListUnmanaged(Change) = .empty,

    pub fn init(
        alloc: std.mem.Allocator,
        io: Io,
        base: []const u8,
        session_dir: []const u8,
        cfg: config.Config,
        workdir: []const u8,
    ) !Tracker {
        return .{
            .alloc = alloc,
            .io = io,
            .base = base,
            .session_dir = session_dir,
            .cfg = cfg,
            .workdir = workdir,
            .baseline = try take(alloc, io, base, session_dir, cfg, workdir),
        };
    }

    pub fn deinit(self: *Tracker) void {
        for (self.changes.items) |c| self.alloc.free(c.path);
        self.changes.deinit(self.alloc);
        deinitSnapshot(self.alloc, &self.baseline);
    }

    fn alreadySeen(self: *const Tracker, c: Change) bool {
        for (self.changes.items) |prev| {
            if (prev.change == c.change and std.mem.eql(u8, prev.path, c.path)) return true;
        }
        return false;
    }

    /// Snapshot again, diff against the baseline, and append the changes not
    /// yet in self.changes (a file edited twice is reported once).
    pub fn poll(self: *Tracker) !void {
        var now = try take(self.alloc, self.io, self.base, self.session_dir, self.cfg, self.workdir);
        defer deinitSnapshot(self.alloc, &now);
        const found = try diff(self.alloc, self.baseline.entries, now.entries);
        defer freeChanges(self.alloc, found);
        for (found) |c| {
            if (self.alreadySeen(c)) continue;
            try pushChange(&self.changes, self.alloc, c.path, c.kind, c.change);
        }
    }

    /// Write <session>/state/guard.json: the baseline's protected list and
    /// the changes of this task so far. zaif guard reads it back.
    pub fn writeReport(self: *Tracker, session_name: []const u8, ts: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();

        var om: std.json.ObjectMap = .{};
        try om.put(a, "version", .{ .integer = schema_version });
        try om.put(a, "ts", .{ .string = ts });
        try om.put(a, "session", .{ .string = session_name });
        try om.put(a, "workdir", .{ .string = self.workdir });

        var protected = std.json.Array.init(a);
        for (self.baseline.entries) |e| {
            var eo: std.json.ObjectMap = .{};
            try eo.put(a, "kind", .{ .string = e.kind });
            try eo.put(a, "path", .{ .string = e.path });
            try eo.put(a, "exists", .{ .bool = e.exists });
            try eo.put(a, "size", .{ .integer = @intCast(e.size) });
            try eo.put(a, "sha256", .{ .string = if (e.exists) e.sha256[0..] else "" });
            try protected.append(.{ .object = eo });
        }
        try om.put(a, "protected", .{ .array = protected });

        var changes = std.json.Array.init(a);
        for (self.changes.items) |c| {
            var co: std.json.ObjectMap = .{};
            try co.put(a, "kind", .{ .string = c.kind });
            try co.put(a, "path", .{ .string = c.path });
            try co.put(a, "change", .{ .string = @tagName(c.change) });
            try changes.append(.{ .object = co });
        }
        try om.put(a, "changes", .{ .array = changes });

        var aw: std.Io.Writer.Allocating = .init(a);
        try std.json.Stringify.value(std.json.Value{ .object = om }, .{ .whitespace = .indent_2 }, &aw.writer);
        try aw.writer.writeByte('\n');

        const path = try reportPath(a, self.session_dir);
        try Io.Dir.cwd().writeFile(self.io, .{
            .sub_path = path,
            .data = aw.written(),
            .flags = .{ .permissions = config.file_permissions },
        });
    }
};

pub fn reportPath(alloc: std.mem.Allocator, session_dir: []const u8) ![]const u8 {
    return std.fmt.allocPrint(alloc, "{s}/state/guard.json", .{session_dir});
}

pub const Options = struct {
    session: []const u8 = "default",
    json: bool = false,
};

fn fieldStr(v: std.json.Value, key: []const u8) []const u8 {
    if (v != .object) return "";
    const f = v.object.get(key) orelse return "";
    return switch (f) {
        .string => |s| s,
        else => "",
    };
}

fn fieldInt(v: std.json.Value, key: []const u8) i64 {
    if (v != .object) return 0;
    const f = v.object.get(key) orelse return 0;
    return switch (f) {
        .integer => |n| n,
        else => 0,
    };
}

fn fieldBool(v: std.json.Value, key: []const u8) bool {
    if (v != .object) return false;
    const f = v.object.get(key) orelse return false;
    return switch (f) {
        .bool => |b| b,
        else => false,
    };
}

fn fieldArr(v: std.json.Value, key: []const u8) []const std.json.Value {
    if (v != .object) return &.{};
    const f = v.object.get(key) orelse return &.{};
    return switch (f) {
        .array => |arr| arr.items,
        else => &.{},
    };
}

/// The human-readable form: the switch, the last snapshot's protected list
/// and what changed, plus the honest limit of what this is.
pub fn writeText(
    session: []const u8,
    cfg: config.Config,
    report: ?std.json.Value,
    w: *std.Io.Writer,
) !void {
    try w.print("instruction guard for session \"{s}\"\n", .{session});
    try w.print("  switch: {s} (guard_instructions)\n", .{@as([]const u8, if (cfg.guard_instructions) "on" else "off")});
    if (report == null) {
        try w.writeAll("  last run: none recorded (a task with the guard on writes one)\n");
        try w.writeAll("  this detects changes to the files that shape the prompt; it does not block them.\n");
        return;
    }
    const rep = report.?;
    try w.print("  last run: {s} in {s}\n", .{ fieldStr(rep, "ts"), fieldStr(rep, "workdir") });
    const protected = fieldArr(rep, "protected");
    try w.print("  protected files ({d}):\n", .{protected.len});
    for (protected) |v| {
        if (v != .object) continue;
        if (fieldBool(v, "exists")) {
            try w.print("    {s}  {s}  (present, {d} bytes)\n", .{ fieldStr(v, "kind"), fieldStr(v, "path"), fieldInt(v, "size") });
        } else {
            try w.print("    {s}  {s}  (absent)\n", .{ fieldStr(v, "kind"), fieldStr(v, "path") });
        }
    }
    const changes = fieldArr(rep, "changes");
    if (changes.len == 0) {
        try w.writeAll("  changed during the last run: none\n");
    } else {
        try w.print("  changed during the last run ({d}):\n", .{changes.len});
        for (changes) |v| {
            try w.print("    {s}  {s}  ({s})\n", .{ fieldStr(v, "change"), fieldStr(v, "path"), fieldStr(v, "kind") });
        }
    }
    try w.writeAll("  this detects changes after the fact; it does not block or revert them.\n");
    try w.writeAll("  the real boundary is the OS account or a sandbox (docs/capabilities.md)\n");
}

pub fn writeJson(
    alloc: std.mem.Allocator,
    session: []const u8,
    cfg: config.Config,
    report: ?std.json.Value,
    w: *std.Io.Writer,
) !void {
    var om: std.json.ObjectMap = .{};
    try om.put(alloc, "schema", .{ .integer = schema_version });
    try om.put(alloc, "session", .{ .string = session });
    try om.put(alloc, "guard_instructions", .{ .bool = cfg.guard_instructions });
    const last: std.json.Value = report orelse .null;
    try om.put(alloc, "last_run", last);
    try std.json.Stringify.value(std.json.Value{ .object = om }, .{ .whitespace = .indent_2 }, w);
    try w.writeAll("\n");
}

/// zaif guard [--json] [--session NAME]: the switch state, and the last
/// task's snapshot (what is protected) and changes from state/guard.json. It
/// only reads: no lock, no task, no model call, nothing created.
pub fn run(alloc: std.mem.Allocator, io: Io, opts: Options) !u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    if (!session_mod.validSessionName(opts.session)) {
        std.debug.print("zaif: invalid session name \"{s}\"\n", .{opts.session});
        return 2;
    }
    const paths = try session_mod.resolvePaths(a, opts.session);
    const cfg = try config.loadSessionConfig(a, paths.base, paths.config, io);

    const path = try reportPath(a, paths.dir);
    const raw = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(16 << 20)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    var report: ?std.json.Value = null;
    if (raw) |text| {
        const parsed: ?std.json.Value = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch null;
        if (parsed) |v| {
            if (v == .object) report = v;
        }
    }

    var aw: std.Io.Writer.Allocating = .init(a);
    if (opts.json) {
        try writeJson(a, opts.session, cfg, report, &aw.writer);
    } else {
        try writeText(opts.session, cfg, report, &aw.writer);
    }
    stdoutWrite(aw.written());
    return 0;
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

test "a snapshot hashes instruction sources and diff reports changed, added and removed files" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const base = try std.fmt.allocPrint(gpa, "{s}/ai", .{root});
    defer gpa.free(base);
    const session_dir = try std.fmt.allocPrint(gpa, "{s}/sess", .{base});
    defer gpa.free(session_dir);
    const work = try std.fmt.allocPrint(gpa, "{s}/work", .{root});
    defer gpa.free(work);
    const skills = try std.fmt.allocPrint(gpa, "{s}/skills", .{root});
    defer gpa.free(skills);
    try Io.Dir.cwd().createDirPath(io, session_dir);
    try Io.Dir.cwd().createDirPath(io, work);
    try Io.Dir.cwd().createDirPath(io, skills);
    // Stop the AGENTS.md lookup at the temp root: without this it would walk
    // up into the repository that hosts the test binary's cache directory.
    const git = try std.fmt.allocPrint(gpa, "{s}/.git", .{root});
    defer gpa.free(git);
    try Io.Dir.cwd().createDirPath(io, git);

    const skill = try std.fmt.allocPrint(gpa, "{s}/deploy.md", .{skills});
    defer gpa.free(skill);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = skill, .data = "Deploy carefully.\n" });
    const persona_path = try std.fmt.allocPrint(gpa, "{s}/persona.md", .{session_dir});
    defer gpa.free(persona_path);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = persona_path, .data = "Be brief.\n" });
    const cfg_path = try std.fmt.allocPrint(gpa, "{s}/config.json", .{session_dir});
    defer gpa.free(cfg_path);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = cfg_path, .data = "{}" });
    const agents = try std.fmt.allocPrint(gpa, "{s}/AGENTS.md", .{work});
    defer gpa.free(agents);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = agents, .data = "Project rules.\n" });

    const cfg: config.Config = .{ .workdir = work, .skills_dir = skills };
    var before = try take(gpa, io, base, session_dir, cfg, work);
    defer deinitSnapshot(gpa, &before);

    var saw_persona = false;
    var saw_skill = false;
    var saw_project = false;
    var saw_config = false;
    for (before.entries) |e| {
        if (std.mem.eql(u8, e.kind, kind_persona) and std.mem.eql(u8, e.path, persona_path)) saw_persona = true;
        if (std.mem.eql(u8, e.kind, kind_skill) and std.mem.eql(u8, e.path, skill)) {
            saw_skill = true;
            try std.testing.expect(e.exists);
            try std.testing.expectEqual(@as(u64, 18), e.size);
        }
        if (std.mem.eql(u8, e.kind, kind_project) and std.mem.eql(u8, e.path, agents)) saw_project = true;
        if (std.mem.eql(u8, e.kind, kind_config) and std.mem.eql(u8, e.path, cfg_path)) saw_config = true;
    }
    try std.testing.expect(saw_persona);
    try std.testing.expect(saw_skill);
    try std.testing.expect(saw_project);
    try std.testing.expect(saw_config);

    // Nothing moved: an identical snapshot has no changes.
    var same = try take(gpa, io, base, session_dir, cfg, work);
    defer deinitSnapshot(gpa, &same);
    const none = try diff(gpa, before.entries, same.entries);
    defer freeChanges(gpa, none);
    try std.testing.expectEqual(@as(usize, 0), none.len);

    try Io.Dir.cwd().writeFile(io, .{ .sub_path = persona_path, .data = "Be verbose.\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = cfg_path, .data = "{\"model\":\"x\"}" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = agents, .data = "Project rules, version two.\n" });
    const skill2 = try std.fmt.allocPrint(gpa, "{s}/review.md", .{skills});
    defer gpa.free(skill2);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = skill2, .data = "Review carefully.\n" });
    try Io.Dir.cwd().deleteFile(io, skill);

    var after = try take(gpa, io, base, session_dir, cfg, work);
    defer deinitSnapshot(gpa, &after);
    const changes = try diff(gpa, before.entries, after.entries);
    defer freeChanges(gpa, changes);

    var persona_mod = false;
    var config_mod = false;
    var agents_mod = false;
    var skill_removed = false;
    var skill_added = false;
    for (changes) |c| {
        if (std.mem.eql(u8, c.path, persona_path)) persona_mod = c.change == .modified;
        if (std.mem.eql(u8, c.path, cfg_path)) config_mod = c.change == .modified;
        if (std.mem.eql(u8, c.path, agents)) agents_mod = c.change == .modified;
        if (std.mem.eql(u8, c.path, skill)) skill_removed = c.change == .removed;
        if (std.mem.eql(u8, c.path, skill2)) skill_added = c.change == .added;
    }
    try std.testing.expect(persona_mod);
    try std.testing.expect(config_mod);
    try std.testing.expect(agents_mod);
    try std.testing.expect(skill_removed);
    try std.testing.expect(skill_added);
    try std.testing.expectEqual(@as(usize, 5), changes.len);
}

test "a project file created during a run shows up as an added change" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const base = try std.fmt.allocPrint(gpa, "{s}/ai", .{root});
    defer gpa.free(base);
    const session_dir = try std.fmt.allocPrint(gpa, "{s}/sess", .{base});
    defer gpa.free(session_dir);
    const work = try std.fmt.allocPrint(gpa, "{s}/work", .{root});
    defer gpa.free(work);
    try Io.Dir.cwd().createDirPath(io, session_dir);
    try Io.Dir.cwd().createDirPath(io, work);
    const git = try std.fmt.allocPrint(gpa, "{s}/.git", .{root});
    defer gpa.free(git);
    try Io.Dir.cwd().createDirPath(io, git);

    const cfg: config.Config = .{};
    var before = try take(gpa, io, base, session_dir, cfg, work);
    defer deinitSnapshot(gpa, &before);
    const agents = try std.fmt.allocPrint(gpa, "{s}/AGENTS.md", .{work});
    defer gpa.free(agents);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = agents, .data = "New rules.\n" });
    var after = try take(gpa, io, base, session_dir, cfg, work);
    defer deinitSnapshot(gpa, &after);
    const changes = try diff(gpa, before.entries, after.entries);
    defer freeChanges(gpa, changes);

    var added = false;
    for (changes) |c| {
        if (std.mem.eql(u8, c.path, agents) and c.change == .added and std.mem.eql(u8, c.kind, kind_project)) added = true;
    }
    try std.testing.expect(added);
    // Only the new file changed: adding it must not make the other candidates
    // look removed just because the lookup would stop sooner.
    try std.testing.expectEqual(@as(usize, 1), changes.len);
}

test "the tracker polls a changed skill once and writes a readable report" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const base = try std.fmt.allocPrint(gpa, "{s}/ai", .{root});
    defer gpa.free(base);
    const session_dir = try std.fmt.allocPrint(gpa, "{s}/sess", .{base});
    defer gpa.free(session_dir);
    const state_dir = try std.fmt.allocPrint(gpa, "{s}/state", .{session_dir});
    defer gpa.free(state_dir);
    const work = try std.fmt.allocPrint(gpa, "{s}/work", .{root});
    defer gpa.free(work);
    const skills = try std.fmt.allocPrint(gpa, "{s}/skills", .{root});
    defer gpa.free(skills);
    try Io.Dir.cwd().createDirPath(io, state_dir);
    try Io.Dir.cwd().createDirPath(io, work);
    try Io.Dir.cwd().createDirPath(io, skills);
    const git = try std.fmt.allocPrint(gpa, "{s}/.git", .{root});
    defer gpa.free(git);
    try Io.Dir.cwd().createDirPath(io, git);
    const alpha = try std.fmt.allocPrint(gpa, "{s}/alpha.md", .{skills});
    defer gpa.free(alpha);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = alpha, .data = "Alpha.\n" });

    const cfg: config.Config = .{ .workdir = work, .skills_dir = skills };
    var tracker = try Tracker.init(gpa, io, base, session_dir, cfg, work);
    defer tracker.deinit();
    try tracker.poll();
    try std.testing.expectEqual(@as(usize, 0), tracker.changes.items.len);

    const added = try std.fmt.allocPrint(gpa, "{s}/guard.md", .{skills});
    defer gpa.free(added);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = added, .data = "Guard carefully.\n" });
    try tracker.poll();
    try std.testing.expectEqual(@as(usize, 1), tracker.changes.items.len);
    try std.testing.expectEqual(ChangeKind.added, tracker.changes.items[0].change);
    try std.testing.expectEqualStrings(added, tracker.changes.items[0].path);
    try std.testing.expectEqualStrings(kind_skill, tracker.changes.items[0].kind);

    // Polling again does not report the same file twice.
    try tracker.poll();
    try std.testing.expectEqual(@as(usize, 1), tracker.changes.items.len);

    try tracker.writeReport("sess", "2026-12-18T00:00:00Z");
    const rpath = try reportPath(gpa, session_dir);
    defer gpa.free(rpath);
    const raw = try Io.Dir.cwd().readFileAlloc(io, rpath, gpa, .limited(1 << 20));
    defer gpa.free(raw);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const doc = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), raw, .{});
    try std.testing.expectEqual(@as(i64, 1), doc.object.get("version").?.integer);
    try std.testing.expectEqualStrings("sess", doc.object.get("session").?.string);
    const changes = fieldArr(doc, "changes");
    try std.testing.expectEqual(@as(usize, 1), changes.len);
    try std.testing.expectEqualStrings(added, fieldStr(changes[0], "path"));
    try std.testing.expectEqualStrings("added", fieldStr(changes[0], "change"));
    const protected = fieldArr(doc, "protected");
    var saw_protected_skill = false;
    for (protected) |v| {
        if (std.mem.eql(u8, fieldStr(v, "path"), alpha) and fieldBool(v, "exists")) saw_protected_skill = true;
    }
    try std.testing.expect(saw_protected_skill);
}

test "the guard text names the switch and says it does not block" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var aw: std.Io.Writer.Allocating = .init(a);
    try writeText("demo", .{ .guard_instructions = false }, null, &aw.writer);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "switch: off (guard_instructions)") != null);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "does not block") != null);
}
