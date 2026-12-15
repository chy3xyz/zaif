//! `zaif skills`: list the skills a session would see, and check the files.
//!
//! Skills are just `*.md` files named in the prompt; this is the view a
//! person needs to keep them honest (empty first line, oversized file, an
//! over-long decision line), without running a model.

const std = @import("std");
const Io = std.Io;
const config = @import("config.zig");
const prompt_text = @import("prompt.zig");
const session_mod = @import("session.zig");

/// A file over this many bytes is read into context by the model and is
/// usually several topics in one place: report it.
pub const warn_bytes: usize = 2048;
/// A first line longer than this is not a decision line any more.
pub const warn_first_line: usize = 200;

/// One directory of skills: the files in it and where they came from.
pub const Layer = struct {
    label: []const u8,
    dir: []const u8,
};

/// The two directories a session's config names, in override order. Unset
/// ones are left out. The label says which layer a file belongs to.
pub const Layers = struct {
    list: std.ArrayList(Layer) = .empty,

    pub fn deinit(self: *Layers, alloc: std.mem.Allocator) void {
        self.list.deinit(alloc);
    }
};

pub fn layersOf(alloc: std.mem.Allocator, cfg: config.Config) !Layers {
    var l: Layers = .{};
    errdefer l.deinit(alloc);
    if (cfg.skills_dir) |d| if (d.len > 0) try l.list.append(alloc, .{ .label = "global", .dir = d });
    if (cfg.project_skills_dir) |d| if (d.len > 0) try l.list.append(alloc, .{ .label = "project", .dir = d });
    return l;
}

/// Why a skill file should be looked at again, or null when it is fine.
pub fn warningFor(alloc: std.mem.Allocator, io: Io, skill: prompt_text.Skill) !?[]const u8 {
    const text = Io.Dir.cwd().readFileAlloc(io, skill.path, alloc, .limited(warn_bytes + 1)) catch |err| switch (err) {
        error.StreamTooLong => return "larger than 2 KB: split it or shorten it",
        else => return "cannot be read",
    };
    defer alloc.free(text);
    if (skill.summary.len == 0) return "no first line: the model has nothing to match it on";
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r#");
        if (trimmed.len == 0) continue;
        if (trimmed.len > warn_first_line) return "first line is too long to be a decision line";
        break;
    }
    return null;
}

/// One line per problem, in prompt order. Empty when every skill passes.
pub fn check(alloc: std.mem.Allocator, io: Io, dirs: []const []const u8) ![]prompt_text.Skill {
    const skills = try prompt_text.listSkillsFrom(alloc, io, dirs);
    var out: std.ArrayList(prompt_text.Skill) = .empty;
    errdefer out.deinit(alloc);
    for (skills) |skill| {
        if (try warningFor(alloc, io, skill)) |_| {
            try out.append(alloc, skill);
        } else {
            alloc.free(skill.name);
            alloc.free(skill.path);
            alloc.free(skill.summary);
        }
    }
    alloc.free(skills);
    return out.toOwnedSlice(alloc);
}

pub const Options = struct { session: ?[]const u8 = null, json: bool = false, check_only: bool = false };

