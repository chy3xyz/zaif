//! `zaif capabilities`: the effective capability summary of a session.
//!
//! docs/capabilities.md is the authoritative capability model; this module
//! prints the same facts for the config a session would actually use. It only
//! reads: no session lock, no task, no model call, and never a web token.

const std = @import("std");
const Io = std.Io;
const config = @import("config.zig");
const prompt_text = @import("prompt.zig");
const session_mod = @import("session.zig");
const attach = @import("attach.zig");
const bash_tool = @import("bash_tool.zig");
const sandbox = @import("sandbox.zig");
const web_paths = @import("web/paths.zig");
const web_store = @import("web/store.zig");

pub const schema_version: u32 = 1;

/// The limits a run reads from the session config, gathered in one place.
pub const Limits = struct {
    max_turns: u32,
    max_cost_usd: f64,
    bash_timeout_s: u32,
    tool_output_max_chars: usize,
    repeat_guard: u32,
    request_max_retries: u32,
    queue_timeout_s: u32,
    context_window: usize,
    compact_after_turns: u32,
    compact_over_tokens: usize,
    compact_at_window_fraction: f64,
};

pub const Summary = struct {
    session: []const u8,
    workdir: []const u8,
    provider: []const u8,
    model: []const u8,
    tool: []const u8 = "bash",
    sandbox: []const u8 = "none",
    sandbox_network: bool = false,
    /// The helper this OS needs for an enabled sandbox, and whether it is on
    /// PATH right now (an enabled sandbox without it refuses every bash call).
    sandbox_helper: []const u8 = "",
    sandbox_helper_found: bool = false,
    confirmation: []const u8 = "none",
    authority: []const u8 = "invoking user",
    tool_profile: []const u8,
    resolved_profile: []const u8,
    limits: Limits,
    bash_env_allow: []const []const u8,
    /// Names present in this process's environment that the bash tool would
    /// strip: secret-looking and not listed in bash_env_allow. Names only.
    bash_env_stripped: []const []const u8,
    web_on: bool,
    web_read_only: bool,
    attach_socket: []const u8,
    attach_socket_present: bool,
};

fn currentDirAlloc(alloc: std.mem.Allocator) ?[]const u8 {
    const Cwd = struct {
        extern "c" fn getcwd(buf: [*]u8, size: usize) ?[*:0]u8;
    };
    var buf: [4096]u8 = undefined;
    const p = Cwd.getcwd(&buf, buf.len) orelse return null;
    return alloc.dupe(u8, std.mem.span(p)) catch null;
}

fn profileName(p: prompt_text.ToolProfile) []const u8 {
    return switch (p) {
        .off => "off",
        .minimal => "minimal",
        .full => "full",
    };
}

fn isAllowed(name: []const u8, allow: []const []const u8) bool {
    for (allow) |item| {
        if (std.mem.eql(u8, item, name)) return true;
    }
    return false;
}

/// The names in `names` that the bash env filter strips: secret-looking and
/// not in bash_env_allow. Sorted, so the summary is stable across runs.
pub fn strippedNames(
    alloc: std.mem.Allocator,
    names: []const []const u8,
    allow: []const []const u8,
) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (names) |name| {
        if (!config.isSecretEnvName(name)) continue;
        if (isAllowed(name, allow)) continue;
        try out.append(alloc, try alloc.dupe(u8, name));
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    return try out.toOwnedSlice(alloc);
}

/// Scans this process's environment for the names the bash tool would strip.
fn environmentStripped(alloc: std.mem.Allocator, allow: []const []const u8) ![][]const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (std.c.environ[i]) |entry| : (i += 1) {
        const kv = std.mem.span(entry);
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        try names.append(alloc, kv[0..eq]);
    }
    return strippedNames(alloc, names.items, allow);
}

