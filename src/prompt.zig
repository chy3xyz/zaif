//! System prompt assembly: the fixed text, the working directory, and the tools
//! that happen to be installed. Pure functions, so the tests here need no I/O.

const std = @import("std");
const Io = std.Io;
const config = @import("config.zig");
const Config = config.Config;
const provider = @import("provider.zig");
const bash_tool = @import("bash_tool.zig");
const zcli = @import("zcli.zig");

pub const system_prompt_md = @embedFile("prompt.md");

/// Common commands worth mentioning to the model when they are installed.
const ADVERTISED_TOOLS = [_][]const u8{ "rg", "fd", "jq", "git", "python3", "curl" };

fn toolOnPath(alloc: std.mem.Allocator, io: Io, name: []const u8) bool {
    const found = bash_tool.resolveExecutable(alloc, io, name, null) catch return false;
    if (found) |path| {
        alloc.free(path);
        return true;
    }
    return false;
}

/// Comma separated names of well known tools plus config extras that exist on
/// PATH. Empty when nothing beyond bash is around, so the prompt stays as it was.
pub fn detectTools(alloc: std.mem.Allocator, io: Io, extra: []const []const u8) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    const w = &aw.writer;
    var count: usize = 0;
    for (ADVERTISED_TOOLS) |name| {
        if (!toolOnPath(alloc, io, name)) continue;
        if (count > 0) try w.writeAll(", ");
        try w.writeAll(name);
        count += 1;
    }
    for (extra) |entry| {
        if (entry.len == 0) continue;
        // "name" or "name=hint": the hint rides along so the model knows how to call it.
        const split = std.mem.indexOfScalar(u8, entry, '=') orelse entry.len;
        const name = entry[0..split];
        const hint = if (split < entry.len) entry[split + 1 ..] else "";
        if (name.len == 0) continue;
        var known = false;
        for (ADVERTISED_TOOLS) |candidate| {
            if (std.mem.eql(u8, candidate, name)) known = true;
        }
        if (known) continue;
        if (!toolOnPath(alloc, io, name)) continue;
        if (count > 0) try w.writeAll(", ");
        try w.writeAll(name);
        if (hint.len > 0) {
            try w.writeAll(" (");
            try w.writeAll(hint);
            try w.writeAll(")");
        }
        count += 1;
    }
    return try aw.toOwnedSlice();
}

/// One-line invocation hints for the well known tools that are installed. The
/// list above says a command exists; this says the form that saves the model
/// from guessing (or from using grep -R when rg is there). Built once per run
/// and filtered by PATH, so it stays in the cached prefix.
const builtin_tool_hints = [_]struct { name: []const u8, hint: []const u8 }{
    .{ .name = "rg", .hint = "`rg PATTERN .` searches text" },
    .{ .name = "fd", .hint = "`fd NAME .` finds files" },
    .{ .name = "jq", .hint = "`jq 'EXPR' FILE` filters JSON" },
    .{ .name = "git", .hint = "`git status` and `git diff` show changes" },
    .{ .name = "python3", .hint = "`python3 - <<'PY'` runs a script" },
    .{ .name = "curl", .hint = "`curl -fsSL URL` fetches a URL" },
};

/// The hints paragraph for whichever of those commands are on PATH, an empty
/// string when none are. Kept to one line so the prompt stays cheap.
pub fn builtinToolHints(alloc: std.mem.Allocator, io: Io) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    var count: usize = 0;
    for (builtin_tool_hints) |entry| {
        if (!toolOnPath(alloc, io, entry.name)) continue;
        if (count == 0) try aw.writer.writeAll("\nUsage hints for the tools above: ") else try aw.writer.writeAll("; ");
        try aw.writer.writeAll(entry.hint);
        count += 1;
    }
    if (count == 0) {
        aw.deinit();
        return alloc.dupe(u8, "");
    }
    try aw.writer.writeAll(". Use these forms when they save a turn.\n");
    return aw.toOwnedSlice();
}

/// How many project commands the prompt may name. Like every prompt line this
/// is paid for on each request, so a huge Makefile cannot bloat it.
pub const max_project_commands: usize = 12;

fn commandNameOk(name: []const u8) bool {
    if (name.len == 0 or name.len > 40) return false;
    if (name[0] == '.' or name[0] == '-') return false;
    for (name) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.' or c == '/')) return false;
    }
    return true;
}

fn appendProjectCommand(alloc: std.mem.Allocator, out: *std.ArrayList([]const u8), prefix: []const u8, name: []const u8) !void {
    if (!commandNameOk(name)) return;
    const full = try std.fmt.allocPrint(alloc, "{s}{s}", .{ prefix, name });
    errdefer alloc.free(full);
    for (out.items) |existing| {
        if (std.mem.eql(u8, existing, full)) {
            alloc.free(full);
            return;
        }
    }
    try out.append(alloc, full);
}