/// `zaif skills [--json] [--check] [--session NAME]`.
///
/// Without `--session` the shared config is used; with it, the session's own
/// config over the shared one, exactly as a run would read it. The output is
/// the merged view: a project file of the same name has already replaced the
/// global one. Exits 1 when `--check` finds a warning.
pub fn run(alloc: std.mem.Allocator, io: Io, opts: Options) !u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const base = try session_mod.resolveBase(a);
    var cfg: config.Config = undefined;
    if (opts.session) |name| {
        if (!session_mod.validSessionName(name)) {
            std.debug.print("zaif: invalid session name \"{s}\"\n", .{name});
            return 2;
        }
        const path = try std.fmt.allocPrint(a, "{s}/{s}/config.json", .{ base, name });
        cfg = try config.loadSessionConfig(a, base, path, io);
    } else {
        const shared = try std.fmt.allocPrint(a, "{s}/config.json", .{base});
        cfg = try config.loadConfig(a, shared, io);
    }

    var layers = try layersOf(a, cfg);
    defer layers.deinit(a);
    var dirs_buf: std.ArrayList([]const u8) = .empty;
    for (layers.list.items) |layer| try dirs_buf.append(a, layer.dir);
    const dirs: []const []const u8 = dirs_buf.items;

    const skills = try prompt_text.listSkillsFrom(a, io, dirs);
    var bad: usize = 0;
    for (skills) |skill| {
        if (try warningFor(a, io, skill)) |_| bad += 1;
    }

    var aw: std.Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    if (opts.json) {
        var om: std.json.ObjectMap = .{};
        var list = std.json.Array.init(a);
        for (skills) |skill| {
            var sm: std.json.ObjectMap = .{};
            try sm.put(a, "name", .{ .string = skill.name });
            try sm.put(a, "path", .{ .string = skill.path });
            try sm.put(a, "summary", .{ .string = skill.summary });
            // A project file of the same name replaced the global one, so the
            // layer is the one whose directory holds the path shown.
            var label: []const u8 = "";
            for (layers.list.items) |layer| {
                if (std.mem.startsWith(u8, skill.path, layer.dir)) label = layer.label;
            }
            try sm.put(a, "layer", .{ .string = label });
            if (try warningFor(a, io, skill)) |warning| {
                try sm.put(a, "warning", .{ .string = warning });
            }
            try list.append(.{ .object = sm });
        }
        try om.put(a, "skills", .{ .array = list });
        var da = std.json.Array.init(a);
        for (dirs) |d| try da.append(.{ .string = d });
        try om.put(a, "dirs", .{ .array = da });
        try om.put(a, "problems", .{ .integer = @intCast(bad) });
        try std.json.Stringify.value(std.json.Value{ .object = om }, .{ .whitespace = .indent_2 }, w);
        try w.writeAll("\n");
    } else if (skills.len == 0) {
        try w.writeAll("no skills: set skills_dir or project_skills_dir in config.json\n");
    } else {
        for (skills) |skill| {
            var label: []const u8 = "";
            for (layers.list.items) |layer| {
                if (std.mem.startsWith(u8, skill.path, layer.dir)) label = layer.label;
            }
            try w.print("{s} [{s}]\n", .{ skill.name, label });
            try w.print("  path: {s}\n", .{skill.path});
            try w.print("  summary: {s}\n", .{if (skill.summary.len > 0) skill.summary else "(none)"});
            if (try warningFor(a, io, skill)) |warning| {
                try w.print("  warning: {s}\n", .{warning});
            }
        }
        if (bad > 0) try w.print("\n{d} of {d} skills need a look\n", .{ bad, skills.len });
    }
    stdoutWrite(aw.written());
    if (opts.check_only and bad > 0) return 1;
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

test "a skill with no first line is reported and a normal one is not" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dir = ".zig-cache/zaif-skills-check";
    try Io.Dir.cwd().createDirPath(io, dir);
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = dir ++ "/good.md", .data = "# Good skill\nsteps\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = dir ++ "/empty.md", .data = "\n" });
    const big = try gpa.alloc(u8, warn_bytes + 10);
    defer gpa.free(big);
    @memset(big, 'x');
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = dir ++ "/big.md", .data = big });

    const found = try prompt_text.listSkills(gpa, io, dir);
    defer prompt_text.freeSkills(gpa, found);
    try std.testing.expectEqual(@as(usize, 3), found.len);
    try std.testing.expectEqualStrings("big.md", found[0].name);
    try std.testing.expect((try warningFor(gpa, io, found[0])).? != null);
    try std.testing.expectEqualStrings("empty.md", found[1].name);
    try std.testing.expect((try warningFor(gpa, io, found[1])).? != null);
    try std.testing.expectEqualStrings("good.md", found[2].name);
    try std.testing.expect((try warningFor(gpa, io, found[2])) == null);
}

test "a project skill replaces the global one before the check" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const global = ".zig-cache/zaif-skills-ck-g";
    const project = ".zig-cache/zaif-skills-ck-p";
    try Io.Dir.cwd().createDirPath(io, global);
    try Io.Dir.cwd().createDirPath(io, project);
    defer Io.Dir.cwd().deleteTree(io, global) catch {};
    defer Io.Dir.cwd().deleteTree(io, project) catch {};
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = global ++ "/deploy.md", .data = "\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = project ++ "/deploy.md", .data = "# Deploy the project\nsteps\n" });
    const dirs = [_][]const u8{ global, project };
    const skills = try prompt_text.listSkillsFrom(gpa, io, &dirs);
    defer prompt_text.freeSkills(gpa, skills);
    try std.testing.expectEqual(@as(usize, 1), skills.len);
    try std.testing.expect((try warningFor(gpa, io, skills[0])) == null);
}
