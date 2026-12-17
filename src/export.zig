//! Session export and import: `zaif export` and `zaif import`.
//!
//! An export is one tar.gz: a small `manifest.json` (format version, zaif
//! version, creation time and the session names) followed by every session
//! directory under `sessions/<name>/...`. Runtime-only files (the session
//! lock, the attach socket, transcript and state backups, temporary files)
//! are left out: they mean nothing on another machine.
//!
//! Import validates every name in the archive before it writes anything:
//! session names go through the same rule as `--session`, archive paths
//! may not be absolute or contain "..", links are refused, and the manifest
//! format must be one this build understands. An existing session is not
//! touched unless `--force` is given. Restored files are owner-only
//! (0600, directories 0700) and the whole session is staged in a temporary
//! directory before it is renamed into place.

const std = @import("std");
const Io = std.Io;
const config = @import("config.zig");
const session = @import("session.zig");

/// The export archive format this build writes. Import refuses anything
/// newer instead of guessing at its layout.
pub const format_version: u32 = 1;

pub const manifest_kind = "zaif-session-export";
pub const manifest_name = "manifest.json";

const sessions_prefix = "sessions/";

/// Bounds checked before an archive is trusted with memory or disk: a
/// compressed archive, the decompressed tar, one entry, the entry count.
const max_archive_bytes: usize = 256 * 1024 * 1024;
const max_tar_bytes: usize = 512 * 1024 * 1024;
const max_entry_bytes: usize = 64 * 1024 * 1024;
const max_entries: usize = 8192;

fn nowMs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divFloor(@as(i64, @intCast(ts.nsec)), std.time.ns_per_ms);
}

fn nowSec() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
    return @intCast(ts.sec);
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

fn writeStdout(alloc: std.mem.Allocator, comptime fmt: []const u8, args: anytype) void {
    const text = std.fmt.allocPrint(alloc, fmt, args) catch return;
    stdoutWrite(text);
}

/// Files a session accumulates while it runs and that should not travel:
/// the lock, the attach socket, the last-good and trim copies, migration
/// backups, and anything left at a temporary name. Only state/meta.json is
/// part of a session's durable state.
fn isRuntime(rel: []const u8) bool {
    if (std.mem.eql(u8, rel, "attach.sock")) return true;
    if (std.mem.endsWith(u8, rel, ".tmp")) return true;
    if (std.mem.startsWith(u8, rel, "state/")) {
        return !std.mem.eql(u8, rel, "state/meta.json");
    }
    return false;
}

/// A relative path inside a session: no absolute path, no "..", no empty
/// component, no backslash (a path separator on another platform) and no
/// NUL. The archive itself is untrusted input.
fn validRelPath(path: []const u8) bool {
    if (path.len == 0 or path.len > std.Io.Dir.max_path_bytes) return false;
    if (path[0] == '/') return false;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return false;
    if (std.mem.indexOfScalar(u8, path, '\\') != null) return false;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| {
        if (part.len == 0 or part.len > 255) return false;
        if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

fn manifestJson(
    alloc: std.mem.Allocator,
    names: []const []const u8,
    zaif_version: []const u8,
    created_at: i64,
) ![]u8 {
    var om: std.json.ObjectMap = .{};
    try om.put(alloc, "kind", .{ .string = manifest_kind });
    try om.put(alloc, "format", .{ .integer = @intCast(format_version) });
    try om.put(alloc, "zaif_version", .{ .string = zaif_version });
    try om.put(alloc, "created_at", .{ .integer = created_at });
    var arr = std.json.Array.init(alloc);
    for (names) |name| try arr.append(.{ .string = name });
    try om.put(alloc, "sessions", .{ .array = arr });
    var aw: std.Io.Writer.Allocating = .init(alloc);
    try std.json.Stringify.value(std.json.Value{ .object = om }, .{ .whitespace = .indent_1 }, &aw.writer);
    try aw.writer.writeAll("\n");
    return aw.toOwnedSlice();
}

fn gzipCompress(alloc: std.mem.Allocator, input: []const u8) ![]u8 {
    // flate.Compress.init asserts the output writer already has a buffer.
    var aw: std.Io.Writer.Allocating = try .initCapacity(alloc, 4096);
    errdefer aw.deinit();
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var comp = try std.compress.flate.Compress.init(&aw.writer, &window, .gzip, .default);
    try comp.writer.writeAll(input);
    try comp.finish();
    return aw.toOwnedSlice();
}

fn gzipDecompress(alloc: std.mem.Allocator, input: []const u8) ![]u8 {
    var reader: std.Io.Reader = .fixed(input);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var decomp: std.compress.flate.Decompress = .init(&reader, .gzip, &window);
    return decomp.reader.allocRemaining(alloc, .limited(max_tar_bytes)) catch |err| switch (err) {
        error.StreamTooLong => return error.ArchiveTooLarge,
        else => return err,
    };
}

const WalkEntry = struct {
    path: []const u8,
    kind: std.Io.File.Kind,

    fn lessThan(_: void, a: WalkEntry, b: WalkEntry) bool {
        return std.mem.lessThan(u8, a.path, b.path);
    }
};

pub const Archive = struct {
    bytes: []u8,
    sessions: []const []const u8,
    files: usize,
};

/// Build a tar.gz in memory from the session directories under `base`.
/// `names` must be valid session names and the directories must exist.
pub fn makeArchive(
    alloc: std.mem.Allocator,
    io: Io,
    base: []const u8,
    names: []const []const u8,
    zaif_version: []const u8,
    created_at: i64,
) !Archive {
    if (names.len == 0) return error.NoSessions;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(alloc);
    for (names) |name| {
        if (!session.validSessionName(name)) return error.InvalidSessionName;
        if (seen.contains(name)) return error.DuplicateSessionName;
        try seen.put(alloc, name, {});
    }

    var tar_aw: std.Io.Writer.Allocating = .init(alloc);
    defer tar_aw.deinit();
    var tw: std.tar.Writer = .{ .underlying_writer = &tar_aw.writer };

    const manifest = try manifestJson(alloc, names, zaif_version, created_at);
    try tw.writeFileBytes(manifest_name, manifest, .{ .mode = 0o600 });

    var files: usize = 0;
    for (names) |name| {
        const dir_path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ base, name });
        var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return error.SessionNotFound,
            else => return err,
        };
        defer dir.close(io);
        var walker = try dir.walk(alloc);
        defer walker.deinit();

        var entries: std.ArrayListUnmanaged(WalkEntry) = .empty;
        while (try walker.next(io)) |e| {
            if (!validRelPath(e.path)) return error.InvalidSessionFile;
            if (isRuntime(e.path)) continue;
            switch (e.kind) {
                .file, .directory => try entries.append(alloc, .{
                    .path = try alloc.dupe(u8, e.path),
                    .kind = e.kind,
                }),
                // A link (or socket, device) can point outside the session;
                // export only what the session really holds as files.
                else => {},
            }
        }
        std.mem.sort(WalkEntry, entries.items, {}, WalkEntry.lessThan);

        const root_arc = try std.fmt.allocPrint(alloc, "{s}{s}", .{ sessions_prefix, name });
        try tw.writeDir(root_arc, .{ .mode = 0o700 });

        for (entries.items) |e| {
            const arc_path = try std.fmt.allocPrint(alloc, "{s}{s}/{s}", .{ sessions_prefix, name, e.path });
            if (e.kind == .directory) {
                try tw.writeDir(arc_path, .{ .mode = 0o700 });
                continue;
            }
            const full = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir_path, e.path });
            const data = Io.Dir.cwd().readFileAlloc(io, full, alloc, .limited(max_entry_bytes)) catch |err| switch (err) {
                error.StreamTooLong => return error.SessionFileTooBig,
                else => return err,
            };
            defer alloc.free(data);
            try tw.writeFileBytes(arc_path, data, .{ .mode = 0o600 });
            files += 1;
        }
    }
    try tw.finishPedantically();
    const gz = try gzipCompress(alloc, tar_aw.written());
    return .{ .bytes = gz, .sessions = names, .files = files };
}

