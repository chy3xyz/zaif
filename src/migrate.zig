//! Session format migration: `zaif migrate [--session NAME] [--dry-run] [--check]`.
//!
//! Version 1 is the first explicit on-disk session format. 0.1-era sessions
//! have no `version` in transcript.json and the string "0.1" in
//! state/meta.json. Migration adds the integer version, keeps every other
//! field, updates the transcript sha in meta after the transcript changes,
//! and writes a backup before replacing a file through a temporary name.
//! Loading never needs migration: readers accept both older spellings. A
//! document from a newer format is refused, not downgraded.

const std = @import("std");
const Io = std.Io;
const config = @import("config.zig");
const session = @import("session.zig");

/// One document upgrade: `text` is null when the document is already
/// current; `from` labels the old version field for the report.
pub const Upgrade = struct {
    text: ?[]const u8 = null,
    from: []const u8 = "",
    changed: bool = false,
};

fn versionLabel(alloc: std.mem.Allocator, obj: std.json.ObjectMap) ![]const u8 {
    const v = obj.get("version") orelse return "missing";
    return switch (v) {
        .integer => |n| try std.fmt.allocPrint(alloc, "{d}", .{n}),
        .string => |s| try std.fmt.allocPrint(alloc, "\"{s}\"", .{s}),
        .float => |f| try std.fmt.allocPrint(alloc, "{d}", .{f}),
        .null => "null",
        else => "?",
    };
}

fn stringifyObject(alloc: std.mem.Allocator, value: std.json.Value) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    try std.json.Stringify.value(value, .{ .whitespace = .indent_1 }, &aw.writer);
    try aw.writer.writeAll("\n");
    return try aw.toOwnedSlice();
}

fn upgradeDocument(alloc: std.mem.Allocator, raw: []const u8, want_items: bool) !Upgrade {
    const root = std.json.parseFromSliceLeaky(std.json.Value, alloc, raw, .{}) catch return error.BadSessionDocument;
    if (root != .object) return error.BadSessionDocument;
    const from = try versionLabel(alloc, root.object);
    switch (session.classifyVersion(root.object)) {
        .future => return error.UnsupportedSessionFormat,
        .invalid => return error.BadSessionDocument,
        .current => {
            if (want_items) {
                const items = root.object.get("items") orelse return error.BadSessionDocument;
                if (items != .array) return error.BadSessionDocument;
            }
            return .{ .from = from };
        },
        .missing, .older => {},
    }
    if (want_items) {
        const items = root.object.get("items") orelse return error.BadSessionDocument;
        if (items != .array) return error.BadSessionDocument;
    }
    // Put the version first and carry every other field over unchanged, so
    // additive fields a future migration might rely on are not lost.
    var out: std.json.ObjectMap = .{};
    try out.put(alloc, "version", .{ .integer = @intCast(session.format_version) });
    var it = root.object.iterator();
    while (it.next()) |entry| {
        if (std.mem.eql(u8, entry.key_ptr.*, "version")) continue;
        try out.put(alloc, entry.key_ptr.*, entry.value_ptr.*);
    }
    return .{ .text = try stringifyObject(alloc, .{ .object = out }), .from = from, .changed = true };
}

/// Upgrade a transcript document. Errors: BadSessionDocument (not a
/// transcript) and UnsupportedSessionFormat (version newer than this build).
pub fn upgradeTranscript(alloc: std.mem.Allocator, raw: []const u8) !Upgrade {
    return upgradeDocument(alloc, raw, true);
}

/// Upgrade a state/meta.json document: 0.1's string version becomes the
/// integer 1, and a missing version is added. Missing fields stay missing.
pub fn upgradeMeta(alloc: std.mem.Allocator, raw: []const u8) !Upgrade {
    return upgradeDocument(alloc, raw, false);
}

pub const FileState = enum { unchanged, migrated, would_migrate, future, invalid };

