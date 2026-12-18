//! Terminal host integration: the pane title command zaif hands to the
//! multiplexer around it.
//!
//! Two hosts are understood. When `ZAIF_PANE_ID` is set (a host multiplexer
//! exports it for every pane child) the title goes to the host binary named by
//! `ZAIF_HOST_BIN`: `<bin> action rename-pane <text> --pane-id <id>`. Inside
//! tmux, where `TMUX` and `TMUX_PANE` are set, it goes through `tmux
//! select-pane -t <pane> -T <title>`. The command is only built, then spawned
//! and waited for; a missing binary or a failed spawn is ignored because the
//! title is a nicety, never a reason to fail a turn.

const std = @import("std");
const Io = std.Io;

/// A title command ready to spawn. The argv slots borrow the strings they were
/// built from, so they are only valid while those are alive.
pub const Command = struct {
    argv: [6][]const u8,
    /// A bare name (no '/') is looked up on PATH; an absolute path is used as is.
    expand_arg0: bool,

    pub fn args(self: *const Command) []const []const u8 {
        return self.argv[0..];
    }
};

/// The environment variables host selection depends on.
pub const Env = struct {
    /// ZAIF_PANE_ID: the pane id a host multiplexer gives every pane child.
    pane_id: ?[]const u8 = null,
    /// TMUX: set inside a tmux client; TMUX_PANE names this pane (e.g. %3).
    tmux: ?[]const u8 = null,
    tmux_pane: ?[]const u8 = null,
    /// ZAIF_HOST_BIN: the host's title binary for the pane protocol.
    host_bin: ?[]const u8 = null,
    /// PATH, searched for a bare command name.
    path: ?[]const u8 = null,
};

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const v = value orelse return null;
    return if (v.len > 0) v else null;
}

/// The host-related variables of this process, read once per title update.
pub fn processEnv() Env {
    const get = struct {
        fn one(name: [*:0]const u8) ?[]const u8 {
            const value = std.c.getenv(name) orelse return null;
            return std.mem.span(value);
        }
    };
    return .{
        .pane_id = get.one("ZAIF_PANE_ID"),
        .tmux = get.one("TMUX"),
        .tmux_pane = get.one("TMUX_PANE"),
        .host_bin = get.one("ZAIF_HOST_BIN"),
        .path = get.one("PATH"),
    };
}

/// Pick the host from the environment and build its title argv. An explicit
/// ZAIF_PANE_ID means a host pane and wins over tmux; otherwise TMUX plus
/// TMUX_PANE select the tmux pane. No pane means no command.
pub fn command(env: Env, text: []const u8) ?Command {
    if (nonEmpty(env.pane_id)) |pane| {
        // The host binary is named by ZAIF_HOST_BIN; without it (or with an
        // empty value) there is no title command.
        const bin: []const u8 = nonEmpty(env.host_bin) orelse return null;
        return .{
            .argv = .{ bin, "action", "rename-pane", text, "--pane-id", pane },
            .expand_arg0 = std.mem.indexOfScalar(u8, bin, '/') == null,
        };
    }
    if (nonEmpty(env.tmux) != null) {
        const pane = nonEmpty(env.tmux_pane) orelse return null;
        return .{
            .argv = .{ "tmux", "select-pane", "-t", pane, "-T", text },
            .expand_arg0 = true,
        };
    }
    return null;
}

/// Push one title update to whichever host pane this process is in. Failures
/// (no multiplexer, no binary, a dying child) are ignored on purpose: the title
/// is a nicety and must not fail a turn.
pub fn pushTitle(alloc: std.mem.Allocator, io: Io, text: []const u8) void {
    pushTitleWithEnv(alloc, io, processEnv(), text);
}