const Manifest = struct {
    zaif_version: []const u8,
    created_at: i64,
    sessions: []const []const u8,
};

fn parseManifest(alloc: std.mem.Allocator, raw: []const u8) !Manifest {
    const root = std.json.parseFromSliceLeaky(std.json.Value, alloc, raw, .{}) catch return error.InvalidExportArchive;
    if (root != .object) return error.InvalidExportArchive;
    const obj = root.object;

    const kind = obj.get("kind") orelse return error.InvalidExportArchive;
    if (kind != .string or !std.mem.eql(u8, kind.string, manifest_kind)) return error.InvalidExportArchive;

    const fmt = obj.get("format") orelse return error.InvalidExportArchive;
    if (fmt != .integer or fmt.integer < 1) return error.InvalidExportArchive;
    if (fmt.integer > @as(i64, format_version)) return error.UnsupportedExportFormat;
    if (fmt.integer != @as(i64, format_version)) return error.InvalidExportArchive;

    var m: Manifest = .{ .zaif_version = "", .created_at = 0, .sessions = &.{} };
    if (obj.get("zaif_version")) |v| {
        if (v == .string) m.zaif_version = v.string;
    }
    if (obj.get("created_at")) |v| {
        if (v == .integer) m.created_at = v.integer;
    }
    const sessions = obj.get("sessions") orelse return error.InvalidExportArchive;
    if (sessions != .array or sessions.array.items.len == 0) return error.InvalidExportArchive;
    var names = try alloc.alloc([]const u8, sessions.array.items.len);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (sessions.array.items, 0..) |item, i| {
        if (item != .string) return error.InvalidExportArchive;
        if (!session.validSessionName(item.string)) return error.InvalidSessionName;
        if (seen.contains(item.string)) return error.InvalidExportArchive;
        try seen.put(alloc, item.string, {});
        names[i] = item.string;
    }
    m.sessions = names;
    return m;
}

const RawEntry = struct {
    kind: std.tar.FileKind,
    session_name: []const u8,
    rel: []const u8,
    data: []const u8 = "",
};

fn readEntry(alloc: std.mem.Allocator, it: *std.tar.Iterator, file: std.tar.Iterator.File) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    try it.streamRemaining(file, &aw.writer);
    return aw.toOwnedSlice();
}

pub const ImportReport = struct {
    /// The session names as they now exist under the base directory.
    sessions: []const []const u8,
    files: usize,
    bytes: usize,
};

