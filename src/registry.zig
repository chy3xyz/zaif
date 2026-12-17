//! The command registry: remembers, across runs, which commands the agent ran
//! successfully and names the ones that paid off in the system prompt.
//!
//! A single JSON file at the AI directory root, shared by every session:
//!
//!     {"version": 1, "commands": [{"name": "zig", "uses": 4, "ok": 3}, ...]}
//!
//! After a bash tool call the command line is split into simple commands and
//! the first word of each is counted (`cd`, `echo`, `ls` and friends are left
//! out; an `autocli <site> <command>` call is counted by that pair). `uses` is
//! how many calls mentioned the command, `ok` how many of those exited 0.
//! `zaif commands [--json]` prints the file; the prompt gets the top few.

const std = @import("std");
const Io = std.Io;
const config = @import("config.zig");
const session_mod = @import("session.zig");

pub const version: u32 = 1;
/// Commands kept in the file. New names stop being added after this.
pub const max_entries: usize = 200;
pub const max_name_chars: usize = 48;
/// How many commands the prompt names. Every entry is paid for on every
/// request, so the note stays small.
pub const max_prompt_commands: usize = 8;

pub const Entry = struct {
    name: []const u8,
    uses: u32 = 0,
    ok: u32 = 0,
};

pub fn pathFor(alloc: std.mem.Allocator, base: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "{s}/command-registry.json", .{base});
}

pub fn freeEntries(alloc: std.mem.Allocator, entries: []Entry) void {
    for (entries) |e| alloc.free(e.name);
    alloc.free(entries);
}

pub fn freeNames(alloc: std.mem.Allocator, names: [][]u8) void {
    for (names) |name| alloc.free(name);
    alloc.free(names);
}

/// Whether a bash tool result counts as a command that paid off. A signal, a
/// timeout (no exit code) or a non-zero exit is not a success.
pub fn succeeded(exit_code: ?i32) bool {
    return exit_code != null and exit_code.? == 0;
}

fn isAlpha(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z');
}
fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}
fn isAlnum(c: u8) bool {
    return isAlpha(c) or isDigit(c);
}

/// A command name that can be stored and later shown in the prompt: no
/// whitespace, no shell syntax, bounded length. This is also the guard that
/// keeps a command line from injecting text into the prompt through a name.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_chars) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    if (!(isAlpha(name[0]) or name[0] == '_' or name[0] == '.')) return false;
    for (name) |c| {
        if (!(isAlnum(c) or c == '_' or c == '-' or c == '.' or c == '+')) return false;
    }
    return true;
}

/// A name as stored in the file: a plain command name, or the
/// "autocli <site> <command>" pair the recorder writes.
fn validStoredName(name: []const u8) bool {
    if (name.len > max_name_chars) return false;
    if (validName(name)) return true;
    if (!std.mem.startsWith(u8, name, "autocli ")) return false;
    var it = std.mem.tokenizeScalar(u8, name, ' ');
    const first = it.next() orelse return false;
    if (!std.mem.eql(u8, first, "autocli")) return false;
    var parts: usize = 0;
    while (it.next()) |part| {
        if (parts >= 2 or !validName(part)) return false;
        parts += 1;
    }
    return parts >= 1;
}

/// Shell builtins and keywords: they say nothing about which commands pay off.
const builtins = [_][]const u8{
    ".",       ":",        "[",         "alias",    "bg",     "break",  "builtin", "caller", "cd",      "command",
    "compgen", "complete", "continue",  "declare",  "dirs",   "disown", "echo",    "enable", "eval",    "exec",
    "exit",    "export",   "false",     "fc",       "fg",     "for",    "getopts", "hash",   "help",    "history",
    "if",      "jobs",     "kill",      "let",      "local",  "logout", "mapfile", "popd",   "printf",  "pushd",
    "pwd",     "read",     "readarray", "readonly", "return", "select", "set",     "shift",  "shopt",   "source",
    "suspend", "test",     "then",      "time",     "times",  "trap",   "true",    "type",   "typeset", "ulimit",
    "umask",   "unalias",  "unset",     "until",    "wait",   "while",  "do",      "done",   "case",    "esac",
    "fi",      "elif",     "else",      "function", "in",
};