/// Read the effective summary from the session config. The workdir is the
/// config's when set, else the directory this command runs in (what a new
/// session would get). The web channel and attach socket are read from disk;
/// the token value is never kept in the summary.
pub fn build(
    alloc: std.mem.Allocator,
    io: Io,
    session_name: []const u8,
    cfg: config.Config,
) !Summary {
    const paths = try session_mod.resolvePaths(alloc, session_name);

    const workdir = if (cfg.workdir) |w|
        try alloc.dupe(u8, w)
    else
        try alloc.dupe(u8, currentDirAlloc(alloc) orelse ".");

    var web_on = false;
    var web_read_only = false;
    if (web_paths.tokenDir(alloc)) |token_dir| {
        if (web_store.readSessionToken(io, alloc, token_dir, session_name)) |token| {
            web_on = true;
            web_read_only = token.read_only;
        }
    }

    const socket = try attach.socketPath(alloc, paths.base, paths.dir);
    const socket_present = if (Io.Dir.cwd().access(io, socket, .{})) |_| true else |_| false;
    const helper_path = bash_tool.resolveExecutable(alloc, io, sandbox.helperName(), null) catch null;

    return .{
        .session = try alloc.dupe(u8, session_name),
        .workdir = workdir,
        .provider = cfg.provider,
        .model = cfg.model,
        .sandbox = sandbox.summaryName(cfg.sandbox),
        .sandbox_network = cfg.sandbox_network,
        .sandbox_helper = sandbox.helperName(),
        .sandbox_helper_found = helper_path != null,
        .tool_profile = cfg.tool_profile,
        .resolved_profile = profileName(prompt_text.resolveProfile(cfg)),
        .limits = .{
            .max_turns = cfg.max_turns,
            .max_cost_usd = cfg.max_cost_usd,
            .bash_timeout_s = cfg.bash_timeout_s,
            .tool_output_max_chars = cfg.tool_output_max_chars,
            .repeat_guard = cfg.repeat_guard,
            .request_max_retries = cfg.request_max_retries,
            .queue_timeout_s = cfg.queue_timeout_s,
            .context_window = cfg.context_window,
            .compact_after_turns = cfg.compact_after_turns,
            .compact_over_tokens = cfg.compact_over_tokens,
            .compact_at_window_fraction = cfg.compact_at_window_fraction,
        },
        .bash_env_allow = cfg.bash_env_allow,
        .bash_env_stripped = try environmentStripped(alloc, cfg.bash_env_allow),
        .web_on = web_on,
        .web_read_only = web_read_only,
        .attach_socket = socket,
        .attach_socket_present = socket_present,
    };
}

fn stringArray(alloc: std.mem.Allocator, items: []const []const u8) !std.json.Array {
    var arr = std.json.Array.init(alloc);
    for (items) |item| try arr.append(.{ .string = item });
    return arr;
}

/// The JSON shape is versioned by "schema" and documented in
/// docs/capabilities.md. It never includes a token or an env value.
pub fn writeJson(alloc: std.mem.Allocator, s: Summary, w: *std.Io.Writer) !void {
    var om: std.json.ObjectMap = .{};
    try om.put(alloc, "schema", .{ .integer = schema_version });
    try om.put(alloc, "session", .{ .string = s.session });
    try om.put(alloc, "workdir", .{ .string = s.workdir });
    try om.put(alloc, "provider", .{ .string = s.provider });
    try om.put(alloc, "model", .{ .string = s.model });
    try om.put(alloc, "tool", .{ .string = s.tool });
    try om.put(alloc, "sandbox", .{ .string = s.sandbox });
    try om.put(alloc, "sandbox_network", .{ .bool = s.sandbox_network });
    try om.put(alloc, "sandbox_helper", .{ .string = s.sandbox_helper });
    try om.put(alloc, "sandbox_helper_found", .{ .bool = s.sandbox_helper_found });
    try om.put(alloc, "confirmation", .{ .string = s.confirmation });
    try om.put(alloc, "authority", .{ .string = s.authority });
    try om.put(alloc, "tool_profile", .{ .string = s.tool_profile });
    try om.put(alloc, "tool_profile_resolved", .{ .string = s.resolved_profile });

    var lim: std.json.ObjectMap = .{};
    try lim.put(alloc, "max_turns", .{ .integer = s.limits.max_turns });
    try lim.put(alloc, "max_cost_usd", .{ .float = s.limits.max_cost_usd });
    try lim.put(alloc, "bash_timeout_s", .{ .integer = s.limits.bash_timeout_s });
    try lim.put(alloc, "tool_output_max_chars", .{ .integer = @intCast(s.limits.tool_output_max_chars) });
    try lim.put(alloc, "repeat_guard", .{ .integer = s.limits.repeat_guard });
    try lim.put(alloc, "request_max_retries", .{ .integer = s.limits.request_max_retries });
    try lim.put(alloc, "queue_timeout_s", .{ .integer = s.limits.queue_timeout_s });
    try lim.put(alloc, "context_window", .{ .integer = @intCast(s.limits.context_window) });
    try lim.put(alloc, "compact_after_turns", .{ .integer = s.limits.compact_after_turns });
    try lim.put(alloc, "compact_over_tokens", .{ .integer = @intCast(s.limits.compact_over_tokens) });
    try lim.put(alloc, "compact_at_window_fraction", .{ .float = s.limits.compact_at_window_fraction });
    try om.put(alloc, "limits", .{ .object = lim });

    try om.put(alloc, "bash_env_allow", .{ .array = try stringArray(alloc, s.bash_env_allow) });
    var suffixes = std.json.Array.init(alloc);
    for (config.secret_env_suffixes) |suffix| try suffixes.append(.{ .string = suffix });
    try om.put(alloc, "bash_env_stripped_suffixes", .{ .array = suffixes });
    try om.put(alloc, "bash_env_stripped", .{ .array = try stringArray(alloc, s.bash_env_stripped) });

    var web: std.json.ObjectMap = .{};
    try web.put(alloc, "channel", .{ .string = if (s.web_on) "on" else "off" });
    try web.put(alloc, "read_only", .{ .bool = s.web_read_only });
    try om.put(alloc, "web", .{ .object = web });

    var att: std.json.ObjectMap = .{};
    try att.put(alloc, "socket", .{ .string = s.attach_socket });
    try att.put(alloc, "present", .{ .bool = s.attach_socket_present });
    try om.put(alloc, "attach", .{ .object = att });
    try om.put(alloc, "doc", .{ .string = "docs/capabilities.md" });

    try std.json.Stringify.value(std.json.Value{ .object = om }, .{ .whitespace = .indent_2 }, w);
    try w.writeAll("\n");
}