/// Decompress, validate and restore an export archive into `base`.
/// `rename` renames the only session in the archive; `force` replaces an
/// existing session directory (after taking its lock). Everything is
/// validated and staged before the destination is touched.
pub fn importBytes(
    alloc: std.mem.Allocator,
    io: Io,
    base: []const u8,
    archive: []const u8,
    rename: ?[]const u8,
    force: bool,
) !ImportReport {
    if (rename) |n| {
        if (!session.validSessionName(n)) return error.InvalidSessionName;
    }
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    var tar_reader: std.Io.Reader = .fixed(try gzipDecompress(a, archive));
    var name_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var link_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var it: std.tar.Iterator = .init(&tar_reader, .{
        .file_name_buffer = &name_buf,
        .link_name_buffer = &link_buf,
    });

    var entries: std.ArrayListUnmanaged(RawEntry) = .empty;
    var manifest_data: ?[]const u8 = null;
    var total: usize = 0;
    var count: usize = 0;
    while (try it.next()) |f| {
        count += 1;
        if (count > max_entries) return error.ArchiveTooManyEntries;
        if (f.kind == .sym_link) return error.UnsafeArchiveEntry;
        const is_dir = f.kind == .directory;
        var name: []const u8 = f.name;
        if (is_dir) name = std.mem.trimEnd(u8, name, "/");
        if (!validRelPath(name)) return error.UnsafeArchivePath;
        if (f.size > max_entry_bytes) return error.ArchiveTooLarge;
        total += @intCast(f.size);
        if (total > max_tar_bytes) return error.ArchiveTooLarge;

        if (std.mem.eql(u8, name, manifest_name)) {
            if (is_dir or manifest_data != null) return error.InvalidExportArchive;
            manifest_data = try readEntry(a, &it, f);
            continue;
        }
        if (!std.mem.startsWith(u8, name, sessions_prefix)) return error.UnsafeArchivePath;
        const rest = name[sessions_prefix.len..];
        const slash = std.mem.indexOfScalar(u8, rest, '/');
        const sname = if (slash) |i| rest[0..i] else rest;
        const rel = if (slash) |i| rest[i + 1 ..] else "";
        if (!session.validSessionName(sname)) return error.InvalidSessionName;
        if (rel.len == 0) {
            if (!is_dir) return error.UnsafeArchivePath;
            try entries.append(a, .{
                .kind = .directory,
                .session_name = try a.dupe(u8, sname),
                .rel = "",
            });
            continue;
        }
        if (!validRelPath(rel)) return error.UnsafeArchivePath;
        const data = if (is_dir) "" else try readEntry(a, &it, f);
        try entries.append(a, .{
            .kind = if (is_dir) .directory else .file,
            .session_name = try a.dupe(u8, sname),
            .rel = try a.dupe(u8, rel),
            .data = data,
        });
    }

    const raw_manifest = manifest_data orelse return error.InvalidExportArchive;
    const manifest = try parseManifest(a, raw_manifest);
    if (rename != null and manifest.sessions.len != 1) return error.RenameNeedsSingleSession;

    var by_name: std.StringHashMapUnmanaged(usize) = .empty;
    for (manifest.sessions, 0..) |n, i| try by_name.put(a, n, i);
    for (entries.items) |e| {
        if (!by_name.contains(e.session_name)) return error.ArchiveSessionNotInManifest;
    }
    // Two entries for the same path would let a later one silently replace
    // an earlier one; an archive only ever holds each file once.
    var paths_seen: std.StringHashMapUnmanaged(void) = .empty;
    for (entries.items) |e| {
        const key = try std.fmt.allocPrint(a, "{s}/{s}", .{ e.session_name, e.rel });
        if (paths_seen.contains(key)) return error.DuplicateArchiveEntry;
        try paths_seen.put(a, key, {});
    }

    var targets = try a.alloc([]const u8, manifest.sessions.len);
    if (rename) |n| {
        targets[0] = n;
    } else {
        for (manifest.sessions, 0..) |n, i| targets[i] = n;
    }

    var replace = try a.alloc(bool, targets.len);
    @memset(replace, false);
    for (targets, 0..) |t, i| {
        const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ base, t });
        const st = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        if (st.kind != .directory) return error.SessionExists;
        if (!force) return error.SessionExists;
        replace[i] = true;
    }

    _ = try Io.Dir.cwd().createDirPathStatus(io, base, .fromMode(0o700));
    const tmp = try makeTempDir(a, io, base);
    defer Io.Dir.cwd().deleteTree(io, tmp) catch {};

    for (targets) |t| {
        const p = try std.fmt.allocPrint(a, "{s}/{s}", .{ tmp, t });
        _ = try Io.Dir.cwd().createDirPathStatus(io, p, .fromMode(0o700));
    }

    var files: usize = 0;
    var bytes: usize = 0;
    for (entries.items) |e| {
        if (e.rel.len == 0) continue;
        if (isRuntime(e.rel)) continue;
        const ti = by_name.get(e.session_name).?;
        const path = try std.fmt.allocPrint(a, "{s}/{s}/{s}", .{ tmp, targets[ti], e.rel });
        if (e.kind == .directory) {
            _ = try Io.Dir.cwd().createDirPathStatus(io, path, .fromMode(0o700));
            continue;
        }
        if (std.fs.path.dirname(path)) |parent| {
            _ = try Io.Dir.cwd().createDirPathStatus(io, parent, .fromMode(0o700));
        }
        try Io.Dir.cwd().writeFile(io, .{
            .sub_path = path,
            .data = e.data,
            .flags = .{ .permissions = config.file_permissions },
        });
        files += 1;
        bytes += e.data.len;
    }

    var placed: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer for (placed.items) |p| Io.Dir.cwd().deleteTree(io, p) catch {};
    for (targets, 0..) |t, i| {
        if (replace[i]) try removeExistingSession(a, io, base, t);
        const src = try std.fmt.allocPrint(a, "{s}/{s}", .{ tmp, t });
        const dst = try std.fmt.allocPrint(a, "{s}/{s}", .{ base, t });
        try Io.Dir.renameAbsolute(src, dst, io);
        try placed.append(a, dst);
    }

    const out_names = try alloc.alloc([]const u8, targets.len);
    for (targets, 0..) |t, i| out_names[i] = try alloc.dupe(u8, t);
    return .{ .sessions = out_names, .files = files, .bytes = bytes };
}