pub const FileReport = struct {
    /// Path relative to the session directory, e.g. "transcript.json".
    label: []const u8,
    state: FileState,
    /// The version field as it read before the upgrade.
    from: []const u8 = "",
    /// Backup path relative to the session directory (when one was written).
    backup: ?[]const u8 = null,
};

pub const SessionReport = struct {
    files: []const FileReport = &.{},
    busy: bool = false,
};

fn sha256Hex(alloc: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return try alloc.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
}

fn nowMs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divFloor(@as(i64, @intCast(ts.nsec)), std.time.ns_per_ms);
}

fn writeAtomic(alloc: std.mem.Allocator, io: Io, path: []const u8, text: []const u8) !void {
    const tmp = try std.fmt.allocPrint(alloc, "{s}.migrate.tmp", .{path});
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp, .data = text, .flags = .{ .permissions = config.file_permissions } });
    try Io.Dir.renameAbsolute(tmp, path, io);
}

/// Point meta.transcript_sha at the bytes of the transcript migration just
/// rewrote. Without this the next run would think the model edited the file.
/// Returns null when meta has no transcript_sha string to update.
fn setTranscriptSha(alloc: std.mem.Allocator, meta_text: []const u8, sha: []const u8) !?[]const u8 {
    var root = std.json.parseFromSliceLeaky(std.json.Value, alloc, meta_text, .{}) catch return null;
    if (root != .object) return null;
    const cur = root.object.get("transcript_sha") orelse return null;
    if (cur != .string) return null;
    try root.object.put(alloc, "transcript_sha", .{ .string = try alloc.dupe(u8, sha) });
    return try stringifyObject(alloc, root);
}