/// Navigation and plumbing every shell uses: keeping them would crowd the real
/// commands out of the prompt (and every `ls` would count as a payoff).
const trivial = [_][]const u8{
    "ls",    "cat",   "head", "tail", "wc",       "touch", "mkdir",    "rmdir",   "rm",       "cp",       "mv",
    "chmod", "chown", "ln",   "stat", "file",     "which", "basename", "dirname", "realpath", "readlink", "sleep",
    "clear", "less",  "more", "open", "printenv", "bash",  "sh",       "zsh",     "dash",
};

/// Leading words that only wrap another command: `sudo -u root make` runs make.
const wrappers = [_][]const u8{
    "sudo", "doas",    "env", "time", "nohup", "nice", "stdbuf", "xargs", "command",
    "exec", "builtin",
};

fn inList(list: []const []const u8, name: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, name)) return true;
    }
    return false;
}

fn isWrapper(name: []const u8) bool {
    return inList(&wrappers, name);
}

/// Options of a wrapper that take the next word as their argument, so that
/// word is not mistaken for the command name.
fn wrapperFlagTakesArg(wrapper: []const u8, flag: []const u8) bool {
    if (std.mem.indexOfScalar(u8, flag, '=') != null) return false;
    if (std.mem.eql(u8, wrapper, "sudo") or std.mem.eql(u8, wrapper, "doas")) {
        return std.mem.eql(u8, flag, "-u") or std.mem.eql(u8, flag, "-g") or
            std.mem.eql(u8, flag, "-h") or std.mem.eql(u8, flag, "-p") or
            std.mem.eql(u8, flag, "-C") or std.mem.eql(u8, flag, "-D") or
            std.mem.eql(u8, flag, "-r") or std.mem.eql(u8, flag, "-t") or
            std.mem.eql(u8, flag, "-U");
    }
    if (std.mem.eql(u8, wrapper, "env")) {
        return std.mem.eql(u8, flag, "-u") or std.mem.eql(u8, flag, "-C") or std.mem.eql(u8, flag, "-S");
    }
    if (std.mem.eql(u8, wrapper, "nice")) return std.mem.eql(u8, flag, "-n");
    if (std.mem.eql(u8, wrapper, "xargs")) {
        return std.mem.eql(u8, flag, "-n") or std.mem.eql(u8, flag, "-I") or
            std.mem.eql(u8, flag, "-L") or std.mem.eql(u8, flag, "-P") or
            std.mem.eql(u8, flag, "-d") or std.mem.eql(u8, flag, "-E") or
            std.mem.eql(u8, flag, "-s");
    }
    if (std.mem.eql(u8, wrapper, "stdbuf")) {
        return flag.len == 2 and (flag[1] == 'i' or flag[1] == 'o' or flag[1] == 'e');
    }
    return false;
}

fn isAssignment(word: []const u8) bool {
    const eq = std.mem.indexOfScalar(u8, word, '=') orelse return false;
    if (eq == 0) return false;
    if (!(isAlpha(word[0]) or word[0] == '_')) return false;
    for (word[1..eq]) |c| {
        if (!(isAlnum(c) or c == '_')) return false;
    }
    return true;
}

fn isSegmentBoundary(c: u8) bool {
    return c == '\n' or c == ';' or c == '|' or c == '&' or c == '(' or c == ')' or c == '{' or c == '}';
}