/// Make a fresh staging directory inside `base`. Its name starts with '.',
/// which no session name may do, so a reader listing sessions never sees it
/// (and a crash that leaves one behind is harmless).
fn makeTempDir(alloc: std.mem.Allocator, io: Io, base: []const u8) ![]const u8 {
    const pid = std.c.getpid();
    var attempt: u32 = 0;
    while (attempt < 64) : (attempt += 1) {
        const path = try std.fmt.allocPrint(alloc, "{s}/.import-{d}-{d}-{d}", .{ base, pid, nowMs(), attempt });
        if (Io.Dir.cwd().createDir(io, path, .fromMode(0o700))) |_| return path else |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        }
    }
    return error.TempDirUnavailable;
}

/// Delete an existing session before --force replaces it, taking its lock
/// the same way `--rm` does so an active run is never pulled out from
/// under. The caller already checked that the path is a real directory.
fn removeExistingSession(alloc: std.mem.Allocator, io: Io, base: []const u8, name: []const u8) !void {
    const dir = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ base, name });
    const lock_path = try std.fmt.allocPrint(alloc, "{s}/state/session.lock", .{dir});
    const lock = Io.Dir.cwd().createFile(io, lock_path, .{ .read = true }) catch |err| switch (err) {
        error.FileNotFound => return error.SessionBusy,
        else => return err,
    };
    defer lock.close(io);
    if (!(lock.tryLock(io, .exclusive) catch false)) return error.SessionBusy;
    defer lock.unlock(io);
    try Io.Dir.cwd().deleteTree(io, dir);
}

/// A session directory holds one of the three files a run leaves behind;
/// shared directories such as facets/ and memory/ in the AI root do not.
fn looksLikeSession(io: Io, base: []const u8, name: []const u8) bool {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const probes = [_][]const u8{ "transcript.json", "config.json", "state/meta.json" };
    for (probes) |probe| {
        const p = std.fmt.bufPrint(&buf, "{s}/{s}/{s}", .{ base, name, probe }) catch continue;
        _ = Io.Dir.cwd().statFile(io, p, .{}) catch continue;
        return true;
    }
    return false;
}

/// What `--all` exports from the AI root: every valid session directory
/// that has one of the files a session leaves behind. Shared directories
/// such as facets/ and memory/ are not sessions.
fn exportableNames(alloc: std.mem.Allocator, io: Io, base: []const u8) ![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    var d = Io.Dir.cwd().openDir(io, base, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return try out.toOwnedSlice(alloc),
        else => return err,
    };
    defer d.close(io);
    var it = d.iterate();
    while (try it.next(io)) |e| {
        if (e.kind != .directory) continue;
        if (!session.validSessionName(e.name)) continue;
        if (!looksLikeSession(io, base, e.name)) continue;
        try out.append(alloc, try alloc.dupe(u8, e.name));
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    return try out.toOwnedSlice(alloc);
}

pub const ExportOptions = struct {
    session: ?[]const u8 = null,
    all: bool = false,
    output: ?[]const u8 = null,
    json: bool = false,
    zaif_version: []const u8 = "",
};

/// `zaif export [--session NAME] [--all] [-o FILE]`. Returns the process
/// exit code: 0 success, 1 a session could not be exported, 2 bad arguments.
pub fn runExport(alloc: std.mem.Allocator, io: Io, opts: ExportOptions) !u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    if (opts.all and opts.session != null) {
        std.debug.print("zaif export: use --session NAME or --all, not both\n", .{});
        return 2;
    }

    var names: std.ArrayListUnmanaged([]const u8) = .empty;
    const base = try session.resolveBase(a);
    if (opts.all) {
        const found = try exportableNames(a, io, base);
        for (found) |n| try names.append(a, n);
        if (names.items.len == 0) {
            stdoutWrite("no sessions to export\n");
            return 0;
        }
    } else {
        const name = opts.session orelse "default";
        if (!session.validSessionName(name)) {
            std.debug.print("zaif export: invalid session name \"{s}\": use 1-64 letters, digits, dots, dashes or underscores\n", .{name});
            return 2;
        }
        try names.append(a, name);
    }

    const out = if (opts.output) |o| o else if (opts.all)
        "zaif-all.tar.gz"
    else
        try std.fmt.allocPrint(a, "zaif-{s}.tar.gz", .{names.items[0]});

    const archive = makeArchive(a, io, base, names.items, opts.zaif_version, nowSec()) catch |err| switch (err) {
        error.SessionNotFound => {
            std.debug.print("zaif export: no session named \"{s}\"\n", .{names.items[0]});
            return 1;
        },
        error.InvalidSessionName => {
            std.debug.print("zaif export: invalid session name\n", .{});
            return 2;
        },
        else => return err,
    };

    Io.Dir.cwd().writeFile(io, .{
        .sub_path = out,
        .data = archive.bytes,
        .flags = .{ .permissions = config.file_permissions },
    }) catch |err| {
        std.debug.print("zaif export: cannot write {s}: {s}\n", .{ out, @errorName(err) });
        return 1;
    };

    if (opts.json) {
        var om: std.json.ObjectMap = .{};
        try om.put(a, "file", .{ .string = out });
        try om.put(a, "format", .{ .integer = @intCast(format_version) });
        var arr = std.json.Array.init(a);
        for (archive.sessions) |n| try arr.append(.{ .string = n });
        try om.put(a, "sessions", .{ .array = arr });
        try om.put(a, "files", .{ .integer = @intCast(archive.files) });
        try om.put(a, "bytes", .{ .integer = @intCast(archive.bytes.len) });
        try printJson(a, std.json.Value{ .object = om });
    } else if (archive.sessions.len == 1) {
        writeStdout(a, "exported session \"{s}\" ({d} files) to {s}\n", .{ archive.sessions[0], archive.files, out });
    } else {
        writeStdout(a, "exported {d} sessions ({d} files) to {s}\n", .{ archive.sessions.len, archive.files, out });
    }
    return 0;
}