/// Upgrade one session's files. `paths.dir` must exist. A read-only call
/// (--dry-run / --check) never creates or changes anything: it opens an
/// existing lock read-only and returns the plan.
pub fn migratePaths(alloc: std.mem.Allocator, io: Io, paths: session.Paths, dry_run: bool) !SessionReport {
    var report: SessionReport = .{};
    var files: std.ArrayListUnmanaged(FileReport) = .empty;

    var lock: ?Io.File = null;
    defer if (lock) |f| f.close(io);
    if (dry_run) {
        if (Io.Dir.cwd().openFile(io, paths.lock, .{})) |f| {
            lock = f;
            if (!(f.tryLock(io, .shared) catch false)) {
                report.busy = true;
                return report;
            }
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
    } else {
        const state_dir = try std.fmt.allocPrint(alloc, "{s}/state", .{paths.dir});
        _ = try Io.Dir.cwd().createDirPathStatus(io, state_dir, .fromMode(0o700));
        const f = try Io.Dir.cwd().createFile(io, paths.lock, .{ .read = true });
        lock = f;
        if (!(f.tryLock(io, .exclusive) catch false)) {
            report.busy = true;
            return report;
        }
    }

    const tr_raw: ?[]const u8 = Io.Dir.cwd().readFileAlloc(io, paths.transcript, alloc, .limited(1 << 30)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    const meta_raw: ?[]const u8 = Io.Dir.cwd().readFileAlloc(io, paths.meta, alloc, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };

    var blocked = false;
    var tr_up: ?Upgrade = null;
    if (tr_raw) |raw| {
        if (upgradeTranscript(alloc, raw)) |up| {
            tr_up = up;
        } else |err| switch (err) {
            error.UnsupportedSessionFormat => {
                try files.append(alloc, .{ .label = "transcript.json", .state = .future });
                blocked = true;
            },
            error.BadSessionDocument => {
                try files.append(alloc, .{ .label = "transcript.json", .state = .invalid });
                blocked = true;
            },
            else => return err,
        }
    }
    var meta_up: ?Upgrade = null;
    if (meta_raw) |raw| {
        if (upgradeMeta(alloc, raw)) |up| {
            meta_up = up;
        } else |err| switch (err) {
            error.UnsupportedSessionFormat => {
                try files.append(alloc, .{ .label = "state/meta.json", .state = .future });
                blocked = true;
            },
            error.BadSessionDocument => {
                try files.append(alloc, .{ .label = "state/meta.json", .state = .invalid });
                blocked = true;
            },
            else => return err,
        }
    }
    if (blocked) {
        report.files = try files.toOwnedSlice(alloc);
        return report;
    }

    const tr_changed = if (tr_up) |u| u.changed else false;
    var meta_final: ?[]const u8 = null;
    if (meta_up) |u| {
        if (u.changed) meta_final = u.text;
    }
    var meta_sha_updated = false;
    if (tr_changed) {
        if (meta_raw) |raw| {
            const text = meta_final orelse raw;
            const sha = try sha256Hex(alloc, tr_up.?.text.?);
            if (try setTranscriptSha(alloc, text, sha)) |with_sha| {
                meta_final = with_sha;
                meta_sha_updated = true;
            }
        }
    }

    const stamp = nowMs();
    var tr_backup: ?[]const u8 = null;
    var meta_backup: ?[]const u8 = null;
    if (tr_changed) {
        if (!dry_run) {
            tr_backup = try std.fmt.allocPrint(alloc, "state/pre-migrate-{d}-transcript.bak", .{stamp});
            const full = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ paths.dir, tr_backup.? });
            try Io.Dir.cwd().writeFile(io, .{ .sub_path = full, .data = tr_raw.?, .flags = .{ .permissions = config.file_permissions } });
            try writeAtomic(alloc, io, paths.transcript, tr_up.?.text.?);
        }
    }
    if (meta_final) |text| {
        if (!dry_run) {
            meta_backup = try std.fmt.allocPrint(alloc, "state/pre-migrate-{d}-meta.bak", .{stamp});
            const full = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ paths.dir, meta_backup.? });
            try Io.Dir.cwd().writeFile(io, .{ .sub_path = full, .data = meta_raw.?, .flags = .{ .permissions = config.file_permissions } });
            try writeAtomic(alloc, io, paths.meta, text);
        }
    }

    const change_state: FileState = if (dry_run) .would_migrate else .migrated;
    if (tr_raw != null) {
        if (tr_changed) {
            try files.append(alloc, .{ .label = "transcript.json", .state = change_state, .from = tr_up.?.from, .backup = tr_backup });
        } else {
            try files.append(alloc, .{ .label = "transcript.json", .state = .unchanged });
        }
    }
    if (meta_raw != null) {
        if (meta_up.?.changed) {
            try files.append(alloc, .{ .label = "state/meta.json", .state = change_state, .from = meta_up.?.from, .backup = meta_backup });
        } else if (meta_sha_updated) {
            try files.append(alloc, .{ .label = "state/meta.json", .state = change_state, .from = "transcript sha", .backup = meta_backup });
        } else {
            try files.append(alloc, .{ .label = "state/meta.json", .state = .unchanged });
        }
    }
    report.files = try files.toOwnedSlice(alloc);
    return report;
}

pub const Options = struct {
    session: ?[]const u8 = null,
    dry_run: bool = false,
    check_only: bool = false,
};

fn describeChanges(alloc: std.mem.Allocator, files: []const FileReport) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    const w = &aw.writer;
    var first = true;
    for (files) |f| {
        if (f.state != .migrated and f.state != .would_migrate) continue;
        if (!first) try w.writeAll(", ");
        first = false;
        try w.print("{s} (version {s} -> {d}", .{ f.label, f.from, session.format_version });
        if (f.backup) |b| try w.print(", backup {s}", .{b});
        try w.writeAll(")");
    }
    return try aw.toOwnedSlice();
}

fn describeIssues(alloc: std.mem.Allocator, files: []const FileReport) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    const w = &aw.writer;
    var first = true;
    for (files) |f| {
        if (f.state != .future and f.state != .invalid) continue;
        if (!first) try w.writeAll(", ");
        first = false;
        switch (f.state) {
            .future => try w.print("{s}: newer format version (this build supports {d})", .{ f.label, session.format_version }),
            .invalid => try w.print("{s}: not a valid session document", .{f.label}),
            else => {},
        }
    }
    return try aw.toOwnedSlice();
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