/// Split one simple command into words, dropping quotes and escapes. Good
/// enough for finding the command word; this is not a shell parser.
fn wordsOf(alloc: std.mem.Allocator, segment: []const u8) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |w| alloc.free(w);
        out.deinit(alloc);
    }
    var i: usize = 0;
    while (i < segment.len) {
        while (i < segment.len and (segment[i] == ' ' or segment[i] == '\t' or segment[i] == '\r')) i += 1;
        if (i >= segment.len) break;
        var word: std.ArrayList(u8) = .empty;
        errdefer word.deinit(alloc);
        while (i < segment.len and segment[i] != ' ' and segment[i] != '\t' and segment[i] != '\r') {
            const c = segment[i];
            if (c == '\'' or c == '"') {
                const q = c;
                i += 1;
                while (i < segment.len and segment[i] != q) : (i += 1) {
                    try word.append(alloc, segment[i]);
                }
                if (i < segment.len) i += 1;
            } else if (c == '\\' and i + 1 < segment.len) {
                i += 1;
                try word.append(alloc, segment[i]);
                i += 1;
            } else {
                try word.append(alloc, c);
                i += 1;
            }
        }
        try out.append(alloc, try word.toOwnedSlice(alloc));
    }
    return out.toOwnedSlice(alloc);
}

fn freeWords(alloc: std.mem.Allocator, words: [][]u8) void {
    for (words) |w| alloc.free(w);
    alloc.free(words);
}

const Candidate = struct { index: usize, word: []const u8 };

/// The one command a simple command runs: leading assignments and wrapper
/// words are skipped, then the first word is it.
fn candidateFromWords(words: []const []const u8) ?Candidate {
    var j: usize = 0;
    while (j < words.len) {
        const w = words[j];
        if (w.len == 0 or isAssignment(w)) {
            j += 1;
            continue;
        }
        if (isWrapper(w)) {
            j += 1;
            while (j < words.len and words[j].len > 0 and words[j][0] == '-') {
                const flag = words[j];
                j += 1;
                if (wrapperFlagTakesArg(w, flag) and j < words.len) j += 1;
            }
            continue;
        }
        break;
    }
    if (j >= words.len) return null;
    return .{ .index = j, .word = words[j] };
}

fn baseName(word: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, word, '/')) |slash| return word[slash + 1 ..];
    return word;
}

/// `autocli <site> <command>` is the command the agent actually wrote, so the
/// pair is recorded as one name: one adapter's record does not blur into
/// another's.
fn autocliName(alloc: std.mem.Allocator, words: []const []const u8) !?[]u8 {
    var parts: [2][]const u8 = undefined;
    var n: usize = 0;
    var k: usize = 1;
    while (k < words.len and n < 2) : (k += 1) {
        const w = words[k];
        if (w.len == 0 or w[0] == '-') continue;
        if (!validName(w)) break;
        parts[n] = w;
        n += 1;
    }
    if (n == 0) return try alloc.dupe(u8, "autocli");
    const full = if (n == 1)
        try std.fmt.allocPrint(alloc, "autocli {s}", .{parts[0]})
    else
        try std.fmt.allocPrint(alloc, "autocli {s} {s}", .{ parts[0], parts[1] });
    if (full.len > max_name_chars) {
        alloc.free(full);
        return try alloc.dupe(u8, "autocli");
    }
    return full;
}

fn appendUnique(alloc: std.mem.Allocator, out: *std.ArrayList([]u8), name: []const u8) !void {
    for (out.items) |existing| {
        if (std.mem.eql(u8, existing, name)) return;
    }
    try out.append(alloc, try alloc.dupe(u8, name));
}

fn addSegment(alloc: std.mem.Allocator, segment: []const u8, out: *std.ArrayList([]u8)) !void {
    const words = try wordsOf(alloc, segment);
    defer freeWords(alloc, words);
    const found = candidateFromWords(words) orelse return;
    const raw = baseName(found.word);
    if (std.mem.eql(u8, raw, "autocli")) {
        if (try autocliName(alloc, words[found.index..])) |full| {
            defer alloc.free(full);
            try appendUnique(alloc, out, full);
        }
        return;
    }
    if (!validName(raw)) return;
    if (inList(&builtins, raw) or inList(&trivial, raw)) return;
    try appendUnique(alloc, out, raw);
}

