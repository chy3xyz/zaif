//! Session state on disk: the path layout, meta.json, and the immutable
//! transcript file. Nothing here talks to a model.

const std = @import("std");
const Io = std.Io;
const config = @import("config.zig");
const getStr = config.getStr;
const getInt = config.getInt;

/// The on-disk session format. `transcript.json` and `state/meta.json` both
/// carry this integer as "version"; readers accept older files (a missing
/// transcript version, or the 0.1-era meta string "0.1") and refuse a newer
/// one. The contract is docs/session-format.md.
pub const format_version: u32 = 1;

/// The version string the 0.1 series wrote into meta.json. Migration
/// normalises it to format_version; loading still accepts it.
pub const legacy_version = "0.1";

/// How the "version" field of a session JSON document reads.
pub const VersionClass = enum { missing, older, current, future, invalid };

pub fn classifyVersion(obj: std.json.ObjectMap) VersionClass {
    const v = obj.get("version") orelse return .missing;
    switch (v) {
        .integer => |n| {
            if (n == @as(i64, format_version)) return .current;
            if (n > @as(i64, format_version)) return .future;
            if (n >= 0) return .older;
            return .invalid;
        },
        .string => |s| {
            // 0.1-era meta files wrote the string "0.1"; a stringified "1"
            // is tolerated as another older spelling and normalised by
            // migration to the integer form writers now produce.
            if (std.mem.eql(u8, s, legacy_version) or std.mem.eql(u8, s, "1")) return .older;
            return .invalid;
        },
        else => return .invalid,
    }
}

// ---------------------------------------------------------------- meta

pub const Meta = struct {
    turn: u32 = 0,
    tool_calls: u32 = 0,
    bash_calls: u32 = 0,
    input_tokens: u64 = 0,
    cached_tokens: u64 = 0,
    output_tokens: u64 = 0,
    cost_usd: f64 = 0,
    cost_known: bool = true,
    /// Unix ms when the session started.
    t0: i64 = 0,
    last_context_tokens: i64 = 0,
    transcript_edits: u32 = 0,
    transcript_edit_pending: bool = false,
    transcript_sha: []const u8 = "",
    saved_len: usize = 0,
    model: []const u8 = "",
};

pub fn saveMeta(alloc: std.mem.Allocator, io: Io, path: []const u8, m: Meta) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var om: std.json.ObjectMap = .{};
    try om.put(a, "version", .{ .integer = format_version });
    try om.put(a, "turn", .{ .integer = m.turn });
    try om.put(a, "tool_calls", .{ .integer = m.tool_calls });
    try om.put(a, "bash_calls", .{ .integer = m.bash_calls });
    try om.put(a, "input_tokens", .{ .integer = @intCast(m.input_tokens) });
    try om.put(a, "cached_tokens", .{ .integer = @intCast(m.cached_tokens) });
    try om.put(a, "output_tokens", .{ .integer = @intCast(m.output_tokens) });
    try om.put(a, "cost_usd", .{ .float = m.cost_usd });
    try om.put(a, "cost_known", .{ .bool = m.cost_known });
    try om.put(a, "t0", .{ .integer = m.t0 });
    try om.put(a, "last_context_tokens", .{ .integer = m.last_context_tokens });
    try om.put(a, "transcript_edits", .{ .integer = m.transcript_edits });
    try om.put(a, "transcript_edit_pending", .{ .bool = m.transcript_edit_pending });
    try om.put(a, "transcript_sha", .{ .string = m.transcript_sha });
    try om.put(a, "saved_len", .{ .integer = @intCast(m.saved_len) });
    try om.put(a, "model", .{ .string = m.model });
    var aw: std.Io.Writer.Allocating = .init(a);
    try std.json.Stringify.value(std.json.Value{ .object = om }, .{ .whitespace = .indent_1 }, &aw.writer);
    try aw.writer.writeAll("\n");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = aw.written(), .flags = .{ .permissions = config.file_permissions } });
}