/// `zaif migrate [--session NAME] [--dry-run] [--check]`. Returns the process
/// exit code: 0 success, 1 a session could not be migrated (or --check found
/// one that needs it), 2 a bad session name.
pub fn run(alloc: std.mem.Allocator, io: Io, opts: Options) !u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    var names: std.ArrayListUnmanaged([]const u8) = .empty;
    if (opts.session) |name| {
        if (!session.validSessionName(name)) {
            std.debug.print("zaif migrate: invalid session name \"{s}\": use 1-64 letters, digits, dots, dashes or underscores\n", .{name});
            return 2;
        }
        try names.append(a, name);
    } else {
        const found = try session.listSessions(a, io);
        for (found) |name| {
            if (session.validSessionName(name)) try names.append(a, name);
        }
    }
    if (names.items.len == 0) {
        stdoutWrite("no sessions to migrate\n");
        return 0;
    }

    const read_only = opts.dry_run or opts.check_only;
    var changed_files: usize = 0;
    var changed_sessions: usize = 0;
    var failed = false;

    for (names.items) |name| {
        const paths = session.resolvePaths(a, name) catch |err| switch (err) {
            error.InvalidSessionName => {
                std.debug.print("zaif migrate: invalid session name \"{s}\"\n", .{name});
                return 2;
            },
            else => return err,
        };
        {
            var d = Io.Dir.cwd().openDir(io, paths.dir, .{}) catch |err| switch (err) {
                error.FileNotFound => {
                    if (opts.session != null) {
                        std.debug.print("zaif migrate: no session named \"{s}\"\n", .{name});
                        return 1;
                    }
                    continue;
                },
                else => return err,
            };
            d.close(io);
        }

        const rep = migratePaths(a, io, paths, read_only) catch |err| {
            failed = true;
            std.debug.print("zaif migrate: {s}: {s}\n", .{ name, @errorName(err) });
            continue;
        };
        if (rep.busy) {
            stdoutWrite(namesPrint(a, "{s}: skipped: the session is busy (another agent holds the lock)\n", .{name}) catch "");
            failed = true;
            continue;
        }
        var has_issue = false;
        for (rep.files) |f| {
            if (f.state == .future or f.state == .invalid) has_issue = true;
        }
        if (has_issue) {
            const issues = try describeIssues(a, rep.files);
            stdoutWrite(namesPrint(a, "{s}: cannot migrate: {s}\n", .{ name, issues }) catch "");
            failed = true;
            continue;
        }
        var n: usize = 0;
        for (rep.files) |f| {
            if (f.state == .migrated or f.state == .would_migrate) n += 1;
        }
        if (n == 0) {
            stdoutWrite(namesPrint(a, "{s}: up to date (format {d})\n", .{ name, session.format_version }) catch "");
            continue;
        }
        changed_files += n;
        changed_sessions += 1;
        const changes = try describeChanges(a, rep.files);
        if (opts.check_only) {
            stdoutWrite(namesPrint(a, "{s}: needs migration: {s}\n", .{ name, changes }) catch "");
        } else if (opts.dry_run) {
            stdoutWrite(namesPrint(a, "{s}: would migrate {s} (dry run: nothing was written)\n", .{ name, changes }) catch "");
        } else {
            stdoutWrite(namesPrint(a, "{s}: migrated {s}\n", .{ name, changes }) catch "");
        }
    }

    if (failed) return 1;
    if (opts.check_only) {
        if (changed_sessions > 0) {
            stdoutWrite(namesPrint(a, "{d} session(s) need migration; run: zaif migrate\n", .{changed_sessions}) catch "");
            return 1;
        }
        stdoutWrite(namesPrint(a, "all sessions are at format {d}\n", .{session.format_version}) catch "");
        return 0;
    }
    if (opts.dry_run) {
        if (changed_sessions > 0) {
            stdoutWrite(namesPrint(a, "dry run: {d} file(s) in {d} session(s) would be migrated; nothing was written\n", .{ changed_files, changed_sessions }) catch "");
        } else {
            stdoutWrite(namesPrint(a, "dry run: everything is already at format {d}\n", .{session.format_version}) catch "");
        }
        return 0;
    }
    if (changed_sessions > 0) {
        stdoutWrite(namesPrint(a, "migrated {d} file(s) in {d} session(s)\n", .{ changed_files, changed_sessions }) catch "");
    } else {
        stdoutWrite(namesPrint(a, "everything is already at format {d}\n", .{session.format_version}) catch "");
    }
    return 0;
}