fn writeList(w: *std.Io.Writer, items: []const []const u8, empty: []const u8) !void {
    if (items.len == 0) {
        try w.writeAll(empty);
        return;
    }
    for (items, 0..) |item, i| {
        if (i > 0) try w.writeAll(", ");
        try w.writeAll(item);
    }
}

/// The human-readable form of the same summary.
pub fn writeText(s: Summary, w: *std.Io.Writer) !void {
    try w.print("capability summary for session \"{s}\"\n", .{s.session});
    try w.print("  workdir: {s}\n", .{s.workdir});
    try w.print("  model: {s} (provider {s})\n", .{ s.model, s.provider });
    try w.print("  tool: {s} (bash -lc); sandbox: {s}; confirmation: {s}; authority: {s}\n", .{ s.tool, s.sandbox, s.confirmation, s.authority });
    if (!std.mem.eql(u8, s.sandbox, "none")) {
        try w.print("  sandbox network: {s}; helper: {s} ({s})\n", .{
            if (s.sandbox_network) "on" else "off",
            s.sandbox_helper,
            if (s.sandbox_helper_found) "found" else "not found",
        });
    }
    try w.print("  tool profile: {s} -> {s}\n", .{ s.tool_profile, s.resolved_profile });
    try w.print("  limits: max_turns {d}, max_cost_usd ${d:.2}", .{ s.limits.max_turns, s.limits.max_cost_usd });
    if (!(s.limits.max_cost_usd > 0)) try w.writeAll(" (no limit)");
    try w.print(", bash_timeout_s {d}, tool_output_max_chars {d}\n", .{ s.limits.bash_timeout_s, s.limits.tool_output_max_chars });
    try w.print("          repeat_guard {d}, request_max_retries {d}, queue_timeout_s {d}", .{ s.limits.repeat_guard, s.limits.request_max_retries, s.limits.queue_timeout_s });
    try w.print("\n          context_window {d}, compact_after_turns {d}, compact_over_tokens {d}, compact_at_window_fraction {d}\n", .{ s.limits.context_window, s.limits.compact_after_turns, s.limits.compact_over_tokens, s.limits.compact_at_window_fraction });
    try w.writeAll("  bash env: allow: ");
    try writeList(w, s.bash_env_allow, "(none)");
    try w.writeAll("\n            stripped suffixes: ");
    try writeList(w, &config.secret_env_suffixes, "(none)");
    try w.writeAll("\n            stripped from this process: ");
    try writeList(w, s.bash_env_stripped, "(none)");
    try w.writeAll("\n");
    if (s.web_on) {
        try w.writeAll("  web: on");
        if (s.web_read_only) try w.writeAll(" (read-only)");
        try w.writeAll("\n");
    } else {
        try w.writeAll("  web: off\n");
    }
    try w.print("  attach socket: {s} ({s})\n", .{ s.attach_socket, if (s.attach_socket_present) "present" else "not present" });
    try w.writeAll("  docs: docs/capabilities.md\n");
}

pub const Options = struct { session: []const u8 = "default", json: bool = false };