/// Targets from a Makefile: the token before the colon on a rule line,
/// skipping recipes, comments, assignments and pattern or special targets.
fn collectMakeTargets(alloc: std.mem.Allocator, text: []const u8, out: *std.ArrayList([]const u8)) !void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        if (out.items.len >= max_project_commands) return;
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0 or line[0] == '\t' or line[0] == ' ' or line[0] == '#') continue;
        const hash = std.mem.indexOfScalar(u8, line, '#') orelse line.len;
        const clause = std.mem.trim(u8, line[0..hash], " \t");
        const colon = std.mem.indexOfScalar(u8, clause, ':') orelse continue;
        if (colon == 0) continue;
        if (colon + 1 < clause.len and clause[colon + 1] == '=') continue; // VAR := value
        const lhs = clause[0..colon];
        if (std.mem.indexOfScalar(u8, lhs, '=') != null) continue; // VAR := or = assignment
        var names = std.mem.tokenizeAny(u8, lhs, " \t");
        while (names.next()) |name| {
            try appendProjectCommand(alloc, out, "make ", name);
            if (out.items.len >= max_project_commands) return;
        }
    }
}

/// The keys of package.json's "scripts" object, sorted so the prompt does not
/// depend on JSON member order. A malformed file contributes nothing.
fn collectPackageScripts(alloc: std.mem.Allocator, text: []const u8, out: *std.ArrayList([]const u8)) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), text, .{}) catch return;
    if (root != .object) return;
    const scripts = root.object.get("scripts") orelse return;
    if (scripts != .object) return;
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(alloc);
    for (scripts.object.keys()) |key| try names.append(alloc, key);
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    for (names.items) |name| {
        if (out.items.len >= max_project_commands) return;
        try appendProjectCommand(alloc, out, "npm run ", name);
    }
}

/// The commands a project already names: Makefile targets and package.json
/// scripts in the workdir. One short line, or an empty string when neither
/// exists. Built once per run so it stays in the cached prompt prefix.
pub fn projectCommandsNote(alloc: std.mem.Allocator, io: Io, workdir: []const u8) ![]const u8 {
    var commands: std.ArrayList([]const u8) = .empty;
    defer {
        for (commands.items) |c| alloc.free(c);
        commands.deinit(alloc);
    }

    for ([_][]const u8{ "Makefile", "makefile", "GNUmakefile" }) |name| {
        const path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ workdir, name });
        defer alloc.free(path);
        const text = Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(256 * 1024)) catch null;
        if (text) |t| {
            defer alloc.free(t);
            try collectMakeTargets(alloc, t, &commands);
            break;
        }
    }
    {
        const path = try std.fmt.allocPrint(alloc, "{s}/package.json", .{workdir});
        defer alloc.free(path);
        const text = Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1024 * 1024)) catch null;
        if (text) |t| {
            defer alloc.free(t);
            try collectPackageScripts(alloc, t, &commands);
        }
    }
    return renderProjectCommands(alloc, commands.items);
}

/// The project-commands line for the given command words (already prefixed).
pub fn renderProjectCommands(alloc: std.mem.Allocator, commands: []const []const u8) ![]const u8 {
    if (commands.len == 0) return alloc.dupe(u8, "");
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    try aw.writer.writeAll("\nProject commands in this workdir: ");
    const shown = @min(commands.len, max_project_commands);
    for (commands[0..shown], 0..) |command, i| {
        if (i > 0) try aw.writer.writeAll(", ");
        try aw.writer.writeAll(command);
    }
    try aw.writer.writeAll(". Use one of these when it fits the task.\n");
    return aw.toOwnedSlice();
}

/// Appended to a tool result once the model has failed twice in a row.
pub fn buildEscalationNote(alloc: std.mem.Allocator, io: Io, extra: []const []const u8) ![]const u8 {
    for (extra) |entry| {
        const split = std.mem.indexOfScalar(u8, entry, '=') orelse entry.len;
        const name = entry[0..split];
        if (name.len == 0) continue;
        if (!toolOnPath(alloc, io, name)) continue;
        return try std.fmt.allocPrint(alloc, "[harness] that command failed twice. If you are editing a file, read the exact lines first and change one snippet with {s} instead of rewriting the file.", .{name});
    }
    return try alloc.dupe(u8, "[harness] that command failed twice. Read the exact lines you need and change one small piece at a time instead of rewriting a whole file.");
}