/// The command names a bash command line mentions, one per distinct simple
/// command. Quoted text is not split; assignments, wrappers and paths are
/// peeled off to the command word itself.
pub fn commandNames(alloc: std.mem.Allocator, text: []const u8) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |item| alloc.free(item);
        out.deinit(alloc);
    }
    var i: usize = 0;
    var start: usize = 0;
    var quote: u8 = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (quote != 0) {
            if (c == '\\' and quote == '"' and i + 1 < text.len) {
                i += 1;
                continue;
            }
            if (c == quote) quote = 0;
            continue;
        }
        if (c == '\'' or c == '"') {
            quote = c;
            continue;
        }
        if (c == '\\' and i + 1 < text.len) {
            i += 1;
            continue;
        }
        if (isSegmentBoundary(c)) {
            try addSegment(alloc, text[start..i], &out);
            start = i + 1;
        }
    }
    try addSegment(alloc, text[start..], &out);
    return out.toOwnedSlice(alloc);
}

pub fn toJson(alloc: std.mem.Allocator, entries: []const Entry) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var om: std.json.ObjectMap = .{};
    try om.put(a, "version", .{ .integer = @intCast(version) });
    var arr = std.json.Array.init(a);
    for (entries) |e| {
        var em: std.json.ObjectMap = .{};
        try em.put(a, "name", .{ .string = e.name });
        try em.put(a, "uses", .{ .integer = @intCast(e.uses) });
        try em.put(a, "ok", .{ .integer = @intCast(e.ok) });
        try arr.append(.{ .object = em });
    }
    try om.put(a, "commands", .{ .array = arr });
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    try std.json.Stringify.value(std.json.Value{ .object = om }, .{ .whitespace = .indent_1 }, &aw.writer);
    try aw.writer.writeAll("\n");
    return try aw.toOwnedSlice();
}

/// Read the registry. A missing file is an empty registry; a file that is not
/// a version 1 registry is error.BadRegistry. Bad entries inside a good file
/// are skipped one by one.
pub fn load(alloc: std.mem.Allocator, io: Io, path: []const u8) ![]Entry {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(4 << 20)) catch |err| switch (err) {
        error.FileNotFound => return alloc.alloc(Entry, 0),
        else => return err,
    };
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{}) catch return error.BadRegistry;
    if (root != .object) return error.BadRegistry;
    const ver = root.object.get("version") orelse return error.BadRegistry;
    if (ver != .integer or ver.integer != @as(i64, version)) return error.BadRegistry;
    const list = root.object.get("commands") orelse return error.BadRegistry;
    if (list != .array) return error.BadRegistry;

    var out: std.ArrayList(Entry) = .empty;
    errdefer {
        for (out.items) |e| alloc.free(e.name);
        out.deinit(alloc);
    }
    for (list.array.items) |item| {
        if (item != .object) continue;
        const name_v = item.object.get("name") orelse continue;
        if (name_v != .string or !validStoredName(name_v.string)) continue;
        const uses_v = item.object.get("uses") orelse continue;
        const ok_v = item.object.get("ok") orelse continue;
        if (uses_v != .integer or ok_v != .integer) continue;
        if (uses_v.integer < 0 or uses_v.integer > std.math.maxInt(u32)) continue;
        if (ok_v.integer < 0 or ok_v.integer > std.math.maxInt(u32)) continue;
        if (out.items.len >= max_entries) break;
        var dup = false;
        for (out.items) |e| {
            if (std.mem.eql(u8, e.name, name_v.string)) dup = true;
        }
        if (dup) continue;
        const uses: u32 = @intCast(uses_v.integer);
        const ok: u32 = @min(@as(u32, @intCast(ok_v.integer)), uses);
        try out.append(alloc, .{ .name = try alloc.dupe(u8, name_v.string), .uses = uses, .ok = ok });
    }
    return out.toOwnedSlice(alloc);
}

fn byName(_: void, a: Entry, b: Entry) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

fn morePaidOff(_: void, a: Entry, b: Entry) bool {
    if (a.ok != b.ok) return a.ok > b.ok;
    const lhs = @as(u64, a.ok) * @as(u64, b.uses);
    const rhs = @as(u64, b.ok) * @as(u64, a.uses);
    if (lhs != rhs) return lhs > rhs;
    return std.mem.lessThan(u8, a.name, b.name);
}