/// `zaif capabilities [--session NAME] [--json]`: print the session's effective
/// capability summary. It reads the shared and session config the way a run
/// would (without taking the session lock) and never prints a token.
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
    const summary = try build(a, io, opts.session, cfg);

    var aw: std.Io.Writer.Allocating = .init(a);
    if (opts.json) {
        try writeJson(a, summary, &aw.writer);
    } else {
        try writeText(summary, &aw.writer);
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

const TestEnv = struct {
    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
    extern "c" fn unsetenv(name: [*:0]const u8) c_int;
};

test "the capability summary names the workdir, limits and no sandbox" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    _ = TestEnv.setenv("ZAIF_AI_DIR", "/nonexistent/zaif-capabilities-test-ai", 1);
    defer _ = TestEnv.unsetenv("ZAIF_AI_DIR");
    _ = TestEnv.setenv("ZAIF_CACHE_DIR", "/nonexistent/zaif-capabilities-test-cache", 1);
    defer _ = TestEnv.unsetenv("ZAIF_CACHE_DIR");

    const cfg: config.Config = .{
        .workdir = "/tmp/zaif-capabilities-work",
        .model = "deepseek-chat",
        .provider = "openai-chat",
        .max_turns = 7,
        .max_cost_usd = 1.5,
        .bash_timeout_s = 33,
        .tool_output_max_chars = 1234,
        .repeat_guard = 2,
        .request_max_retries = 1,
        .queue_timeout_s = 42,
        .context_window = 7777,
        .compact_after_turns = 4,
        .compact_over_tokens = 9999,
        .compact_at_window_fraction = 0.8,
    };
    const s = try build(a, io, "cap-test", cfg);
    try std.testing.expectEqualStrings("cap-test", s.session);
    try std.testing.expectEqualStrings("/tmp/zaif-capabilities-work", s.workdir);
    try std.testing.expectEqualStrings("deepseek-chat", s.model);
    try std.testing.expectEqualStrings("openai-chat", s.provider);
    try std.testing.expectEqualStrings("bash", s.tool);
    try std.testing.expectEqualStrings("none", s.sandbox);
    try std.testing.expectEqualStrings("none", s.confirmation);
    try std.testing.expectEqualStrings("invoking user", s.authority);
    try std.testing.expectEqualStrings("minimal", s.resolved_profile);
    try std.testing.expectEqual(@as(u32, 7), s.limits.max_turns);
    try std.testing.expectApproxEqAbs(@as(f64, 1.5), s.limits.max_cost_usd, 1e-9);
    try std.testing.expectEqual(@as(u32, 33), s.limits.bash_timeout_s);
    try std.testing.expectEqual(@as(usize, 1234), s.limits.tool_output_max_chars);
    try std.testing.expectEqual(@as(u32, 2), s.limits.repeat_guard);
    try std.testing.expectEqual(@as(u32, 1), s.limits.request_max_retries);
    try std.testing.expectEqual(@as(u32, 42), s.limits.queue_timeout_s);
    try std.testing.expectEqual(@as(usize, 7777), s.limits.context_window);
    try std.testing.expectEqual(@as(u32, 4), s.limits.compact_after_turns);
    try std.testing.expectEqual(@as(usize, 9999), s.limits.compact_over_tokens);
    try std.testing.expectApproxEqAbs(@as(f64, 0.8), s.limits.compact_at_window_fraction, 1e-9);
    try std.testing.expect(!s.web_on);
    try std.testing.expect(!s.web_read_only);
    try std.testing.expect(!s.attach_socket_present);
    try std.testing.expect(std.mem.endsWith(u8, s.attach_socket, "attach.sock"));

    var aw: std.Io.Writer.Allocating = .init(a);
    try writeJson(a, s, &aw.writer);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, aw.written(), .{});
    const obj = parsed.object;
    try std.testing.expectEqualStrings("none", obj.get("sandbox").?.string);
    try std.testing.expectEqualStrings("/tmp/zaif-capabilities-work", obj.get("workdir").?.string);
    try std.testing.expectEqual(@as(i64, 7), obj.get("limits").?.object.get("max_turns").?.integer);
    try std.testing.expectEqualStrings("off", obj.get("web").?.object.get("channel").?.string);
    try std.testing.expect(!obj.get("attach").?.object.get("present").?.bool);

    var tw: std.Io.Writer.Allocating = .init(a);
    try writeText(s, &tw.writer);
    try std.testing.expect(std.mem.indexOf(u8, tw.written(), "sandbox: none") != null);
    try std.testing.expect(std.mem.indexOf(u8, tw.written(), "max_turns 7") != null);
    try std.testing.expect(std.mem.indexOf(u8, tw.written(), "workdir: /tmp/zaif-capabilities-work") != null);
}