pub const ImportOptions = struct {
    file: []const u8,
    rename: ?[]const u8 = null,
    force: bool = false,
    json: bool = false,
};

/// `zaif import FILE [--session NAME] [--force]`. Returns 0 success, 1 the
/// archive could not be imported, 2 bad arguments.
pub fn runImport(alloc: std.mem.Allocator, io: Io, opts: ImportOptions) !u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    if (opts.rename) |n| {
        if (!session.validSessionName(n)) {
            std.debug.print("zaif import: invalid session name \"{s}\": use 1-64 letters, digits, dots, dashes or underscores\n", .{n});
            return 2;
        }
    }

    const bytes = Io.Dir.cwd().readFileAlloc(io, opts.file, a, .limited(max_archive_bytes)) catch |err| switch (err) {
        error.FileNotFound => {
            std.debug.print("zaif import: no such archive: {s}\n", .{opts.file});
            return 1;
        },
        error.StreamTooLong => {
            std.debug.print("zaif import: archive is too large: {s}\n", .{opts.file});
            return 1;
        },
        else => return err,
    };

    const base = try session.resolveBase(a);
    const rep = importBytes(a, io, base, bytes, opts.rename, opts.force) catch |err| {
        std.debug.print("zaif import: {s}: {s}\n", .{ @errorName(err), importErrorMessage(err) });
        return 1;
    };

    if (opts.json) {
        var om: std.json.ObjectMap = .{};
        var arr = std.json.Array.init(a);
        for (rep.sessions) |n| try arr.append(.{ .string = n });
        try om.put(a, "sessions", .{ .array = arr });
        try om.put(a, "files", .{ .integer = @intCast(rep.files) });
        try om.put(a, "bytes", .{ .integer = @intCast(rep.bytes) });
        try printJson(a, std.json.Value{ .object = om });
    } else if (rep.sessions.len == 1) {
        writeStdout(a, "imported session \"{s}\" ({d} files)\n", .{ rep.sessions[0], rep.files });
    } else {
        writeStdout(a, "imported {d} sessions ({d} files)\n", .{ rep.sessions.len, rep.files });
    }
    return 0;
}

fn importErrorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.SessionExists => "an existing session has that name; use --force to replace it",
        error.SessionBusy => "the existing session is busy (another agent holds the lock)",
        error.UnsupportedExportFormat => "the archive is from a newer zaif export format",
        error.InvalidExportArchive => "not a valid zaif export archive",
        error.InvalidSessionName => "a session name in the archive is not valid",
        error.UnsafeArchivePath => "the archive contains a path outside the session directory",
        error.UnsafeArchiveEntry => "the archive contains a link or special file",
        error.ArchiveTooLarge => "the archive is too large",
        error.ArchiveTooManyEntries => "the archive has too many entries",
        error.DuplicateArchiveEntry => "the archive lists a file twice",
        error.ArchiveSessionNotInManifest => "the archive has files for a session it does not list",
        error.RenameNeedsSingleSession => "--session can rename only an archive that holds one session",
        error.SessionFileTooBig => "a session file is too large to export",
        error.NoSessions => "no sessions to export",
        else => @errorName(err),
    };
}

fn printJson(alloc: std.mem.Allocator, value: std.json.Value) !void {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    try std.json.Stringify.value(value, .{ .whitespace = .indent_1 }, &aw.writer);
    try aw.writer.writeAll("\n");
    stdoutWrite(aw.written());
}

// ---------------------------------------------------------------- tests