fn namesPrint(alloc: std.mem.Allocator, comptime fmt: []const u8, args: anytype) ![]const u8 {
    return try std.fmt.allocPrint(alloc, fmt, args);
}

test "upgrading a transcript adds version 1 and keeps items and extra fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old = "{\"extra\":{\"keep\":true},\"items\":[{\"role\":\"user\",\"content\":\"hi\"}]}";
    const up = try upgradeTranscript(a, old);
    try std.testing.expect(up.changed);
    try std.testing.expectEqualStrings("missing", up.from);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, up.text.?, .{});
    try std.testing.expectEqual(@as(i64, 1), v.object.get("version").?.integer);
    try std.testing.expectEqual(@as(usize, 1), v.object.get("items").?.array.items.len);
    try std.testing.expect(v.object.get("extra").?.object.get("keep").?.bool);
    const again = try upgradeTranscript(a, up.text.?);
    try std.testing.expect(!again.changed);
    try std.testing.expect(again.text == null);
}

test "upgrading meta normalises the 0.1 string and keeps counters" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old = "{\"version\":\"0.1\",\"turn\":7,\"model\":\"m\",\"transcript_sha\":\"abc\"}";
    const up = try upgradeMeta(a, old);
    try std.testing.expect(up.changed);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, up.text.?, .{});
    try std.testing.expectEqual(@as(i64, 1), v.object.get("version").?.integer);
    try std.testing.expectEqual(@as(i64, 7), v.object.get("turn").?.integer);
    try std.testing.expectEqualStrings("m", v.object.get("model").?.string);
    const missing = try upgradeMeta(a, "{\"turn\":2}");
    try std.testing.expect(missing.changed);
    try std.testing.expectEqualStrings("missing", missing.from);
    const v2 = try std.json.parseFromSliceLeaky(std.json.Value, a, missing.text.?, .{});
    try std.testing.expectEqual(@as(i64, 1), v2.object.get("version").?.integer);
    try std.testing.expectEqual(@as(i64, 2), v2.object.get("turn").?.integer);
}

test "newer session versions and malformed documents are refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.UnsupportedSessionFormat, upgradeTranscript(a, "{\"version\":2,\"items\":[]}"));
    try std.testing.expectError(error.UnsupportedSessionFormat, upgradeMeta(a, "{\"version\":99}"));
    try std.testing.expectError(error.BadSessionDocument, upgradeTranscript(a, "{}"));
    try std.testing.expectError(error.BadSessionDocument, upgradeTranscript(a, "{\"items\":{}}"));
    try std.testing.expectError(error.BadSessionDocument, upgradeTranscript(a, "not json"));
    try std.testing.expectError(error.BadSessionDocument, upgradeTranscript(a, "[]"));
    try std.testing.expectError(error.BadSessionDocument, upgradeMeta(a, "{\"version\":\"later\"}"));
    try std.testing.expectError(error.BadSessionDocument, upgradeMeta(a, "nope"));
}