pub fn loadMeta(alloc: std.mem.Allocator, io: Io, path: []const u8) !Meta {
    var m: Meta = .{};
    const raw = Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1 << 20)) catch return m;
    defer alloc.free(raw);
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, alloc, raw, .{}) catch return m;
    if (parsed != .object) return m;
    const obj = parsed.object;
    // A newer format may have changed the meaning of these fields: do not
    // hand it to callers that will rewrite it with this build's shape.
    if (classifyVersion(obj) == .future) return error.UnsupportedSessionFormat;
    if (getInt(obj, "turn")) |n| m.turn = @intCast(@max(0, n));
    if (getInt(obj, "tool_calls")) |n| m.tool_calls = @intCast(@max(0, n));
    if (getInt(obj, "bash_calls")) |n| m.bash_calls = @intCast(@max(0, n));
    if (getInt(obj, "input_tokens")) |n| m.input_tokens = @intCast(@max(0, n));
    if (getInt(obj, "cached_tokens")) |n| m.cached_tokens = @intCast(@max(0, n));
    if (getInt(obj, "output_tokens")) |n| m.output_tokens = @intCast(@max(0, n));
    if (getInt(obj, "t0")) |n| m.t0 = n;
    if (getInt(obj, "last_context_tokens")) |n| m.last_context_tokens = n;
    if (getInt(obj, "transcript_edits")) |n| m.transcript_edits = @intCast(@max(0, n));
    if (getInt(obj, "saved_len")) |n| m.saved_len = @intCast(@max(0, n));
    if (obj.get("cost_usd")) |v| {
        if (v == .float) m.cost_usd = v.float;
        if (v == .integer) m.cost_usd = @floatFromInt(v.integer);
    }
    if (obj.get("cost_known")) |v| {
        if (v == .bool) m.cost_known = v.bool;
    }
    if (obj.get("transcript_edit_pending")) |v| {
        if (v == .bool) m.transcript_edit_pending = v.bool;
    }
    if (getStr(obj, "transcript_sha")) |s| m.transcript_sha = try alloc.dupe(u8, s);
    if (getStr(obj, "model")) |s| m.model = try alloc.dupe(u8, s);
    return m;
}

// ---------------------------------------------------------------- session

pub const Paths = struct {
    base: []const u8,
    dir: []const u8,
    transcript: []const u8,
    config: []const u8,
    meta: []const u8,
    last_good: []const u8,
    lock: []const u8,
    log_dir: []const u8,
    result: []const u8,
};

pub fn resolveBase(alloc: std.mem.Allocator) ![]const u8 {
    if (std.c.getenv("ZAIF_AI_DIR")) |d| {
        const s = std.mem.span(d);
        if (s.len > 0) return try alloc.dupe(u8, s);
    }
    if (defaultCacheDir(alloc)) |cache| {
        defer alloc.free(cache);
        return try std.fmt.allocPrint(alloc, "{s}/ai", .{cache});
    }
    return try std.fmt.allocPrint(alloc, "{s}/ai", .{".zaif"});
}

/// Session names become a directory name under the AI root, so a separator or
/// a parent reference would put the transcript outside it: --session ../x
/// must not write into the AI directory's parent.
pub fn validSessionName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    if (name[0] == '.') return false;
    for (name) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '.', '_', '-' => {},
        else => return false,
    };
    return true;
}

pub fn resolvePaths(alloc: std.mem.Allocator, name: []const u8) !Paths {
    if (!validSessionName(name)) return error.InvalidSessionName;
    const base = try resolveBase(alloc);
    const dir = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ base, name });
    const transcript = try std.fmt.allocPrint(alloc, "{s}/transcript.json", .{dir});
    const config_path = try std.fmt.allocPrint(alloc, "{s}/config.json", .{dir});
    const state = try std.fmt.allocPrint(alloc, "{s}/state", .{dir});
    const meta = try std.fmt.allocPrint(alloc, "{s}/meta.json", .{state});
    const last_good = try std.fmt.allocPrint(alloc, "{s}/transcript.last_good.json", .{state});
    const lock = try std.fmt.allocPrint(alloc, "{s}/session.lock", .{state});
    const log_dir = try std.fmt.allocPrint(alloc, "{s}/log", .{dir});
    const result = try std.fmt.allocPrint(alloc, "{s}/result.md", .{log_dir});
    return .{ .base = base, .dir = dir, .transcript = transcript, .config = config_path, .meta = meta, .last_good = last_good, .lock = lock, .log_dir = log_dir, .result = result };
}