fn testPut(io: Io, path: []const u8, data: []const u8) !void {
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

fn testExists(io: Io, path: []const u8) bool {
    _ = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

const TestEntry = struct {
    name: []const u8,
    data: []const u8 = "",
    kind: std.tar.FileKind = .file,
};

fn testArchive(alloc: std.mem.Allocator, entries: []const TestEntry) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    var tw: std.tar.Writer = .{ .underlying_writer = &aw.writer };
    for (entries) |e| {
        switch (e.kind) {
            .directory => try tw.writeDir(e.name, .{ .mode = 0o700 }),
            .sym_link => try tw.writeLink(e.name, e.data, .{}),
            .file => try tw.writeFileBytes(e.name, e.data, .{ .mode = 0o600 }),
        }
    }
    try tw.finishPedantically();
    return gzipCompress(alloc, aw.written());
}

fn putTestSession(a: std.mem.Allocator, io: Io, base: []const u8, name: []const u8) !void {
    const root = try std.fmt.allocPrint(a, "{s}/{s}", .{ base, name });
    try Io.Dir.cwd().createDirPath(io, try std.fmt.allocPrint(a, "{s}/state", .{root}));
    try Io.Dir.cwd().createDirPath(io, try std.fmt.allocPrint(a, "{s}/memory", .{root}));
    try Io.Dir.cwd().createDirPath(io, try std.fmt.allocPrint(a, "{s}/log", .{root}));
    try testPut(io, try std.fmt.allocPrint(a, "{s}/config.json", .{root}), "{\"model\":\"test-model\"}");
    try testPut(io, try std.fmt.allocPrint(a, "{s}/transcript.json", .{root}), "{\"version\":1,\"items\":[{\"role\":\"user\",\"content\":\"hello\"}]}");
    try testPut(io, try std.fmt.allocPrint(a, "{s}/state/meta.json", .{root}), "{\"version\":1,\"turn\":1,\"model\":\"test-model\"}");
    try testPut(io, try std.fmt.allocPrint(a, "{s}/memory/index.md", .{root}), "- remembered\n");
    try testPut(io, try std.fmt.allocPrint(a, "{s}/memory/note.md", .{root}), "a note\n");
    try testPut(io, try std.fmt.allocPrint(a, "{s}/persona.md", .{root}), "be kind\n");
    try testPut(io, try std.fmt.allocPrint(a, "{s}/log/result.md", .{root}), "done\n");
    try testPut(io, try std.fmt.allocPrint(a, "{s}/notes.txt", .{root}), "keep me\n");
    // Things that must not travel.
    try testPut(io, try std.fmt.allocPrint(a, "{s}/state/session.lock", .{root}), "");
    try testPut(io, try std.fmt.allocPrint(a, "{s}/state/transcript.last_good.json", .{root}), "{}");
    try testPut(io, try std.fmt.allocPrint(a, "{s}/state/trim-1.json", .{root}), "{}");
    try testPut(io, try std.fmt.allocPrint(a, "{s}/state/pre-migrate-1-meta.bak", .{root}), "{}");
    try testPut(io, try std.fmt.allocPrint(a, "{s}/attach.sock", .{root}), "stale socket");
    try testPut(io, try std.fmt.allocPrint(a, "{s}/transcript.json.tmp", .{root}), "{}");
}

fn freeReport(alloc: std.mem.Allocator, rep: ImportReport) void {
    for (rep.sessions) |s| alloc.free(s);
    alloc.free(rep.sessions);
}

test "export then import round-trips a session and leaves runtime files behind" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir);

    const ai1 = try std.fmt.allocPrint(a, "{s}/ai1", .{dir});
    try putTestSession(a, io, ai1, "work");
    const arch = try makeArchive(a, io, ai1, &.{"work"}, "9.9.9", 1700000000);
    try std.testing.expectEqual(@as(usize, 8), arch.files);

    const tar = try gzipDecompress(a, arch.bytes);
    try std.testing.expect(std.mem.indexOf(u8, tar, "sessions/work/transcript.json") != null);
    try std.testing.expect(std.mem.indexOf(u8, tar, "sessions/work/memory/note.md") != null);
    try std.testing.expect(std.mem.indexOf(u8, tar, "\"zaif_version\": \"9.9.9\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, tar, "\"created_at\": 1700000000") != null);
    try std.testing.expect(std.mem.indexOf(u8, tar, "\"format\": 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, tar, "\"sessions\"") != null);
    for ([_][]const u8{ "state/session.lock", "transcript.last_good", "trim-1", "pre-migrate", "attach.sock", "transcript.json.tmp" }) |needle| {
        try std.testing.expect(std.mem.indexOf(u8, tar, needle) == null);
    }

    const ai2 = try std.fmt.allocPrint(a, "{s}/ai2", .{dir});
    const rep = try importBytes(alloc, io, ai2, arch.bytes, null, false);
    defer freeReport(alloc, rep);
    try std.testing.expectEqual(@as(usize, 1), rep.sessions.len);
    try std.testing.expectEqualStrings("work", rep.sessions[0]);
    try std.testing.expectEqual(@as(usize, 8), rep.files);

    const want = [_]struct { rel: []const u8, text: []const u8 }{
        .{ .rel = "config.json", .text = "{\"model\":\"test-model\"}" },
        .{ .rel = "transcript.json", .text = "{\"version\":1,\"items\":[{\"role\":\"user\",\"content\":\"hello\"}]}" },
        .{ .rel = "state/meta.json", .text = "{\"version\":1,\"turn\":1,\"model\":\"test-model\"}" },
        .{ .rel = "memory/index.md", .text = "- remembered\n" },
        .{ .rel = "memory/note.md", .text = "a note\n" },
        .{ .rel = "persona.md", .text = "be kind\n" },
        .{ .rel = "log/result.md", .text = "done\n" },
        .{ .rel = "notes.txt", .text = "keep me\n" },
    };
    for (want) |w| {
        const p = try std.fmt.allocPrint(a, "{s}/work/{s}", .{ ai2, w.rel });
        const got = try Io.Dir.cwd().readFileAlloc(io, p, a, .limited(1 << 20));
        try std.testing.expectEqualStrings(w.text, got);
    }
    for ([_][]const u8{ "state/session.lock", "state/transcript.last_good.json", "state/trim-1.json", "state/pre-migrate-1-meta.bak", "attach.sock", "transcript.json.tmp" }) |rel| {
        try std.testing.expect(!testExists(io, try std.fmt.allocPrint(a, "{s}/work/{s}", .{ ai2, rel })));
    }

    const st_root = try Io.Dir.cwd().statFile(io, try std.fmt.allocPrint(a, "{s}/work", .{ai2}), .{});
    try std.testing.expect(st_root.permissions.toMode() & 0o777 == 0o700);
    const st_state = try Io.Dir.cwd().statFile(io, try std.fmt.allocPrint(a, "{s}/work/state", .{ai2}), .{});
    try std.testing.expect(st_state.permissions.toMode() & 0o777 == 0o700);
    const st_mem = try Io.Dir.cwd().statFile(io, try std.fmt.allocPrint(a, "{s}/work/memory", .{ai2}), .{});
    try std.testing.expect(st_mem.permissions.toMode() & 0o777 == 0o700);
    const st_file = try Io.Dir.cwd().statFile(io, try std.fmt.allocPrint(a, "{s}/work/transcript.json", .{ai2}), .{});
    try std.testing.expect(st_file.permissions.toMode() & 0o777 == 0o600);
    const st_meta = try Io.Dir.cwd().statFile(io, try std.fmt.allocPrint(a, "{s}/work/state/meta.json", .{ai2}), .{});
    try std.testing.expect(st_meta.permissions.toMode() & 0o777 == 0o600);
}