/// The same, for an explicit environment snapshot: tests use this to point the
/// search at a temporary PATH and a fake host binary without touching the
/// process environment.
pub fn pushTitleWithEnv(alloc: std.mem.Allocator, io: Io, env: Env, text: []const u8) void {
    var cmd = command(env, text) orelse return;
    var resolved: ?[]u8 = null;
    defer if (resolved) |path| alloc.free(path);
    if (cmd.expand_arg0) {
        // std.process.spawn's expand_arg0 searches the PATH of the Io
        // implementation's environment, which main leaves empty; resolve a bare
        // host name against PATH ourselves.
        resolved = resolveOnPath(alloc, io, cmd.argv[0], env.path) catch return;
        const path = resolved orelse return;
        cmd.argv[0] = path;
    }
    var child = std.process.spawn(io, .{
        .argv = cmd.args(),
        .expand_arg0 = .no_expand,
        .environ_map = null,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return;
    _ = child.wait(io) catch {};
}

/// Find a bare command name on PATH (a missing PATH falls back to the usual
/// system directories, like util.resolveExecutable). The caller owns the
/// result. A name with a '/' is used as given and is not searched.
fn resolveOnPath(alloc: std.mem.Allocator, io: Io, name: []const u8, path: ?[]const u8) !?[]u8 {
    if (std.mem.indexOfScalar(u8, name, '/') != null) return null;
    var it = std.mem.tokenizeScalar(u8, path orelse "/usr/bin:/bin:/usr/sbin:/sbin", ':');
    while (it.next()) |dir| {
        const cand = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, name });
        Io.Dir.accessAbsolute(io, cand, .{}) catch {
            alloc.free(cand);
            continue;
        };
        return cand;
    }
    return null;
}

// ===========================================================================
// Tests
// ===========================================================================

test "the host title command picks a host pane or tmux from the environment" {
    try std.testing.expect(command(.{}, "AI t1") == null);

    // ZAIF_PANE_ID is a host pane; ZAIF_HOST_BIN names its title binary.
    try std.testing.expect(command(.{ .pane_id = "7" }, "AI t1") == null);
    const pane_host = command(.{ .pane_id = "7", .host_bin = "pane-host" }, "AI t1").?;
    try std.testing.expectEqualStrings("pane-host", pane_host.argv[0]);
    try std.testing.expectEqualStrings("action", pane_host.argv[1]);
    try std.testing.expectEqualStrings("rename-pane", pane_host.argv[2]);
    try std.testing.expectEqualStrings("AI t1", pane_host.argv[3]);
    try std.testing.expectEqualStrings("--pane-id", pane_host.argv[4]);
    try std.testing.expectEqualStrings("7", pane_host.argv[5]);
    try std.testing.expect(pane_host.expand_arg0);

    const custom = command(.{ .pane_id = "7", .host_bin = "/opt/pane-host" }, "AI t1").?;
    try std.testing.expectEqualStrings("/opt/pane-host", custom.argv[0]);
    try std.testing.expect(!custom.expand_arg0);

    // TMUX alone is not enough: TMUX_PANE names the pane whose title to set.
    try std.testing.expect(command(.{ .tmux = "/tmp/tmux-501/default,1,0" }, "AI t1") == null);
    const tmux = command(.{ .tmux = "/tmp/tmux-501/default,1,0", .tmux_pane = "%3" }, "AI t1").?;
    try std.testing.expectEqualStrings("tmux", tmux.argv[0]);
    try std.testing.expectEqualStrings("select-pane", tmux.argv[1]);
    try std.testing.expectEqualStrings("-t", tmux.argv[2]);
    try std.testing.expectEqualStrings("%3", tmux.argv[3]);
    try std.testing.expectEqualStrings("-T", tmux.argv[4]);
    try std.testing.expectEqualStrings("AI t1", tmux.argv[5]);
    try std.testing.expect(tmux.expand_arg0);

    // A host given explicitly still wins inside tmux.
    const both = command(.{ .pane_id = "7", .host_bin = "pane-host", .tmux = "x", .tmux_pane = "%3" }, "AI t1").?;
    try std.testing.expectEqualStrings("pane-host", both.argv[0]);

    // An explicitly empty ZAIF_HOST_BIN keeps the old no-op behaviour.
    try std.testing.expect(command(.{ .pane_id = "7", .host_bin = "" }, "AI t1") == null);
}

