//! The optional OS sandbox around the bash tool: mode parsing, the macOS
//! seatbelt profile and argv, the Linux bubblewrap argv, and the prompt and
//! capability text.
//!
//! It bounds the bash child and its descendants only: no sandbox for the zaif
//! process itself. `docs/capabilities.md` is the authoritative description of
//! what the boundary covers and what it does not.

const std = @import("std");
const builtin = @import("builtin");

pub const Mode = enum {
    off,
    read_only,
    workspace,

    pub fn name(self: Mode) []const u8 {
        return switch (self) {
            .off => "off",
            .read_only => "read-only",
            .workspace => "workspace",
        };
    }
};

/// The three values the `sandbox` config key accepts. Null means a typo: the
/// bash tool then refuses to run, it does not fall back to an unsandboxed
/// command.
pub fn parseMode(text: []const u8) ?Mode {
    if (std.mem.eql(u8, text, "off")) return .off;
    if (std.mem.eql(u8, text, "read-only")) return .read_only;
    if (std.mem.eql(u8, text, "workspace")) return .workspace;
    return null;
}

/// The name `zaif capabilities` prints for the configured value: the off
/// setting has always read as "none".
pub fn summaryName(text: []const u8) []const u8 {
    return if (std.mem.eql(u8, text, "off")) "none" else text;
}

/// The helper binary this OS needs to enforce a sandbox.
pub fn helperName() []const u8 {
    return if (builtin.os.tag == .macos) "sandbox-exec" else "bwrap";
}

/// Absolute, symlink-free paths. Both kernels match resolved paths, so the
/// caller resolves them first (`/tmp` is `/private/tmp` on macOS).
pub const Paths = struct {
    workdir: []const u8,
    outputs: []const u8,
    tmp: []const u8 = "/tmp",
};

/// Quote one path for a Seatbelt profile string: backslash and double quote
/// are escaped, and whitespace uses the escape forms the profile language
/// accepts. (A path with quotes or a backslash in the workdir works.)
fn writeSbplString(w: *std.Io.Writer, text: []const u8) !void {
    try w.writeByte('"');
    for (text) |c| switch (c) {
        '\\' => try w.writeAll("\\\\"),
        '"' => try w.writeAll("\\\""),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        else => try w.writeByte(c),
    };
    try w.writeByte('"');
}

/// The Seatbelt profile handed to `sandbox-exec -p`.
///
/// Reads stay broadly allowed via `(allow default)`. All file writes are then
/// denied and, last (Seatbelt gives the last matching rule precedence), only
/// the paths the mode grants are re-allowed. `read-only` grants no path except
/// `/dev/null`, which shells and tools expect to open for writing. `network`
/// adds `(deny network*)` unless `sandbox_network` is set. An `off` mode
/// returns a permissive profile; the caller does not use it.
pub fn seatbeltProfile(alloc: std.mem.Allocator, mode: Mode, network: bool, paths: Paths) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("(version 1)\n(allow default)\n");
    if (mode != .off) {
        try w.writeAll("(deny file-write*)\n");
        try w.writeAll("(allow file-write* (literal \"/dev/null\")");
        if (mode == .workspace) {
            try w.writeAll("\n  (subpath ");
            try writeSbplString(w, paths.workdir);
            try w.writeAll(")");
            try w.writeAll("\n  (subpath ");
            try writeSbplString(w, paths.tmp);
            try w.writeAll(")");
            try w.writeAll("\n  (subpath ");
            try writeSbplString(w, paths.outputs);
            try w.writeAll(")");
        }
        try w.writeAll(")\n");
        if (!network) try w.writeAll("(deny network*)\n");
    }
    return try aw.toOwnedSlice();
}

/// `sandbox-exec -p <profile> <bash> -lc <command>`.
pub fn seatbeltArgv(
    alloc: std.mem.Allocator,
    helper: []const u8,
    bash: []const u8,
    command: []const u8,
    profile: []const u8,
) ![][]const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(alloc);
    try list.appendSlice(alloc, &.{ helper, "-p", profile, bash, "-lc", command });
    return list.toOwnedSlice(alloc);
}

fn addBind(alloc: std.mem.Allocator, list: *std.ArrayList([]const u8), bound: *std.ArrayList([]const u8), path: []const u8) !void {
    for (bound.items) |seen| {
        if (std.mem.eql(u8, seen, path)) return;
    }
    try bound.append(alloc, path);
    try list.appendSlice(alloc, &.{ "--bind", path, path });
}