/// One paragraph about autocli, the command that turns a site into a CLI
/// command. It is short on purpose: the prompt is paid for on every request,
/// so the note only earns its place when it stops the model from spending
/// turns on curl plus parsing, or on re-deriving a command it already wrote.
pub const autocli_note =
    "autocli turns a site into a command: `autocli list`, then " ++
    "`autocli describe <site> <command>` for its arguments, then " ++
    "`autocli <site> <command> [args] --format json --limit N` for structured " ++
    "data in one call, cheaper than curl plus parsing. `--fields a,b` keeps only " ++
    "the columns you need; `--dry-run` prints a pipeline without sending " ++
    "anything. For a site without an adapter, write " ++
    "`~/.autocli/adapters/<site>/<command>.yaml`, run `autocli validate` on it, " ++
    "and call it next time. Site data is an adapter, a machine procedure is a " ++
    "skill file, a one-off step is bash.\n";

/// How many of the agent's own commands the prompt lists. Every entry is paid
/// for on every request, so the list is capped.
pub const max_listed_commands: usize = 20;

fn yamlStem(name: []const u8) ?[]const u8 {
    if (std.mem.endsWith(u8, name, ".yaml")) return name[0 .. name.len - 5];
    if (std.mem.endsWith(u8, name, ".yml")) return name[0 .. name.len - 4];
    return null;
}

/// The "site command" pairs the agent already wrote, read from
/// ~/.autocli/adapters/<site>/<command>.yaml (the layout the prompt tells it
/// to use). One more than the cap is collected, so the note can say there is
/// more. The caller owns the strings and the slice.
pub fn collectAutocliCommands(alloc: std.mem.Allocator, io: Io) ![][]u8 {
    const home = std.c.getenv("HOME") orelse return &.{};
    const root = try std.fmt.allocPrint(alloc, "{s}/.autocli/adapters", .{std.mem.span(home)});
    defer alloc.free(root);

    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |item| alloc.free(item);
        out.deinit(alloc);
    }

    var sites = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return &.{};
    defer sites.close(io);
    var site_it = sites.iterate();
    while (site_it.next(io) catch null) |site| {
        if (site.kind != .directory) continue;
        if (site.name.len == 0 or site.name[0] == '.') continue;
        {
            var commands = sites.openDir(io, site.name, .{ .iterate = true }) catch continue;
            defer commands.close(io);
            var command_it = commands.iterate();
            while (command_it.next(io) catch null) |command| {
                if (command.kind != .file) continue;
                const stem = yamlStem(command.name) orelse continue;
                if (out.items.len >= max_listed_commands) break;
                const pair = try std.fmt.allocPrint(alloc, "{s} {s}", .{ site.name, stem });
                try out.append(alloc, pair);
            }
        }
        if (out.items.len >= max_listed_commands) break;
    }
    return out.toOwnedSlice(alloc);
}

pub fn freeAutocliCommands(alloc: std.mem.Allocator, commands: [][]u8) void {
    for (commands) |item| alloc.free(item);
    alloc.free(commands);
}

/// The line that lists the agent's own commands, or an empty string when it
/// has not written any. Pure, so the shape and the cap are tested directly.
pub fn renderAutocliCommands(alloc: std.mem.Allocator, commands: []const []const u8) ![]const u8 {
    if (commands.len == 0) return alloc.dupe(u8, "");

    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("Commands already written here: ");
    const shown = @min(commands.len, max_listed_commands);
    for (commands[0..shown], 0..) |command, i| {
        if (i > 0) try w.writeAll(", ");
        try w.writeAll(command);
    }
    if (commands.len > shown) try w.writeAll(", and more in `autocli list`");
    try w.writeAll(". Call one instead of writing a new adapter.\n");
    return aw.toOwnedSlice();
}

/// The note when autocli is installed, an empty string otherwise. With the
/// command installed, the agent's own commands ride along, so it does not
/// have to spend a call discovering them.
pub fn autocliNote(alloc: std.mem.Allocator, io: Io) ![]const u8 {
    if (!toolOnPath(alloc, io, "autocli")) return alloc.dupe(u8, "");

    const commands = try collectAutocliCommands(alloc, io);
    defer freeAutocliCommands(alloc, commands);
    const listed = try renderAutocliCommands(alloc, commands);
    defer alloc.free(listed);

    return std.fmt.allocPrint(alloc, "{s}{s}", .{ autocli_note, listed });
}

/// zcli is a Zig CLI framework: a file is a command, a folder is a group, and
/// its meta-CLI scaffolds structure instead of the model editing generated
/// wiring. The note only appears when zcli is on PATH, because the prompt is
/// paid for on every request. Inside a zcli project the guide is the
/// version-matched reference and the command tree is the state to read first.
pub const zcli_note =
    "zcli is installed: a Zig CLI framework where commands are files under " ++
    "src/commands and folders are groups. In a zcli project, read `zcli guide` " ++
    "first, then `zcli tree --show-options` for the existing commands, args and " ++
    "options. Change structure with `zcli add command`, `zcli add arg`, " ++
    "`zcli add option`, `zcli mv` and `zcli rm command`; write the execute body " ++
    "and verify with `zig build test`. `zcli init NAME --defaults` scaffolds a " ++
    "new project.\n";