test "stripped environment names are secret-looking and respect bash_env_allow" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = [_][]const u8{ "OPENAI_API_KEY", "GH_TOKEN", "aws_secret_access_key", "PATH", "HOME", "MY_TOKEN" };
    const allow = [_][]const u8{"GH_TOKEN"};
    const stripped = try strippedNames(a, &names, &allow);
    try std.testing.expectEqual(@as(usize, 3), stripped.len);
    try std.testing.expectEqualStrings("MY_TOKEN", stripped[0]);
    try std.testing.expectEqualStrings("OPENAI_API_KEY", stripped[1]);
    try std.testing.expectEqualStrings("aws_secret_access_key", stripped[2]);
    try std.testing.expect(config.isSecretEnvName("lowercase_password"));
    try std.testing.expect(!config.isSecretEnvName("PATH"));
}

test "the capability summary reports the configured sandbox, network and helper" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    _ = TestEnv.setenv("ZAIF_AI_DIR", "/nonexistent/zaif-capabilities-test-ai", 1);
    defer _ = TestEnv.unsetenv("ZAIF_AI_DIR");
    _ = TestEnv.setenv("ZAIF_CACHE_DIR", "/nonexistent/zaif-capabilities-test-cache", 1);
    defer _ = TestEnv.unsetenv("ZAIF_CACHE_DIR");

    const s = try build(a, io, "cap-sandbox", .{
        .workdir = "/tmp/zaif-capabilities-work",
        .sandbox = "workspace",
        .sandbox_network = true,
    });
    try std.testing.expectEqualStrings("workspace", s.sandbox);
    try std.testing.expect(s.sandbox_network);
    try std.testing.expectEqualStrings(sandbox.helperName(), s.sandbox_helper);
    const helper_path = bash_tool.resolveExecutable(a, io, sandbox.helperName(), null) catch null;
    try std.testing.expectEqual(helper_path != null, s.sandbox_helper_found);

    var aw: std.Io.Writer.Allocating = .init(a);
    try writeJson(a, s, &aw.writer);
    const doc = try std.json.parseFromSliceLeaky(std.json.Value, a, aw.written(), .{});
    try std.testing.expectEqualStrings("workspace", doc.object.get("sandbox").?.string);
    try std.testing.expect(doc.object.get("sandbox_network").?.bool);
    try std.testing.expectEqualStrings(sandbox.helperName(), doc.object.get("sandbox_helper").?.string);

    var tw: std.Io.Writer.Allocating = .init(a);
    try writeText(s, &tw.writer);
    try std.testing.expect(std.mem.indexOf(u8, tw.written(), "sandbox: workspace") != null);
    try std.testing.expect(std.mem.indexOf(u8, tw.written(), "sandbox network: on") != null);
}

test "the summary reports a web channel, read-only and an attach socket without the token" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const ai = try std.fmt.allocPrint(a, "{s}/ai", .{root});
    const cache = try std.fmt.allocPrint(a, "{s}/cache", .{root});
    const ai_z = try a.dupeSentinel(u8, ai, 0);
    const cache_z = try a.dupeSentinel(u8, cache, 0);
    _ = TestEnv.setenv("ZAIF_AI_DIR", ai_z.ptr, 1);
    defer _ = TestEnv.unsetenv("ZAIF_AI_DIR");
    _ = TestEnv.setenv("ZAIF_CACHE_DIR", cache_z.ptr, 1);
    defer _ = TestEnv.unsetenv("ZAIF_CACHE_DIR");

    const token_hex = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const token_dir = try std.fmt.allocPrint(a, "{s}/web/tokens", .{cache});
    try Io.Dir.cwd().createDirPath(io, token_dir);
    const token_path = try std.fmt.allocPrint(a, "{s}/cap-web.json", .{token_dir});
    const token_text = try std.fmt.allocPrint(a, "{{\"token\":\"{s}\",\"created_at\":1,\"read_only\":true}}", .{token_hex});
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = token_path, .data = token_text });

    const session_dir = try std.fmt.allocPrint(a, "{s}/cap-web", .{ai});
    try Io.Dir.cwd().createDirPath(io, session_dir);
    const socket_path = try std.fmt.allocPrint(a, "{s}/attach.sock", .{session_dir});
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = socket_path, .data = "" });

    const s = try build(a, io, "cap-web", .{ .workdir = "/tmp/zaif-capabilities-web" });
    try std.testing.expect(s.web_on);
    try std.testing.expect(s.web_read_only);
    try std.testing.expect(s.attach_socket_present);
    try std.testing.expectEqualStrings(socket_path, s.attach_socket);

    var aw: std.Io.Writer.Allocating = .init(a);
    try writeJson(a, s, &aw.writer);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), token_hex) == null);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "\"read_only\": true") != null);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "\"channel\": \"on\"") != null);
}