/// `bwrap --ro-bind / / ... <bash> -lc <command>`.
///
/// The root is bound read-only; in workspace mode only the workdir, /tmp and
/// the outputs dir become writable. `--dev /dev` and `--proc /proc` give the
/// child the usual device nodes and process view; `--unshare-net` removes the
/// network unless `sandbox_network` is set; `--die-with-parent` keeps a
/// daemonised child from outliving the bash call.
pub fn bwrapArgv(
    alloc: std.mem.Allocator,
    helper: []const u8,
    bash: []const u8,
    command: []const u8,
    mode: Mode,
    network: bool,
    paths: Paths,
) ![][]const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(alloc);
    try list.append(alloc, helper);
    try list.append(alloc, "--die-with-parent");
    if (!network) try list.append(alloc, "--unshare-net");
    try list.appendSlice(alloc, &.{ "--ro-bind", "/", "/" });
    try list.appendSlice(alloc, &.{ "--dev", "/dev" });
    try list.appendSlice(alloc, &.{ "--proc", "/proc" });
    if (mode == .workspace) {
        var bound: std.ArrayList([]const u8) = .empty;
        defer bound.deinit(alloc);
        try addBind(alloc, &list, &bound, paths.tmp);
        try addBind(alloc, &list, &bound, paths.workdir);
        try addBind(alloc, &list, &bound, paths.outputs);
    }
    try list.appendSlice(alloc, &.{ bash, "-lc", command });
    return list.toOwnedSlice(alloc);
}

/// The platform's wrapper argv: Seatbelt on macOS, bubblewrap elsewhere.
/// The caller has already checked that the helper exists.
pub fn wrapArgv(
    alloc: std.mem.Allocator,
    helper: []const u8,
    bash: []const u8,
    command: []const u8,
    mode: Mode,
    network: bool,
    paths: Paths,
) ![][]const u8 {
    if (builtin.os.tag == .macos) {
        const profile = try seatbeltProfile(alloc, mode, network, paths);
        return seatbeltArgv(alloc, helper, bash, command, profile);
    }
    return bwrapArgv(alloc, helper, bash, command, mode, network, paths);
}

/// One line for the system prompt, or "" for `off`. The template adds the
/// newlines around it, so this ends with one newline only when non-empty.
pub fn promptNote(alloc: std.mem.Allocator, mode: Mode, network: bool) ![]const u8 {
    if (mode == .off) return "";
    const net = if (network) "on" else "off";
    return switch (mode) {
        .read_only => try std.fmt.allocPrint(alloc, "The bash tool is sandboxed (read-only): all file writes are denied; network is {s}.\n", .{net}),
        .workspace => try std.fmt.allocPrint(alloc, "The bash tool is sandboxed (workspace): writes are limited to the workdir, /tmp and the session's outputs directory; network is {s}.\n", .{net}),
        .off => "",
    };
}

/// Why a bash call could not start because of the sandbox, in words. Used for
/// the tool result; other errors keep the generic "failed to run bash" text.
pub fn failureText(alloc: std.mem.Allocator, err: anyerror, mode_text: []const u8) ![]const u8 {
    if (err == error.SandboxHelperMissing) {
        return std.fmt.allocPrint(alloc, "[error] sandbox \"{s}\" needs {s} on PATH; the command was not run (install it or set sandbox to \"off\")", .{ mode_text, helperName() });
    }
    if (err == error.InvalidSandboxMode) {
        return std.fmt.allocPrint(alloc, "[error] unknown sandbox mode \"{s}\": use off, read-only or workspace; the command was not run", .{mode_text});
    }
    return std.fmt.allocPrint(alloc, "[error] failed to run bash: {s}", .{@errorName(err)});
}

test "sandbox modes parse, name and summarise" {
    try std.testing.expectEqual(Mode.off, parseMode("off").?);
    try std.testing.expectEqual(Mode.read_only, parseMode("read-only").?);
    try std.testing.expectEqual(Mode.workspace, parseMode("workspace").?);
    try std.testing.expect(parseMode("workspace-write") == null);
    try std.testing.expect(parseMode("") == null);
    try std.testing.expectEqualStrings("read-only", Mode.read_only.name());
    try std.testing.expectEqualStrings("none", summaryName("off"));
    try std.testing.expectEqualStrings("workspace", summaryName("workspace"));
}

test "the seatbelt profile allows writes only where the mode says" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const paths: Paths = .{ .workdir = "/Users/me/work", .outputs = "/home/me/.cache/zaif/ai/s/log/outputs", .tmp = "/private/tmp" };

    const ws = try seatbeltProfile(a, .workspace, false, paths);
    try std.testing.expect(std.mem.indexOf(u8, ws, "(deny file-write*)") != null);
    try std.testing.expect(std.mem.indexOf(u8, ws, "(subpath \"/Users/me/work\")") != null);
    try std.testing.expect(std.mem.indexOf(u8, ws, "(subpath \"/private/tmp\")") != null);
    try std.testing.expect(std.mem.indexOf(u8, ws, "(subpath \"/home/me/.cache/zaif/ai/s/log/outputs\")") != null);
    try std.testing.expect(std.mem.indexOf(u8, ws, "(literal \"/dev/null\")") != null);
    try std.testing.expect(std.mem.indexOf(u8, ws, "(deny network*)") != null);

    const ro = try seatbeltProfile(a, .read_only, false, paths);
    try std.testing.expect(std.mem.indexOf(u8, ro, "(deny file-write*)") != null);
    try std.testing.expect(std.mem.indexOf(u8, ro, "(subpath ") == null);
    try std.testing.expect(std.mem.indexOf(u8, ro, "(deny network*)") != null);

    const net = try seatbeltProfile(a, .workspace, true, paths);
    try std.testing.expect(std.mem.indexOf(u8, net, "(deny network*)") == null);
    try std.testing.expect(std.mem.indexOf(u8, net, "(subpath \"/Users/me/work\")") != null);
}