/// The same paragraph once the workdir is known to be a zcli project.
pub const zcli_project_note =
    "This is a zcli project: commands are files under src/commands and folders " ++
    "are groups. Read `zcli guide` first (it matches the zcli your build.zig.zon " ++
    "pins), then `zcli tree --show-options` to see existing commands, args and " ++
    "options. Change structure with `zcli add command`, `zcli add arg`, " ++
    "`zcli add option`, `zcli mv` and `zcli rm command`, write the execute body, " ++
    "and verify with `zig build test`.\n";

pub fn renderZcliNote(alloc: std.mem.Allocator, is_project: bool) ![]const u8 {
    return alloc.dupe(u8, if (is_project) zcli_project_note else zcli_note);
}

/// The zcli paragraph when the meta-CLI is installed, an empty string
/// otherwise. The project wording is decided by walking the workdir upwards
/// (src/zcli.zig): a plain checkout only gets the general note.
pub fn zcliNote(alloc: std.mem.Allocator, io: Io, workdir: []const u8) ![]const u8 {
    if (!try zcli.onPath(alloc, io)) return alloc.dupe(u8, "");
    return renderZcliNote(alloc, try zcli.isProject(alloc, io, workdir));
}

/// Cheap or small models: they get the list plus an explicit nudge towards it.
const WEAK_MARKERS = [_][]const u8{ "flash", "mini", "small", "lite", "nano", "haiku", "7b", "8b", "32b", "turbo", "cheap" };

pub const ToolProfile = enum { off, minimal, full };

fn containsAny(haystack: []const u8, needles: []const []const u8) bool {
    for (needles) |needle| {
        if (provider.containsIgnoreCase(haystack, needle)) return true;
    }
    return false;
}

/// Which priming the prompt gets. auto gives cheap models the list plus one nudge
/// (measured: fewer turns and tokens on deepseek-flash) and leaves strong or
/// unknown models with the list alone (the nudge cost tokens on deepseek-v4-pro).
pub fn resolveProfile(cfg: Config) ToolProfile {
    if (std.mem.eql(u8, cfg.tool_profile, "off")) return .off;
    if (std.mem.eql(u8, cfg.tool_profile, "minimal")) return .minimal;
    if (std.mem.eql(u8, cfg.tool_profile, "full")) return .full;
    if (containsAny(cfg.model, &WEAK_MARKERS)) return .full;
    return .minimal;
}

pub fn renderPrompt(alloc: std.mem.Allocator, transcript_path: []const u8, workdir: []const u8, tools_note: []const u8, sandbox_note: []const u8) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    const w = &aw.writer;
    const src = system_prompt_md;
    var i: usize = 0;
    while (i < src.len) {
        if (std.mem.startsWith(u8, src[i..], "{transcript_path}")) {
            try w.writeAll(transcript_path);
            i += "{transcript_path}".len;
        } else if (std.mem.startsWith(u8, src[i..], "{workdir}")) {
            try w.writeAll(workdir);
            i += "{workdir}".len;
        } else if (std.mem.startsWith(u8, src[i..], "{tools_note}")) {
            try w.writeAll(tools_note);
            i += "{tools_note}".len;
        } else if (std.mem.startsWith(u8, src[i..], "{sandbox_note}")) {
            try w.writeAll(sandbox_note);
            i += "{sandbox_note}".len;
        } else if (std.mem.startsWith(u8, src[i..], "{image_part}")) {
            try w.writeAll("an input_image part (a JSON object added to your transcript)");
            i += "{image_part}".len;
        } else {
            try w.writeByte(src[i]);
            i += 1;
        }
    }
    return try aw.toOwnedSlice();
}

/// The project's own instruction file, once found and trimmed to what fits in
/// the prompt.
pub const ProjectNote = struct {
    path: []const u8,
    chars: usize,
    truncated: bool,
    text: []const u8,
};

fn absoluteDir(alloc: std.mem.Allocator, io: Io, dir: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(dir)) return try alloc.dupe(u8, dir);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = Io.Dir.cwd().realPath(io, &buf) catch return try alloc.dupe(u8, dir);
    if (dir.len == 0 or std.mem.eql(u8, dir, ".")) return try alloc.dupe(u8, buf[0..n]);
    return try std.fmt.allocPrint(alloc, "{s}/{s}", .{ buf[0..n], dir });
}