test "import rejects traversal paths, bad names, links and newer formats" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir);
    const base = try std.fmt.allocPrint(a, "{s}/mal", .{dir});

    const good = try manifestJson(a, &.{"work"}, "t", 0);

    const bad_name = try manifestJson(a, &.{"../x"}, "t", 0);
    const a1 = try testArchive(a, &.{.{ .name = manifest_name, .data = bad_name }});
    try std.testing.expectError(error.InvalidSessionName, importBytes(alloc, io, base, a1, null, false));

    const a2 = try testArchive(a, &.{
        .{ .name = manifest_name, .data = good },
        .{ .name = "sessions/work/../../evil.txt", .data = "evil" },
    });
    try std.testing.expectError(error.UnsafeArchivePath, importBytes(alloc, io, base, a2, null, false));

    const a3 = try testArchive(a, &.{
        .{ .name = manifest_name, .data = good },
        .{ .name = "/tmp/zaif-export-evil.txt", .data = "evil" },
    });
    try std.testing.expectError(error.UnsafeArchivePath, importBytes(alloc, io, base, a3, null, false));

    const a4 = try testArchive(a, &.{
        .{ .name = manifest_name, .data = good },
        .{ .name = "sessions/work/link", .data = "/etc/passwd", .kind = .sym_link },
    });
    try std.testing.expectError(error.UnsafeArchiveEntry, importBytes(alloc, io, base, a4, null, false));

    const future = "{\"kind\":\"zaif-session-export\",\"format\":2,\"zaif_version\":\"x\",\"created_at\":0,\"sessions\":[\"work\"]}";
    const a5 = try testArchive(a, &.{.{ .name = manifest_name, .data = future }});
    try std.testing.expectError(error.UnsupportedExportFormat, importBytes(alloc, io, base, a5, null, false));

    const a6 = try testArchive(a, &.{.{ .name = "sessions/work/transcript.json", .data = "{}" }});
    try std.testing.expectError(error.InvalidExportArchive, importBytes(alloc, io, base, a6, null, false));

    const a7 = try testArchive(a, &.{
        .{ .name = manifest_name, .data = good },
        .{ .name = "sessions/other/transcript.json", .data = "{}" },
    });
    try std.testing.expectError(error.ArchiveSessionNotInManifest, importBytes(alloc, io, base, a7, null, false));

    const a8 = try testArchive(a, &.{
        .{ .name = manifest_name, .data = good },
        .{ .name = "sessions/work/x", .data = "one" },
        .{ .name = "sessions/work/x", .data = "two" },
    });
    try std.testing.expectError(error.DuplicateArchiveEntry, importBytes(alloc, io, base, a8, null, false));

    // Nothing was written by any of the rejected imports.
    try std.testing.expect(!testExists(io, base));
    try std.testing.expect(!testExists(io, try std.fmt.allocPrint(a, "{s}/evil.txt", .{dir})));
}