test "seatbelt strings escape quotes, backslashes and newlines" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const prof = try seatbeltProfile(a, .workspace, false, .{
        .workdir = "/tmp/a\"b\\c\nd",
        .outputs = "/tmp/out",
        .tmp = "/tmp",
    });
    try std.testing.expect(std.mem.indexOf(u8, prof, "(subpath \"/tmp/a\\\"b\\\\c\\nd\")") != null);
    try std.testing.expect(std.mem.indexOf(u8, prof, "(subpath \"/tmp/out\")") != null);
}

test "the bubblewrap argv ro-binds the root and binds only the granted paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const paths: Paths = .{ .workdir = "/home/me/work", .outputs = "/home/me/ai/s/log/outputs", .tmp = "/tmp" };
    const argv = try bwrapArgv(a, "/usr/bin/bwrap", "/bin/bash", "echo hi", .workspace, false, paths);
    const joined = try std.mem.join(a, " ", argv);
    try std.testing.expect(std.mem.startsWith(u8, joined, "/usr/bin/bwrap "));
    try std.testing.expect(std.mem.indexOf(u8, joined, "--ro-bind / /") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, "--dev /dev") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, "--proc /proc") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, "--unshare-net") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, "--bind /tmp /tmp") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, "--bind /home/me/work /home/me/work") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, "--bind /home/me/ai/s/log/outputs /home/me/ai/s/log/outputs") != null);
    try std.testing.expect(std.mem.endsWith(u8, joined, "/bin/bash -lc echo hi"));

    const ro = try std.mem.join(a, " ", try bwrapArgv(a, "/usr/bin/bwrap", "/bin/bash", "cat f", .read_only, false, paths));
    try std.testing.expect(std.mem.indexOf(u8, ro, "--bind") == null);
    try std.testing.expect(std.mem.indexOf(u8, ro, "--unshare-net") != null);

    const net = try std.mem.join(a, " ", try bwrapArgv(a, "/usr/bin/bwrap", "/bin/bash", "true", .workspace, true, paths));
    try std.testing.expect(std.mem.indexOf(u8, net, "--unshare-net") == null);
    try std.testing.expect(std.mem.indexOf(u8, net, "--bind /home/me/work /home/me/work") != null);
}

test "bubblewrap binds each path once when the workdir is inside it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const argv = try bwrapArgv(a, "bwrap", "bash", "true", .workspace, false, .{
        .workdir = "/tmp",
        .outputs = "/tmp",
        .tmp = "/tmp",
    });
    const joined = try std.mem.join(a, " ", argv);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, joined, "--bind /tmp /tmp"));
}

test "the prompt line says which bound applies and whether the network is on" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("", try promptNote(a, .off, false));
    const ws = try promptNote(a, .workspace, false);
    try std.testing.expect(std.mem.indexOf(u8, ws, "sandboxed (workspace)") != null);
    try std.testing.expect(std.mem.indexOf(u8, ws, "writes are limited to the workdir") != null);
    try std.testing.expect(std.mem.indexOf(u8, ws, "network is off") != null);
    try std.testing.expect(std.mem.endsWith(u8, ws, "\n"));
    const on = try promptNote(a, .read_only, true);
    try std.testing.expect(std.mem.indexOf(u8, on, "sandboxed (read-only)") != null);
    try std.testing.expect(std.mem.indexOf(u8, on, "all file writes are denied") != null);
    try std.testing.expect(std.mem.indexOf(u8, on, "network is on") != null);
}

test "a sandbox startup failure names the helper or the bad mode" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const missing = try failureText(a, error.SandboxHelperMissing, "workspace");
    try std.testing.expect(std.mem.indexOf(u8, missing, helperName()) != null);
    try std.testing.expect(std.mem.indexOf(u8, missing, "not run") != null);
    const bad = try failureText(a, error.InvalidSandboxMode, "readonly");
    try std.testing.expect(std.mem.indexOf(u8, bad, "unknown sandbox mode") != null);
    const other = try failureText(a, error.AccessDenied, "off");
    try std.testing.expectEqualStrings("[error] failed to run bash: AccessDenied", other);
}