/// Keep the head of a long instruction file and say where the rest is: a silent
/// cut leaves the model following half a rule.
pub fn clipProjectText(alloc: std.mem.Allocator, text: []const u8, max_chars: usize) ![]const u8 {
    if (max_chars == 0 or text.len <= max_chars) return text;
    const kept = std.mem.trimEnd(u8, text[0..max_chars], " \t\r\n");
    return try std.fmt.allocPrint(alloc, "{s}\n[harness] the file is {d} chars and only the first {d} are above; read the rest with the bash tool if a rule matters.\n", .{ kept, text.len, kept.len });
}

/// Look for the project's own instructions from the working directory upwards,
/// stopping at the checkout root: conventions usually sit at the repository root
/// while a task often runs in a subdirectory, and a file above the repository is
/// about some other project.
pub fn loadProjectInstructions(alloc: std.mem.Allocator, io: Io, workdir: []const u8, file_name: []const u8, max_chars: usize) !?ProjectNote {
    if (file_name.len == 0) return null;
    var dir = try absoluteDir(alloc, io, workdir);
    var depth: u8 = 0;
    while (depth < 8) : (depth += 1) {
        const candidate = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, file_name });
        if (Io.Dir.cwd().readFileAlloc(io, candidate, alloc, .limited(4 << 20))) |text| {
            if (std.mem.trim(u8, text, " \t\r\n").len == 0) return null;
            const clipped = try clipProjectText(alloc, text, max_chars);
            return .{ .path = candidate, .chars = text.len, .truncated = clipped.ptr != text.ptr, .text = clipped };
        } else |_| {}
        const git = try std.fmt.allocPrint(alloc, "{s}/.git", .{dir});
        if (Io.Dir.cwd().access(io, git, .{})) |_| return null else |_| {}
        const parent = std.fs.path.dirname(dir) orelse return null;
        if (parent.len == 0 or std.mem.eql(u8, parent, dir)) return null;
        dir = parent;
    }
    return null;
}

test "a long project file is clipped with a note" {
    var long: [100]u8 = undefined;
    @memset(&long, 'x');
    const out = try clipProjectText(std.testing.allocator, &long, 10);
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.startsWith(u8, out, "xxxxxxxxxx"));
    try std.testing.expect(std.mem.indexOf(u8, out, "[harness] the file is 100 chars") != null);
}

test "a short project file is passed through untouched" {
    const out = try clipProjectText(std.testing.allocator, "be brief", 10);
    try std.testing.expectEqualStrings("be brief", out);
    try std.testing.expectEqualStrings("be brief", try clipProjectText(std.testing.allocator, "be brief", 0));
}

test "the autocli note says how to call it and where to add one" {
    try std.testing.expect(std.mem.indexOf(u8, autocli_note, "autocli list") != null);
    try std.testing.expect(std.mem.indexOf(u8, autocli_note, "--format json") != null);
    try std.testing.expect(std.mem.indexOf(u8, autocli_note, "~/.autocli/adapters/") != null);
    // The discovery and cost levers an agent would otherwise spend turns on.
    try std.testing.expect(std.mem.indexOf(u8, autocli_note, "autocli describe") != null);
    try std.testing.expect(std.mem.indexOf(u8, autocli_note, "--fields") != null);
    try std.testing.expect(std.mem.indexOf(u8, autocli_note, "--dry-run") != null);
    try std.testing.expect(std.mem.indexOf(u8, autocli_note, "autocli validate") != null);
    try std.testing.expect(std.mem.indexOf(u8, autocli_note, "skill") != null);
    // Paid for on every request, though it sits in the cached prefix. The cap was
    // 420 for the two-sentence note; each sentence added since then names a
    // command that replaces a whole turn (describe instead of guessing an
    // argument, --dry-run instead of a live request, --fields instead of a wide
    // row), so the budget moved to 620.
    try std.testing.expect(autocli_note.len < 620);
}

test "the agent's own commands are listed, capped and told to be reused" {
    const alloc = std.testing.allocator;

    const none = try renderAutocliCommands(alloc, &.{});
    defer alloc.free(none);
    try std.testing.expectEqualStrings("", none);

    const two = try renderAutocliCommands(alloc, &.{ "mysite price", "hn top" });
    defer alloc.free(two);
    try std.testing.expect(std.mem.indexOf(u8, two, "mysite price, hn top") != null);
    try std.testing.expect(std.mem.indexOf(u8, two, "instead of writing a new adapter") != null);

    // One more than the cap: the first ones are listed, the rest is pointed at.
    var many: [max_listed_commands + 1][]const u8 = undefined;
    for (&many, 0..) |*slot, i| slot.* = if (i == 0) "first one" else "later one";
    const capped = try renderAutocliCommands(alloc, &many);
    defer alloc.free(capped);
    try std.testing.expect(std.mem.indexOf(u8, capped, "and more in `autocli list`") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, capped, "first one"));
    try std.testing.expectEqual(@as(usize, max_listed_commands - 1), std.mem.count(u8, capped, "later one"));
}