pub fn listSessions(alloc: std.mem.Allocator, io: Io) ![]const []const u8 {
    const base = try resolveBase(alloc);
    defer alloc.free(base);
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    var d = Io.Dir.cwd().openDir(io, base, .{ .iterate = true }) catch return out.toOwnedSlice(alloc);
    defer d.close(io);
    var it = d.iterate();
    while (try it.next(io)) |e| {
        if (e.kind == .directory) try out.append(alloc, try alloc.dupe(u8, e.name));
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    return try out.toOwnedSlice(alloc);
}

/// One row of `zaif --list`: the session name plus what the last run left in
/// meta.json, so the listing says which session is which.
pub const SessionInfo = struct {
    name: []const u8,
    model: []const u8 = "",
    turns: u32 = 0,
    input_tokens: u64 = 0,
    cached_tokens: u64 = 0,
    output_tokens: u64 = 0,
    cost_usd: f64 = 0,
    cost_known: bool = true,
};

pub fn listSessionInfos(alloc: std.mem.Allocator, io: Io) ![]SessionInfo {
    const names = try listSessions(alloc, io);
    var out: std.ArrayListUnmanaged(SessionInfo) = .empty;
    for (names) |name| {
        // A stray directory in the AI root must not break the whole listing.
        if (!validSessionName(name)) continue;
        const paths = try resolvePaths(alloc, name);
        // A session written by a newer zaif is still listed by name; its
        // fields are left out rather than failing the whole listing.
        const meta = loadMeta(alloc, io, paths.meta) catch |err| switch (err) {
            error.UnsupportedSessionFormat => Meta{},
            else => return err,
        };
        try out.append(alloc, .{
            .name = name,
            .model = meta.model,
            .turns = meta.turn,
            .input_tokens = meta.input_tokens,
            .cached_tokens = meta.cached_tokens,
            .output_tokens = meta.output_tokens,
            .cost_usd = meta.cost_usd,
            .cost_known = meta.cost_known,
        });
    }
    return try out.toOwnedSlice(alloc);
}

/// What the whole AI directory has spent, summed over its sessions.
pub const Totals = struct {
    sessions: usize = 0,
    turns: u64 = 0,
    input_tokens: u64 = 0,
    cached_tokens: u64 = 0,
    output_tokens: u64 = 0,
    cost_usd: f64 = 0,
    /// Sessions whose model the price table knew; the rest report no cost.
    cost_known: usize = 0,
};

pub fn totals(infos: []const SessionInfo) Totals {
    var t: Totals = .{};
    for (infos) |s| {
        t.sessions += 1;
        t.turns += s.turns;
        t.input_tokens += s.input_tokens;
        t.cached_tokens += s.cached_tokens;
        t.output_tokens += s.output_tokens;
        if (s.cost_known) {
            t.cost_usd += s.cost_usd;
            t.cost_known += 1;
        }
    }
    return t;
}

/// One row of the stats table: the sessions that last ran the same model.
pub const ModelTotal = struct {
    model: []const u8 = "",
    sessions: usize = 0,
    turns: u64 = 0,
    input_tokens: u64 = 0,
    cached_tokens: u64 = 0,
    output_tokens: u64 = 0,
    cost_usd: f64 = 0,
    cost_known: usize = 0,
};

/// Sessions nobody has run yet have no model; they are grouped under one
/// placeholder row instead of vanishing from the table.
pub const model_unset = "(unset)";

/// Group the listing by model, most expensive first.
pub fn byModel(alloc: std.mem.Allocator, infos: []const SessionInfo) ![]ModelTotal {
    var list: std.ArrayListUnmanaged(ModelTotal) = .empty;
    errdefer {
        for (list.items) |row| alloc.free(row.model);
        list.deinit(alloc);
    }
    for (infos) |s| {
        const label = if (s.model.len > 0) s.model else model_unset;
        var idx: ?usize = null;
        for (list.items, 0..) |row, i| {
            if (std.mem.eql(u8, row.model, label)) {
                idx = i;
                break;
            }
        }
        if (idx == null) {
            try list.append(alloc, .{ .model = try alloc.dupe(u8, label) });
            idx = list.items.len - 1;
        }
        const row = &list.items[idx.?];
        row.sessions += 1;
        row.turns += s.turns;
        row.input_tokens += s.input_tokens;
        row.cached_tokens += s.cached_tokens;
        row.output_tokens += s.output_tokens;
        if (s.cost_known) {
            row.cost_usd += s.cost_usd;
            row.cost_known += 1;
        }
    }
    std.mem.sort(ModelTotal, list.items, {}, struct {
        fn lt(_: void, x: ModelTotal, y: ModelTotal) bool {
            if (x.cost_usd != y.cost_usd) return x.cost_usd > y.cost_usd;
            return std.mem.lessThan(u8, x.model, y.model);
        }
    }.lt);
    return try list.toOwnedSlice(alloc);
}
/// Delete a whole session directory (transcript, meta, logs). A session whose
/// lock is held by a running agent is refused: the run would keep writing into
/// a directory that no longer exists.
pub fn removeSession(alloc: std.mem.Allocator, io: Io, name: []const u8) !bool {
    const paths = try resolvePaths(alloc, name);
    var dir = Io.Dir.cwd().openDir(io, paths.dir, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => return err,
    };
    dir.close(io);

    // Without a lock file there is no way to tell whether an agent is writing
    // into this directory, so refuse instead of deleting underneath it (the
    // older code skipped the lock and deleted anyway).
    const lock_file = Io.Dir.cwd().createFile(io, paths.lock, .{ .read = true }) catch return error.SessionBusy;
    defer lock_file.close(io);
    const locked = lock_file.tryLock(io, .exclusive) catch false;
    if (!locked) return error.SessionBusy;
    defer lock_file.unlock(io);
    try Io.Dir.cwd().deleteTree(io, paths.dir);
    return true;
}

fn defaultCacheDir(alloc: std.mem.Allocator) ?[]const u8 {
    if (std.c.getenv("ZAIF_CACHE_DIR")) |dir| {
        const s = std.mem.span(dir);
        if (s.len > 0) return alloc.dupe(u8, s) catch null;
    }
    if (std.c.getenv("XDG_CACHE_HOME")) |xdg| {
        const s = std.mem.span(xdg);
        if (s.len > 0) return std.fmt.allocPrint(alloc, "{s}/zaif", .{s}) catch null;
    }
    if (std.c.getenv("HOME")) |h| {
        const s = std.mem.span(h);
        if (s.len > 0) return std.fmt.allocPrint(alloc, "{s}/.cache/zaif", .{s}) catch null;
    }
    return null;
}

test "session names stay inside the AI directory" {
    try std.testing.expect(validSessionName("default"));
    try std.testing.expect(validSessionName("fix-tests_2"));
    try std.testing.expect(validSessionName("a.b"));
    try std.testing.expect(!validSessionName(""));
    try std.testing.expect(!validSessionName("../escape"));
    try std.testing.expect(!validSessionName("a/b"));
    try std.testing.expect(!validSessionName(".hidden"));
    try std.testing.expect(!validSessionName("with space"));
    var too_long: [65]u8 = undefined;
    @memset(&too_long, 'x');
    try std.testing.expect(!validSessionName(&too_long));
    try std.testing.expectError(error.InvalidSessionName, resolvePaths(std.testing.allocator, "../escape"));
}

fn fakeInfo(model: []const u8, turns: u32, in: u64, cached: u64, out: u64, cost: f64, known: bool) SessionInfo {
    return .{ .name = "s", .model = model, .turns = turns, .input_tokens = in, .cached_tokens = cached, .output_tokens = out, .cost_usd = cost, .cost_known = known };
}

test "the totals add up what the sessions spent" {
    const infos = [_]SessionInfo{
        fakeInfo("deepseek-chat", 10, 1000, 400, 100, 0.25, true),
        fakeInfo("deepseek-chat", 2, 500, 0, 50, 0.05, true),
        fakeInfo("local-model", 1, 100, 0, 10, 0, false),
    };
    const t = totals(&infos);
    try std.testing.expectEqual(@as(usize, 3), t.sessions);
    try std.testing.expectEqual(@as(u64, 13), t.turns);
    try std.testing.expectEqual(@as(u64, 1600), t.input_tokens);
    try std.testing.expectEqual(@as(u64, 400), t.cached_tokens);
    try std.testing.expectEqual(@as(u64, 160), t.output_tokens);
    try std.testing.expectEqual(@as(usize, 2), t.cost_known);
    try std.testing.expectApproxEqAbs(@as(f64, 0.30), t.cost_usd, 0.0001);
}

test "the model table groups sessions and sorts by spend" {
    const alloc = std.testing.allocator;
    const infos = [_]SessionInfo{
        fakeInfo("deepseek-chat", 10, 1000, 400, 100, 0.25, true),
        fakeInfo("claude-sonnet", 2, 500, 0, 50, 0.90, true),
        fakeInfo("deepseek-chat", 3, 200, 0, 20, 0.10, true),
        fakeInfo("", 0, 0, 0, 0, 0, true),
    };
    const rows = try byModel(alloc, &infos);
    defer {
        for (rows) |r| alloc.free(r.model);
        alloc.free(rows);
    }
    try std.testing.expectEqual(@as(usize, 3), rows.len);
    try std.testing.expectEqualStrings("claude-sonnet", rows[0].model);
    try std.testing.expectApproxEqAbs(@as(f64, 0.90), rows[0].cost_usd, 0.0001);
    try std.testing.expectEqualStrings("deepseek-chat", rows[1].model);
    try std.testing.expectEqual(@as(usize, 2), rows[1].sessions);
    try std.testing.expectEqual(@as(u64, 13), rows[1].turns);
    try std.testing.expectEqual(@as(u64, 1200), rows[1].input_tokens);
    try std.testing.expectEqualStrings(model_unset, rows[2].model);
}

test "session format versions classify older, current and future" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { json: []const u8, want: VersionClass }{
        .{ .json = "{}", .want = .missing },
        .{ .json = "{\"version\":\"0.1\"}", .want = .older },
        .{ .json = "{\"version\":0}", .want = .older },
        .{ .json = "{\"version\":1}", .want = .current },
        .{ .json = "{\"version\":\"1\"}", .want = .older },
        .{ .json = "{\"version\":2}", .want = .future },
        .{ .json = "{\"version\":\"later\"}", .want = .invalid },
        .{ .json = "{\"version\":null}", .want = .invalid },
    };
    for (cases) |c| {
        const v = try std.json.parseFromSliceLeaky(std.json.Value, a, c.json, .{});
        try std.testing.expectEqual(c.want, classifyVersion(v.object));
    }
}