test "migrating files writes backups and a matching transcript sha" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir);

    const state_dir = try std.fmt.allocPrint(a, "{s}/state", .{dir});
    try Io.Dir.cwd().createDirPath(io, state_dir);
    const old_tr = "{\"items\":[{\"role\":\"user\",\"content\":\"old\"}]}";
    const old_meta = "{\"version\":\"0.1\",\"turn\":3,\"transcript_sha\":\"stale\"}";
    try tmp.dir.writeFile(io, .{ .sub_path = "transcript.json", .data = old_tr });
    try tmp.dir.writeFile(io, .{ .sub_path = "state/meta.json", .data = old_meta });

    const paths: session.Paths = .{
        .base = dir,
        .dir = dir,
        .transcript = try std.fmt.allocPrint(a, "{s}/transcript.json", .{dir}),
        .config = try std.fmt.allocPrint(a, "{s}/config.json", .{dir}),
        .meta = try std.fmt.allocPrint(a, "{s}/state/meta.json", .{dir}),
        .last_good = try std.fmt.allocPrint(a, "{s}/state/transcript.last_good.json", .{dir}),
        .lock = try std.fmt.allocPrint(a, "{s}/state/session.lock", .{dir}),
        .log_dir = try std.fmt.allocPrint(a, "{s}/log", .{dir}),
        .result = try std.fmt.allocPrint(a, "{s}/log/result.md", .{dir}),
    };

    const dry = try migratePaths(a, io, paths, true);
    try std.testing.expectEqual(@as(usize, 2), dry.files.len);
    try std.testing.expectEqual(FileState.would_migrate, dry.files[0].state);
    try std.testing.expectEqual(FileState.would_migrate, dry.files[1].state);
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, paths.lock, .{}));
    const still_old = try Io.Dir.cwd().readFileAlloc(io, paths.transcript, a, .limited(1 << 20));
    try std.testing.expectEqualStrings(old_tr, still_old);

    const rep = try migratePaths(a, io, paths, false);
    try std.testing.expect(!rep.busy);
    try std.testing.expectEqual(@as(usize, 2), rep.files.len);
    for (rep.files) |f| {
        try std.testing.expectEqual(FileState.migrated, f.state);
        try std.testing.expect(f.backup != null);
        const full = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, f.backup.? });
        try std.testing.expect((try Io.Dir.cwd().statFile(io, full, .{})).permissions.toMode() & 0o777 == 0o600);
    }
    const tr_new = try Io.Dir.cwd().readFileAlloc(io, paths.transcript, a, .limited(1 << 20));
    const meta_new = try Io.Dir.cwd().readFileAlloc(io, paths.meta, a, .limited(1 << 20));
    const tv = try std.json.parseFromSliceLeaky(std.json.Value, a, tr_new, .{});
    const mv = try std.json.parseFromSliceLeaky(std.json.Value, a, meta_new, .{});
    try std.testing.expectEqual(@as(i64, 1), tv.object.get("version").?.integer);
    try std.testing.expectEqual(@as(i64, 1), mv.object.get("version").?.integer);
    try std.testing.expectEqual(@as(i64, 3), mv.object.get("turn").?.integer);
    const sha = try sha256Hex(a, tr_new);
    try std.testing.expectEqualStrings(sha, mv.object.get("transcript_sha").?.string);
    const backup_tr = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, rep.files[0].backup.? });
    try std.testing.expectEqualStrings(old_tr, try Io.Dir.cwd().readFileAlloc(io, backup_tr, a, .limited(1 << 20)));
    try std.testing.expect((try Io.Dir.cwd().statFile(io, paths.transcript, .{})).permissions.toMode() & 0o777 == 0o600);

    const again = try migratePaths(a, io, paths, false);
    try std.testing.expectEqual(FileState.unchanged, again.files[0].state);
    try std.testing.expectEqual(FileState.unchanged, again.files[1].state);
    try std.testing.expectEqualStrings(tr_new, try Io.Dir.cwd().readFileAlloc(io, paths.transcript, a, .limited(1 << 20)));

    {
        const held = try Io.Dir.cwd().openFile(io, paths.lock, .{});
        defer held.close(io);
        try std.testing.expect(try held.tryLock(io, .exclusive));
        defer held.unlock(io);
        const busy = try migratePaths(a, io, paths, true);
        try std.testing.expect(busy.busy);
    }
}