/// Write the registry under its temp name and rename it into place, so a
/// reader never sees half a file. Entries are ordered by name on disk.
pub fn save(alloc: std.mem.Allocator, io: Io, path: []const u8, entries: []const Entry) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const sorted = try a.dupe(Entry, entries);
    std.mem.sort(Entry, sorted, {}, byName);
    const text = try toJson(a, sorted);
    const tmp = try std.fmt.allocPrint(a, "{s}.tmp", .{path});
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp, .data = text, .flags = .{ .permissions = config.file_permissions } });
    try Io.Dir.cwd().rename(tmp, Io.Dir.cwd(), path, io);
}

/// The best entries: successes first, then the better success rate, then the
/// name so ties are stable. Entries that never succeeded are left out; they
/// did not pay off.
pub fn rank(alloc: std.mem.Allocator, entries: []const Entry, limit: usize) ![]Entry {
    var list: std.ArrayList(Entry) = .empty;
    errdefer list.deinit(alloc);
    for (entries) |e| {
        if (e.ok == 0 or e.uses == 0) continue;
        try list.append(alloc, e);
    }
    std.mem.sort(Entry, list.items, {}, morePaidOff);
    if (list.items.len > limit) list.items.len = limit;
    return try list.toOwnedSlice(alloc);
}

/// The prompt paragraph, or an empty string when nothing has paid off yet.
/// Built once per run and deterministic, so it sits in the cached prefix.
pub fn renderPrompt(alloc: std.mem.Allocator, entries: []const Entry) ![]const u8 {
    const ranked = try rank(alloc, entries, max_prompt_commands);
    defer alloc.free(ranked);
    if (ranked.len == 0) return alloc.dupe(u8, "");
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("\nCommands that have paid off before: ");
    for (ranked, 0..) |e, i| {
        if (i > 0) try w.writeAll(", ");
        try w.print("{s} ({d} ok / {d})", .{ e.name, e.ok, e.uses });
    }
    try w.writeAll(". Prefer one of these when it fits the task.\n");
    return aw.toOwnedSlice();
}

/// Read the registry and render its prompt note. A missing or unreadable file
/// is simply no note: the registry is a convenience, not a precondition.
pub fn promptNote(alloc: std.mem.Allocator, io: Io, base: []const u8) ![]const u8 {
    const path = try pathFor(alloc, base);
    defer alloc.free(path);
    const entries = load(alloc, io, path) catch |err| switch (err) {
        error.BadRegistry => return alloc.dupe(u8, ""),
        else => return err,
    };
    defer freeEntries(alloc, entries);
    return renderPrompt(alloc, entries);
}

fn bump(n: u32) u32 {
    return if (n == std.math.maxInt(u32)) n else n + 1;
}

/// Count one bash tool call. `success` is whether it exited 0. The file is
/// updated under a lock and replaced atomically, so two sessions can record
/// at the same time.
pub fn recordCommand(alloc: std.mem.Allocator, io: Io, base: []const u8, command_text: []const u8, success: bool) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const names = try commandNames(a, command_text);
    if (names.len == 0) return;

    const path = try pathFor(a, base);
    const lock_path = try std.fmt.allocPrint(a, "{s}.lock", .{path});
    const lock = try Io.Dir.cwd().createFile(io, lock_path, .{ .read = true, .permissions = config.file_permissions });
    defer lock.close(io);
    try lock.lock(io, .exclusive);
    defer lock.unlock(io);

    const loaded = try load(alloc, io, path);
    defer alloc.free(loaded);
    var entries: std.ArrayList(Entry) = .empty;
    defer {
        for (entries.items) |e| alloc.free(e.name);
        entries.deinit(alloc);
    }
    try entries.appendSlice(alloc, loaded);

    for (names) |name| {
        var found = false;
        for (entries.items) |*e| {
            if (!std.mem.eql(u8, e.name, name)) continue;
            e.uses = bump(e.uses);
            if (success) e.ok = bump(e.ok);
            found = true;
            break;
        }
        if (!found and entries.items.len < max_entries) {
            try entries.append(alloc, .{ .name = try alloc.dupe(u8, name), .uses = 1, .ok = @intFromBool(success) });
        }
    }
    try save(alloc, io, path, entries.items);
}