test "the pane title is handed to the host binary" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir);

    const host_path = try std.fmt.allocPrint(alloc, "{s}/fake-host", .{dir});
    defer alloc.free(host_path);
    const out_path = try std.fmt.allocPrint(alloc, "{s}/argv.txt", .{dir});
    defer alloc.free(out_path);

    // A stand-in for the host multiplexer: it records the argv it was given.
    const script = try std.fmt.allocPrint(alloc, "#!/bin/sh\nprintf '%s\\n' \"$@\" >> '{s}'\n", .{out_path});
    defer alloc.free(script);
    try tmp.dir.writeFile(io, .{ .sub_path = "fake-host", .data = script });

    const host_z = try alloc.dupeSentinel(u8, host_path, 0);
    defer alloc.free(host_z);
    // writeFile does not promise the mode, so make the stand-in executable.
    _ = std.c.chmod(host_z.ptr, 0o755);

    pushTitleWithEnv(alloc, io, .{ .pane_id = "7", .host_bin = host_path }, "AI t3 12.0k $0.42");

    const recorded = try std.Io.Dir.cwd().readFileAlloc(io, out_path, alloc, .limited(4096));
    defer alloc.free(recorded);
    try std.testing.expect(std.mem.indexOf(u8, recorded, "action") != null);
    try std.testing.expect(std.mem.indexOf(u8, recorded, "rename-pane") != null);
    try std.testing.expect(std.mem.indexOf(u8, recorded, "AI t3 12.0k $0.42") != null);
    try std.testing.expect(std.mem.indexOf(u8, recorded, "--pane-id") != null);
    try std.testing.expect(std.mem.indexOf(u8, recorded, "7") != null);
}

test "a tmux pane title is sent with select-pane -T" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir);

    const out_path = try std.fmt.allocPrint(alloc, "{s}/tmux-argv.txt", .{dir});
    defer alloc.free(out_path);
    const script = try std.fmt.allocPrint(alloc, "#!/bin/sh\nprintf '%s\\n' \"$@\" >> '{s}'\n", .{out_path});
    defer alloc.free(script);
    try tmp.dir.writeFile(io, .{ .sub_path = "tmux", .data = script });
    const tmux_path = try std.fmt.allocPrint(alloc, "{s}/tmux", .{dir});
    defer alloc.free(tmux_path);
    const tmux_z = try alloc.dupeSentinel(u8, tmux_path, 0);
    defer alloc.free(tmux_z);
    _ = std.c.chmod(tmux_z.ptr, 0o755);

    pushTitleWithEnv(alloc, io, .{
        .tmux = "/tmp/tmux-test/default,1,0",
        .tmux_pane = "%3",
        .path = dir,
    }, "AI done t1 0.1k $0.00");

    const recorded = try std.Io.Dir.cwd().readFileAlloc(io, out_path, alloc, .limited(4096));
    defer alloc.free(recorded);
    try std.testing.expectEqualStrings("select-pane\n-t\n%3\n-T\nAI done t1 0.1k $0.00\n", recorded);

    // tmux on PATH is part of the contract: with no tmux there the title is skipped.
    const no_bin_path = try std.fmt.allocPrint(alloc, "{s}/no-such-bin", .{dir});
    defer alloc.free(no_bin_path);
    pushTitleWithEnv(alloc, io, .{ .tmux = "x", .tmux_pane = "%3", .path = no_bin_path }, "AI done t2 0.2k $0.00");
    const after = try std.Io.Dir.cwd().readFileAlloc(io, out_path, alloc, .limited(4096));
    defer alloc.free(after);
    try std.testing.expectEqualStrings(recorded, after);
}