test "import refuses an existing session until --force and never while it is busy" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir);

    const src = try std.fmt.allocPrint(a, "{s}/src", .{dir});
    try putTestSession(a, io, src, "work");
    const arch = try makeArchive(a, io, src, &.{"work"}, "0", 0);

    const dst = try std.fmt.allocPrint(a, "{s}/dst", .{dir});
    const dst_work = try std.fmt.allocPrint(a, "{s}/work", .{dst});
    try Io.Dir.cwd().createDirPath(io, try std.fmt.allocPrint(a, "{s}/state", .{dst_work}));
    const old = "{\"version\":1,\"items\":[{\"role\":\"user\",\"content\":\"old\"}]}";
    try testPut(io, try std.fmt.allocPrint(a, "{s}/transcript.json", .{dst_work}), old);
    try testPut(io, try std.fmt.allocPrint(a, "{s}/old.txt", .{dst_work}), "old");
    try testPut(io, try std.fmt.allocPrint(a, "{s}/state/meta.json", .{dst_work}), "{\"version\":1}");

    try std.testing.expectError(error.SessionExists, importBytes(alloc, io, dst, arch.bytes, null, false));
    const still = try Io.Dir.cwd().readFileAlloc(io, try std.fmt.allocPrint(a, "{s}/transcript.json", .{dst_work}), a, .limited(1 << 20));
    try std.testing.expectEqualStrings(old, still);

    const rep = try importBytes(alloc, io, dst, arch.bytes, null, true);
    defer freeReport(alloc, rep);
    try std.testing.expectEqualStrings("work", rep.sessions[0]);
    const after = try Io.Dir.cwd().readFileAlloc(io, try std.fmt.allocPrint(a, "{s}/transcript.json", .{dst_work}), a, .limited(1 << 20));
    try std.testing.expect(std.mem.indexOf(u8, after, "hello") != null);
    try std.testing.expect(!testExists(io, try std.fmt.allocPrint(a, "{s}/old.txt", .{dst_work})));

    const lock_path = try std.fmt.allocPrint(a, "{s}/state/session.lock", .{dst_work});
    const held = try Io.Dir.cwd().createFile(io, lock_path, .{ .read = true });
    defer held.close(io);
    try std.testing.expect(try held.tryLock(io, .exclusive));
    defer held.unlock(io);
    try std.testing.expectError(error.SessionBusy, importBytes(alloc, io, dst, arch.bytes, null, true));
}

test "export --all takes every session and import restores all of them" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir);

    const ai1 = try std.fmt.allocPrint(a, "{s}/ai1", .{dir});
    try putTestSession(a, io, ai1, "alpha");
    try putTestSession(a, io, ai1, "beta");
    // Shared AI-root directories are not sessions and are not exported.
    try Io.Dir.cwd().createDirPath(io, try std.fmt.allocPrint(a, "{s}/facets", .{ai1}));
    try testPut(io, try std.fmt.allocPrint(a, "{s}/facets/engineer.md", .{ai1}), "# Engineer\n");

    const names = try exportableNames(a, io, ai1);
    try std.testing.expectEqual(@as(usize, 2), names.len);
    for (names) |n| {
        try std.testing.expect(std.mem.eql(u8, n, "alpha") or std.mem.eql(u8, n, "beta"));
    }
    const arch = try makeArchive(a, io, ai1, names, "0.5.0", 0);
    try std.testing.expectEqual(@as(usize, 16), arch.files);

    const ai2 = try std.fmt.allocPrint(a, "{s}/ai2", .{dir});
    const rep = try importBytes(alloc, io, ai2, arch.bytes, null, false);
    defer freeReport(alloc, rep);
    try std.testing.expectEqual(@as(usize, 2), rep.sessions.len);
    try std.testing.expect(testExists(io, try std.fmt.allocPrint(a, "{s}/alpha/transcript.json", .{ai2})));
    try std.testing.expect(testExists(io, try std.fmt.allocPrint(a, "{s}/beta/transcript.json", .{ai2})));
    try std.testing.expect(!testExists(io, try std.fmt.allocPrint(a, "{s}/facets", .{ai2})));
    const alpha_tr = try Io.Dir.cwd().readFileAlloc(io, try std.fmt.allocPrint(a, "{s}/alpha/transcript.json", .{ai2}), a, .limited(1 << 20));
    try std.testing.expect(std.mem.indexOf(u8, alpha_tr, "hello") != null);

    // Importing the same archive again collides until --force is given.
    try std.testing.expectError(error.SessionExists, importBytes(alloc, io, ai2, arch.bytes, null, false));
    const rep2 = try importBytes(alloc, io, ai2, arch.bytes, null, true);
    defer freeReport(alloc, rep2);

    // A multi-session archive cannot be renamed as a whole.
    try std.testing.expectError(error.RenameNeedsSingleSession, importBytes(alloc, io, ai2, arch.bytes, "gamma", false));

    // A single-session archive can be renamed on import.
    const single = try makeArchive(a, io, ai1, &.{"alpha"}, "0.5.0", 0);
    const ai3 = try std.fmt.allocPrint(a, "{s}/ai3", .{dir});
    const rep3 = try importBytes(alloc, io, ai3, single.bytes, "gamma", false);
    defer freeReport(alloc, rep3);
    try std.testing.expectEqual(@as(usize, 1), rep3.sessions.len);
    try std.testing.expectEqualStrings("gamma", rep3.sessions[0]);
    try std.testing.expect(testExists(io, try std.fmt.allocPrint(a, "{s}/gamma/transcript.json", .{ai3})));
    try std.testing.expect(!testExists(io, try std.fmt.allocPrint(a, "{s}/alpha", .{ai3})));

    // Rejected argument combinations return 2 before touching the filesystem.
    try std.testing.expectEqual(@as(u8, 2), try runExport(alloc, io, .{ .session = "alpha", .all = true, .output = "unused.tar.gz" }));
    try std.testing.expectEqual(@as(u8, 2), try runExport(alloc, io, .{ .session = "../evil", .output = "unused.tar.gz" }));
}