pub const Options = struct { json: bool = false };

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

/// `zaif commands [--json]`: the command registry, best first.
pub fn run(alloc: std.mem.Allocator, io: Io, opts: Options) !u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const base = try session_mod.resolveBase(a);
    const path = try pathFor(a, base);
    const entries = load(a, io, path) catch |err| switch (err) {
        error.BadRegistry => {
            std.debug.print("zaif commands: {s} is not a version {d} command registry\n", .{ path, version });
            return 1;
        },
        else => return err,
    };
    std.mem.sort(Entry, entries, {}, morePaidOff);

    var aw: std.Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    if (opts.json) {
        var om: std.json.ObjectMap = .{};
        try om.put(a, "version", .{ .integer = @intCast(version) });
        try om.put(a, "path", .{ .string = path });
        var arr = std.json.Array.init(a);
        for (entries) |e| {
            var em: std.json.ObjectMap = .{};
            try em.put(a, "name", .{ .string = e.name });
            try em.put(a, "uses", .{ .integer = @intCast(e.uses) });
            try em.put(a, "ok", .{ .integer = @intCast(e.ok) });
            try arr.append(.{ .object = em });
        }
        try om.put(a, "commands", .{ .array = arr });
        try std.json.Stringify.value(std.json.Value{ .object = om }, .{ .whitespace = .indent_2 }, w);
        try w.writeAll("\n");
    } else if (entries.len == 0) {
        try w.print("no commands recorded yet ({s})\n", .{path});
    } else {
        try w.print("command registry: {s}\n", .{path});
        for (entries) |e| {
            try w.print("  {s}  {d} ok / {d}\n", .{ e.name, e.ok, e.uses });
        }
    }
    stdoutWrite(aw.written());
    return 0;
}

test "only exit code zero counts as a success" {
    try std.testing.expect(succeeded(0));
    try std.testing.expect(!succeeded(1));
    try std.testing.expect(!succeeded(null));
}

test "command names come from each simple command, not from builtins or trivia" {
    const gpa = std.testing.allocator;
    const names = try commandNames(gpa, "cd /tmp && zig build test | jq .");
    defer freeNames(gpa, names);
    try std.testing.expectEqual(@as(usize, 2), names.len);
    try std.testing.expectEqualStrings("zig", names[0]);
    try std.testing.expectEqualStrings("jq", names[1]);

    const trivia = try commandNames(gpa, "ls -la; cat foo; echo 'a | b'; wc -l file; true");
    defer freeNames(gpa, trivia);
    try std.testing.expectEqual(@as(usize, 0), trivia.len);
}

test "command names peel off assignments, paths, wrappers and quotes" {
    const gpa = std.testing.allocator;
    const a = try commandNames(gpa, "FOO=1 /usr/local/bin/autocli hn top --format json | jq .");
    defer freeNames(gpa, a);
    try std.testing.expectEqual(@as(usize, 2), a.len);
    try std.testing.expectEqualStrings("autocli hn top", a[0]);
    try std.testing.expectEqualStrings("jq", a[1]);

    const b = try commandNames(gpa, "sudo -u root make install");
    defer freeNames(gpa, b);
    try std.testing.expectEqual(@as(usize, 1), b.len);
    try std.testing.expectEqualStrings("make", b[0]);

    const c = try commandNames(gpa, "FOO=bar ./tools/run.sh --flag && echo done; bash -lc 'zig build'");
    defer freeNames(gpa, c);
    try std.testing.expectEqual(@as(usize, 1), c.len);
    try std.testing.expectEqualStrings("run.sh", c[0]);

    // A separator inside quotes is part of the argument, not a new command.
    const d = try commandNames(gpa, "grep -n 'needle; needle' src/x.zig");
    defer freeNames(gpa, d);
    try std.testing.expectEqual(@as(usize, 1), d.len);
    try std.testing.expectEqualStrings("grep", d[0]);

    // The same command twice in one call is counted once.
    const e = try commandNames(gpa, "zig build && zig build test");
    defer freeNames(gpa, e);
    try std.testing.expectEqual(@as(usize, 1), e.len);
    try std.testing.expectEqualStrings("zig", e[0]);
}