test "auto profile nudges cheap models only" {
    try std.testing.expectEqual(ToolProfile.full, resolveProfile(.{ .model = "deepseek-flash" }));
    try std.testing.expectEqual(ToolProfile.full, resolveProfile(.{ .model = "gpt-5-mini" }));
    try std.testing.expectEqual(ToolProfile.minimal, resolveProfile(.{ .model = "claude-opus-4" }));
    try std.testing.expectEqual(ToolProfile.minimal, resolveProfile(.{ .model = "who-knows" }));
    try std.testing.expectEqual(ToolProfile.off, resolveProfile(.{ .tool_profile = "off" }));
}

test "builtin tool hints cover each advertised tool in one short line" {
    var total: usize = 0;
    for (builtin_tool_hints) |entry| {
        try std.testing.expect(entry.hint.len > 0 and entry.hint.len < 80);
        try std.testing.expect(std.mem.indexOf(u8, entry.hint, entry.name) != null);
        total += entry.hint.len;
    }
    // All six hints together stay a single small paragraph, not a manual.
    try std.testing.expect(total < 300);
}

test "project command parsing picks make targets and package scripts only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayList([]const u8) = .empty;
    defer out.deinit(a);

    const makefile =
        "CC := cc\n" ++
        ".PHONY: build test\n" ++
        "build: main.o\n\ttouch build\n" ++
        "test: build\n\t./run-tests\n" ++
        "clean:\n\trm -rf out\n" ++
        "%.o: %.c\n" ++
        "foo$(BAR): x\n" ++
        "VERSION = 1.2\n";
    try collectMakeTargets(a, makefile, &out);
    try std.testing.expectEqual(@as(usize, 3), out.items.len);
    try std.testing.expectEqualStrings("make build", out.items[0]);
    try std.testing.expectEqualStrings("make test", out.items[1]);
    try std.testing.expectEqualStrings("make clean", out.items[2]);

    try collectPackageScripts(a, "{\"scripts\":{\"dev\":\"vite\",\"build\":\"tsc\",\"bad name\":\"x\"}}", &out);
    try std.testing.expectEqual(@as(usize, 5), out.items.len);
    try std.testing.expectEqualStrings("npm run build", out.items[3]);
    try std.testing.expectEqualStrings("npm run dev", out.items[4]);

    // A malformed package.json, or one without scripts, contributes nothing.
    var bad: std.ArrayList([]const u8) = .empty;
    defer bad.deinit(a);
    try collectPackageScripts(a, "{not json", &bad);
    try collectPackageScripts(a, "{\"name\":\"x\"}", &bad);
    try std.testing.expectEqual(@as(usize, 0), bad.items.len);
}

test "projectCommandsNote reads a Makefile and package.json and is empty without them" {
    const gpa = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const dir = ".zig-cache/zaif-project-commands";
    std.Io.Dir.cwd().createDirPath(io, dir) catch {};
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dir ++ "/Makefile", .data = "build:\n\techo build\ntest:\n\techo test\n" }) catch {};
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dir ++ "/package.json", .data = "{\"scripts\":{\"lint\":\"eslint .\",\"dev\":\"vite\"}}" }) catch {};

    const note = try projectCommandsNote(gpa, io, dir);
    defer gpa.free(note);
    try std.testing.expect(std.mem.indexOf(u8, note, "make build") != null);
    try std.testing.expect(std.mem.indexOf(u8, note, "make test") != null);
    try std.testing.expect(std.mem.indexOf(u8, note, "npm run dev") != null);
    try std.testing.expect(std.mem.indexOf(u8, note, "npm run lint") != null);
    try std.testing.expect(std.mem.indexOf(u8, note, "Project commands in this workdir") != null);
    try std.testing.expect(note.len < 400);

    const missing = try projectCommandsNote(gpa, io, dir ++ "/nope");
    defer gpa.free(missing);
    try std.testing.expectEqualStrings("", missing);

    const rendered = try renderProjectCommands(gpa, &.{});
    defer gpa.free(rendered);
    try std.testing.expectEqualStrings("", rendered);
}

