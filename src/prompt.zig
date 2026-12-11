//! System prompt assembly: the fixed text, the working directory, and the tools
//! that happen to be installed. Pure functions, so the tests here need no I/O.

const std = @import("std");
const Io = std.Io;
const config = @import("config.zig");
const Config = config.Config;
const provider = @import("provider.zig");
const bash_tool = @import("bash_tool.zig");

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
    "`autocli <site> <command> [args] --format json --limit N` returns structured " ++
    "data in one call, which costs far fewer tokens than curl plus parsing. " ++
    "When a task needs a site without an adapter, write " ++
    "`~/.autocli/adapters/<site>/<command>.yaml` once and call it next time.\n";

/// The note when autocli is installed, an empty string otherwise.
pub fn autocliNote(alloc: std.mem.Allocator, io: Io) ![]const u8 {
    if (!toolOnPath(alloc, io, "autocli")) return alloc.dupe(u8, "");
    return alloc.dupe(u8, autocli_note);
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

pub fn renderPrompt(alloc: std.mem.Allocator, transcript_path: []const u8, workdir: []const u8, tools_note: []const u8) ![]const u8 {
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
    // Paid for on every request: a longer note would cost more than it saves.
    try std.testing.expect(autocli_note.len < 420);
}

test "auto profile nudges cheap models only" {
    try std.testing.expectEqual(ToolProfile.full, resolveProfile(.{ .model = "deepseek-flash" }));
    try std.testing.expectEqual(ToolProfile.full, resolveProfile(.{ .model = "gpt-5-mini" }));
    try std.testing.expectEqual(ToolProfile.minimal, resolveProfile(.{ .model = "claude-opus-4" }));
    try std.testing.expectEqual(ToolProfile.minimal, resolveProfile(.{ .model = "who-knows" }));
    try std.testing.expectEqual(ToolProfile.off, resolveProfile(.{ .tool_profile = "off" }));
}