test "recording counts a success and a failure, and ignores ls" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const base = ".zig-cache/zaif-registry-test-rec";
    Io.Dir.cwd().deleteTree(io, base) catch {};
    try Io.Dir.cwd().createDirPath(io, base);
    defer Io.Dir.cwd().deleteTree(io, base) catch {};

    try recordCommand(gpa, io, base, "zig build test", true);
    try recordCommand(gpa, io, base, "zig build", false);
    try recordCommand(gpa, io, base, "ls -la && cat README.md", true);
    try recordCommand(gpa, io, base, "autocli hn top --format json", true);

    const path = try pathFor(gpa, base);
    defer gpa.free(path);
    const entries = try load(gpa, io, path);
    defer freeEntries(gpa, entries);
    try std.testing.expectEqual(@as(usize, 2), entries.len);

    var saw_zig = false;
    var saw_autocli = false;
    for (entries) |e| {
        if (std.mem.eql(u8, e.name, "zig")) {
            saw_zig = true;
            try std.testing.expectEqual(@as(u32, 2), e.uses);
            try std.testing.expectEqual(@as(u32, 1), e.ok);
        } else if (std.mem.eql(u8, e.name, "autocli hn top")) {
            saw_autocli = true;
            try std.testing.expectEqual(@as(u32, 1), e.uses);
            try std.testing.expectEqual(@as(u32, 1), e.ok);
        } else {
            try std.testing.expect(false);
        }
    }
    try std.testing.expect(saw_zig);
    try std.testing.expect(saw_autocli);

    // A missing registry reads as empty, not as an error.
    const none = try load(gpa, io, base ++ "/nope.json");
    defer freeEntries(gpa, none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "top commands rank by successes, then rate, then name; the note names them" {
    const gpa = std.testing.allocator;
    const entries = [_]Entry{
        .{ .name = "five-two", .uses = 5, .ok = 2 },
        .{ .name = "two-two", .uses = 2, .ok = 2 },
        .{ .name = "four-two", .uses = 4, .ok = 2 },
        .{ .name = "never", .uses = 4, .ok = 0 },
        .{ .name = "one-one", .uses = 1, .ok = 1 },
    };
    const top = try rank(gpa, &entries, 3);
    defer gpa.free(top);
    try std.testing.expectEqual(@as(usize, 3), top.len);
    try std.testing.expectEqualStrings("two-two", top[0].name);
    try std.testing.expectEqualStrings("four-two", top[1].name);
    try std.testing.expectEqualStrings("five-two", top[2].name);

    const note = try renderPrompt(gpa, &entries);
    defer gpa.free(note);
    try std.testing.expect(std.mem.indexOf(u8, note, "Commands that have paid off before:") != null);
    try std.testing.expect(std.mem.indexOf(u8, note, "two-two (2 ok / 2)") != null);
    try std.testing.expect(std.mem.indexOf(u8, note, "never") == null);

    const empty = try renderPrompt(gpa, &.{});
    defer gpa.free(empty);
    try std.testing.expectEqualStrings("", empty);
    const zero = try renderPrompt(gpa, &[_]Entry{.{ .name = "nope", .uses = 3, .ok = 0 }});
    defer gpa.free(zero);
    try std.testing.expectEqualStrings("", zero);
}

test "a registry from a newer version is rejected, not read" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const base = ".zig-cache/zaif-registry-test-bad";
    Io.Dir.cwd().deleteTree(io, base) catch {};
    try Io.Dir.cwd().createDirPath(io, base);
    defer Io.Dir.cwd().deleteTree(io, base) catch {};
    const path = try pathFor(gpa, base);
    defer gpa.free(path);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "{\"version\": 2, \"commands\": []}" });
    try std.testing.expectError(error.BadRegistry, load(gpa, io, path));
    const note = try promptNote(gpa, io, base);
    defer gpa.free(note);
    try std.testing.expectEqualStrings("", note);
}