test "the zcli notes point at the guide, the tree and the scaffolder" {
    for ([_][]const u8{ zcli_note, zcli_project_note }) |note| {
        try std.testing.expect(std.mem.indexOf(u8, note, "zcli guide") != null);
        try std.testing.expect(std.mem.indexOf(u8, note, "zcli tree --show-options") != null);
        try std.testing.expect(std.mem.indexOf(u8, note, "zcli add command") != null);
        try std.testing.expect(std.mem.indexOf(u8, note, "zcli add arg") != null);
        try std.testing.expect(std.mem.indexOf(u8, note, "zcli add option") != null);
        try std.testing.expect(std.mem.indexOf(u8, note, "zcli mv") != null);
        try std.testing.expect(std.mem.indexOf(u8, note, "zcli rm command") != null);
        try std.testing.expect(std.mem.indexOf(u8, note, "zig build test") != null);
        // Paid for on every request: keep the note to a couple of lines.
        try std.testing.expect(note.len < 520);
    }
    try std.testing.expect(std.mem.indexOf(u8, zcli_project_note, "This is a zcli project") != null);
    try std.testing.expect(std.mem.indexOf(u8, zcli_project_note, "src/commands") != null);
    try std.testing.expect(std.mem.indexOf(u8, zcli_note, "This is a zcli project") == null);
}

test "renderZcliNote picks the project wording" {
    const alloc = std.testing.allocator;
    const plain = try renderZcliNote(alloc, false);
    defer alloc.free(plain);
    try std.testing.expectEqualStrings(zcli_note, plain);
    const project = try renderZcliNote(alloc, true);
    defer alloc.free(project);
    try std.testing.expectEqualStrings(zcli_project_note, project);
}

// ---------------------------------------------------------------------------
// Skills
// ---------------------------------------------------------------------------

/// One file in the skills directory: its name, its path and its first line.
pub const Skill = struct {
    name: []const u8,
    path: []const u8,
    summary: []const u8,
};

/// A directory with more files than this is a mistake, not a library.
pub const max_skills: usize = 50;
const max_skill_summary: usize = 120;

fn firstLine(alloc: std.mem.Allocator, io: Io, path: []const u8) ![]const u8 {
    const text = Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(4096)) catch return alloc.dupe(u8, "");
    defer alloc.free(text);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r#");
        if (trimmed.len == 0) continue;
        return alloc.dupe(u8, trimmed[0..@min(trimmed.len, max_skill_summary)]);
    }
    return alloc.dupe(u8, "");
}

/// The `*.md` files directly inside `dir`, sorted by name. A missing
/// directory is not an error: there are simply no skills.
pub fn listSkills(alloc: std.mem.Allocator, io: Io, dir: []const u8) ![]Skill {
    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |n| alloc.free(n);
        names.deinit(alloc);
    }

    var d = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return alloc.alloc(Skill, 0);
    defer d.close(io);

    var it = d.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".md")) continue;
        if (names.items.len >= max_skills) break;
        try names.append(alloc, try alloc.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);

    var out: std.ArrayList(Skill) = .empty;
    errdefer {
        for (out.items) |s| {
            alloc.free(s.name);
            alloc.free(s.path);
            alloc.free(s.summary);
        }
        out.deinit(alloc);
    }
    for (names.items) |name| {
        const path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, name });
        const summary = firstLine(alloc, io, path) catch try alloc.dupe(u8, "");
        const owned_name = try alloc.dupe(u8, name);
        out.append(alloc, .{ .name = owned_name, .path = path, .summary = summary }) catch |err| {
            alloc.free(owned_name);
            alloc.free(path);
            alloc.free(summary);
            return err;
        };
    }
    return out.toOwnedSlice(alloc);
}

pub fn freeSkills(alloc: std.mem.Allocator, skills: []Skill) void {
    for (skills) |s| {
        alloc.free(s.name);
        alloc.free(s.path);
        alloc.free(s.summary);
    }
    alloc.free(skills);
}

/// The skills paragraph for the system prompt, or an empty string when there
/// are none. It only names each file and where it is: the model reads the file
/// with the bash tool when a task matches, so the prompt stays small and the
/// paragraph can sit in the cached prefix.
pub fn renderSkills(alloc: std.mem.Allocator, io: Io, dir: []const u8) ![]const u8 {
    const skills = try listSkills(alloc, io, dir);
    defer freeSkills(alloc, skills);
    if (skills.len == 0) return alloc.dupe(u8, "");

    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("\nSkills written for this machine. When a task matches one, read it with `cat` instead of working it out again:\n");
    for (skills) |skill| {
        try w.print("- {s} ({s})", .{ skill.name, skill.path });
        if (skill.summary.len > 0) try w.print(": {s}", .{skill.summary});
        try w.writeAll("\n");
    }
    return aw.toOwnedSlice();
}

/// Skills from several directories, in order. A file name that appears again
/// in a later directory replaces the earlier one, so a project skill overrides
/// a global skill with the same name. The result is sorted by name. A missing
/// directory contributes nothing.
pub fn listSkillsFrom(alloc: std.mem.Allocator, io: Io, dirs: []const []const u8) ![]Skill {
    var merged = std.ArrayList(Skill).empty;
    errdefer {
        for (merged.items) |s| {
            alloc.free(s.name);
            alloc.free(s.path);
            alloc.free(s.summary);
        }
        merged.deinit(alloc);
    }

    for (dirs) |dir| {
        const found = try listSkills(alloc, io, dir);
        for (found) |skill| {
            var replaced = false;
            for (merged.items, 0..) |existing, i| {
                if (!std.mem.eql(u8, existing.name, skill.name)) continue;
                alloc.free(merged.items[i].name);
                alloc.free(merged.items[i].path);
                alloc.free(merged.items[i].summary);
                merged.items[i] = skill;
                replaced = true;
                break;
            }
            if (!replaced) try merged.append(alloc, skill);
        }
        // listSkills handed its strings to the merged list; only the slice
        // itself is left to release.
        alloc.free(found);
    }

    std.mem.sort(Skill, merged.items, {}, struct {
        fn less(_: void, a: Skill, b: Skill) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.less);

    return merged.toOwnedSlice(alloc);
}

/// The skills paragraph for several directories, or an empty string when none
/// of them holds a skill.
pub fn renderSkillsFrom(alloc: std.mem.Allocator, io: Io, dirs: []const []const u8) ![]const u8 {
    const skills = try listSkillsFrom(alloc, io, dirs);
    defer freeSkills(alloc, skills);
    if (skills.len == 0) return alloc.dupe(u8, "");

    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("\nSkills written for this machine. When a task matches one, read it with `cat` instead of working it out again:\n");
    for (skills) |skill| {
        try w.print("- {s} ({s})", .{ skill.name, skill.path });
        if (skill.summary.len > 0) try w.print(": {s}", .{skill.summary});
        try w.writeAll("\n");
    }
    return aw.toOwnedSlice();
}

test "a later skills directory overrides an earlier file of the same name" {
    const gpa = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    const global_dir = ".zig-cache/zaif-skills-global";
    const project_dir = ".zig-cache/zaif-skills-project";
    std.Io.Dir.cwd().createDirPath(io, global_dir) catch {};
    std.Io.Dir.cwd().createDirPath(io, project_dir) catch {};
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = global_dir ++ "/deploy.md", .data = "# Deploy\nGlobal way\n" }) catch {};
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = global_dir ++ "/incident.md", .data = "# Incident\nGlobal incident\n" }) catch {};
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = project_dir ++ "/deploy.md", .data = "# Deploy (project)\nProject way\n" }) catch {};

    const dirs = [_][]const u8{ global_dir, project_dir };
    const skills = try listSkillsFrom(gpa, io, &dirs);
    defer freeSkills(gpa, skills);

    try std.testing.expectEqual(@as(usize, 2), skills.len);
    try std.testing.expectEqualStrings("deploy.md", skills[0].name);
    // The summary is the heading line, so the override shows in it.
    try std.testing.expectEqualStrings("Deploy (project)", skills[0].summary);
    try std.testing.expect(std.mem.startsWith(u8, skills[0].path, project_dir));
    try std.testing.expectEqualStrings("incident.md", skills[1].name);
    try std.testing.expectEqualStrings("Incident", skills[1].summary);

    const missing = try renderSkillsFrom(gpa, io, &[_][]const u8{".zig-cache/zaif-skills-none"});
    defer gpa.free(missing);
    try std.testing.expectEqualStrings("", missing);
}

test "listSkills reads the md files of a directory with their first line" {
    const gpa = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const dir = ".zig-cache/zaif-skills-test";
    std.Io.Dir.cwd().createDirPath(io, dir) catch {};
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dir ++ "/deploy.md", .data = "# Deploy\nHow to ship a release\nmore text\n" }) catch {};
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dir ++ "/notes.txt", .data = "ignored" }) catch {};

    const skills = try listSkills(gpa, io, dir);
    defer freeSkills(gpa, skills);

    try std.testing.expectEqual(@as(usize, 1), skills.len);
    try std.testing.expectEqualStrings("deploy.md", skills[0].name);
    // The first line is a heading; its markers are stripped, so the summary is
    // the heading text.
    try std.testing.expectEqualStrings("Deploy", skills[0].summary);

    const rendered = try renderSkills(gpa, io, dir);
    defer gpa.free(rendered);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "deploy.md") != null);

    const missing = try renderSkills(gpa, io, dir ++ "/nope");
    defer gpa.free(missing);
    try std.testing.expectEqualStrings("", missing);
}
