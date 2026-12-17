//! `zaif recall`: search what the agent remembers without opening every file.
//!
//! The sources are the plain files a run already treats as memory: the memory
//! index and its note files (the shared store follows a facet), transcript.json,
//! life.log, log/result.md, the persona document and the skills directories.
//! The search is a case-insensitive substring match; every whitespace-separated
//! term must occur on the same line. Hits are ranked by occurrences and then
//! recency, and a hit is one bounded snippet with its path and 1-based line.

const std = @import("std");
const Io = std.Io;
const config = @import("config.zig");
const memory = @import("memory.zig");
const persona = @import("persona.zig");
const facet = @import("facet.zig");
const lifelog = @import("lifelog.zig");
const prompt_text = @import("prompt.zig");
const session_mod = @import("session.zig");

/// Hits printed when --limit is not given.
pub const default_limit: usize = 10;
/// Hard cap on printed hits; --limit 0 means "this many".
pub const max_limit: usize = 100;
/// One file larger than this is skipped, with a note on stderr.
pub const max_file_bytes: usize = 16 << 20;
/// Only the first N memory note files are visited; the index always is.
pub const max_memory_files: usize = 200;
/// Longest text a hit carries.
pub const snippet_chars: usize = 240;
/// The most whitespace-separated words a query may have.
pub const max_terms: usize = 16;
/// Longest query accepted.
pub const max_query_chars: usize = 1024;

const recency_scale: u64 = 1000;

pub const Hit = struct {
    path: []const u8,
    line: usize,
    text: []const u8,
    score: u64,
};

const Candidate = struct {
    path: []const u8,
    line: usize,
    text: []const u8,
    occurrences: usize,
    stamp_ns: i96,
    score: u64 = 0,
};

pub const Options = struct {
    query: []const u8,
    session: ?[]const u8 = null,
    json: bool = false,
    limit: ?u32 = null,
};

fn lower(c: u8) u8 {
    return std.ascii.toLower(c);
}

/// First case-insensitive occurrence of `needle` at or after `from`.
pub fn findIgnoreCase(haystack: []const u8, needle: []const u8, from: usize) ?usize {
    if (needle.len == 0 or from > haystack.len or haystack.len - from < needle.len) return null;
    var i = from;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var j: usize = 0;
        while (j < needle.len and lower(haystack[i + j]) == lower(needle[j])) : (j += 1) {}
        if (j == needle.len) return i;
    }
    return null;
}

/// Non-overlapping case-insensitive occurrences of one term.
pub fn countOccurrences(haystack: []const u8, needle: []const u8) usize {
    if (needle.len == 0) return 0;
    var n: usize = 0;
    var from: usize = 0;
    while (findIgnoreCase(haystack, needle, from)) |at| {
        n += 1;
        from = at + needle.len;
    }
    return n;
}

/// Occurrence count of a line when every term is present, else 0: terms are
/// ANDed, and the count of all of them is the line's base score.
pub fn lineScore(terms: []const []const u8, line: []const u8) usize {
    var total: usize = 0;
    for (terms) |term| {
        const n = countOccurrences(line, term);
        if (n == 0) return 0;
        total += n;
    }
    return total;
}

fn firstMatch(terms: []const []const u8, text: []const u8) ?usize {
    var best: ?usize = null;
    for (terms) |term| {
        const at = findIgnoreCase(text, term, 0) orelse continue;
        if (best == null or at < best.?) best = at;
    }
    return best;
}

/// A single bounded line of text around the first matched term: never longer
/// than max_chars (unless max_chars is too small to hold an ellipsis), with
/// "..." where the line was cut and no half UTF-8 sequence at either end.
pub fn snippet(alloc: std.mem.Allocator, line: []const u8, terms: []const []const u8, max_chars: usize) ![]const u8 {
    const text = std.mem.trim(u8, line, " \t\r\n");
    if (max_chars == 0 or text.len <= max_chars) return alloc.dupe(u8, text);
    if (max_chars <= 7) return alloc.dupe(u8, text[0..@min(text.len, max_chars)]);

    const at = firstMatch(terms, text) orelse 0;
    const budget = max_chars - 6;
    var start: usize = if (at > budget / 2) at - budget / 2 else 0;
    if (start + budget > text.len) start = text.len - budget;
    var end = start + budget;
    while (start < end and (text[start] & 0xC0) == 0x80) start += 1;
    while (end > start and end < text.len and (text[end] & 0xC0) == 0x80) end -= 1;

    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    const w = &aw.writer;
    if (start > 0) try w.writeAll("...");
    try w.writeAll(text[start..end]);
    if (end < text.len) try w.writeAll("...");
    return aw.toOwnedSlice();
}

/// Recency part of a score: 999 for the newest hit, one less per second of
/// age, 0 once it is a thousand seconds older (or the stamp is unknown).
pub fn recencyBonus(stamp_ns: i96, newest_ns: i96) u64 {
    if (stamp_ns <= 0 or newest_ns <= 0) return 0;
    if (stamp_ns >= newest_ns) return recency_scale - 1;
    const age_s: i96 = @divFloor(newest_ns - stamp_ns, std.time.ns_per_s);
    if (age_s >= @as(i96, @intCast(recency_scale))) return 0;
    return @intCast(recency_scale - age_s);
}

/// Occurrences dominate (one occurrence is one recency scale apart), recency
/// breaks ties between lines with the same number of matches.
pub fn scoreFor(occurrences: usize, stamp_ns: i96, newest_ns: i96) u64 {
    return @as(u64, @intCast(occurrences)) * recency_scale + recencyBonus(stamp_ns, newest_ns);
}

/// The UTC timestamp lifelog writes, back to the nanosecond epoch stamp that
/// mtime also uses; null for anything else.
pub fn parseIsoUtc(s: []const u8) ?i96 {
    if (s.len != 20) return null;
    if (s[4] != '-' or s[7] != '-' or s[10] != 'T' or s[13] != ':' or s[16] != ':' or s[19] != 'Z') return null;
    const year = std.fmt.parseInt(i64, s[0..4], 10) catch return null;
    const month = std.fmt.parseInt(i64, s[5..7], 10) catch return null;
    const day = std.fmt.parseInt(i64, s[8..10], 10) catch return null;
    const hour = std.fmt.parseInt(i64, s[11..13], 10) catch return null;
    const minute = std.fmt.parseInt(i64, s[14..16], 10) catch return null;
    const second = std.fmt.parseInt(i64, s[17..19], 10) catch return null;
    if (month < 1 or month > 12 or day < 1 or day > 31) return null;
    if (hour > 23 or minute > 59 or second > 60) return null;
    const y = year - @intFromBool(month <= 2);
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp = month + (if (month > 2) @as(i64, -3) else 9);
    const doy = @divFloor(153 * mp + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    const days = era * 146097 + doe - 719468;
    const secs = days * 86400 + hour * 3600 + minute * 60 + second;
    return @as(i96, @intCast(secs)) * std.time.ns_per_s;
}

const Collector = struct {
    a: std.mem.Allocator,
    io: Io,
    terms: []const []const u8,
    hits: std.ArrayList(Candidate) = .empty,

    fn add(self: *Collector, path: []const u8, line: usize, text: []const u8, occurrences: usize, stamp_ns: i96) !void {
        try self.hits.append(self.a, .{
            .path = path,
            .line = line,
            .text = text,
            .occurrences = occurrences,
            .stamp_ns = stamp_ns,
        });
    }

    fn scanText(self: *Collector, raw: []const u8, path: []const u8, stamp_ns: i96) !void {
        var it = std.mem.splitScalar(u8, raw, '\n');
        var line_no: usize = 0;
        while (it.next()) |raw_line| {
            line_no += 1;
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            const occ = lineScore(self.terms, line);
            if (occ == 0) continue;
            const text = try snippet(self.a, line, self.terms, snippet_chars);
            try self.add(path, line_no, text, occ, stamp_ns);
        }
    }

    fn scanFile(self: *Collector, path: []const u8) !void {
        const stat = Io.Dir.cwd().statFile(self.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return,
            else => {
                std.debug.print("zaif: cannot read {s}: {s}\n", .{ path, @errorName(err) });
                return;
            },
        };
        if (stat.kind != .file) return;
        const raw = Io.Dir.cwd().readFileAlloc(self.io, path, self.a, .limited(max_file_bytes)) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return,
            error.StreamTooLong => {
                std.debug.print("zaif: skipped {s}: larger than {d} bytes\n", .{ path, max_file_bytes });
                return;
            },
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                std.debug.print("zaif: cannot read {s}: {s}\n", .{ path, @errorName(err) });
                return;
            },
        };
        try self.scanText(raw, path, stat.mtime.nanoseconds);
    }

    /// life.log is shared by every session: only lines whose "session" field
    /// names this one are searched, and each line's "ts" is its recency.
    fn scanLifeLog(self: *Collector, path: []const u8, session_name: []const u8) !void {
        const stat = Io.Dir.cwd().statFile(self.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return,
            else => {
                std.debug.print("zaif: cannot read {s}: {s}\n", .{ path, @errorName(err) });
                return;
            },
        };
        if (stat.kind != .file) return;
        const raw = Io.Dir.cwd().readFileAlloc(self.io, path, self.a, .limited(max_file_bytes)) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return,
            error.StreamTooLong => {
                std.debug.print("zaif: skipped {s}: larger than {d} bytes\n", .{ path, max_file_bytes });
                return;
            },
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                std.debug.print("zaif: cannot read {s}: {s}\n", .{ path, @errorName(err) });
                return;
            },
        };
        var it = std.mem.splitScalar(u8, raw, '\n');
        var line_no: usize = 0;
        while (it.next()) |raw_line| {
            line_no += 1;
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            if (std.mem.trim(u8, line, " \t").len == 0) continue;
            const v = std.json.parseFromSliceLeaky(std.json.Value, self.a, line, .{}) catch continue;
            if (v != .object) continue;
            const sv = v.object.get("session") orelse continue;
            if (sv != .string or !std.mem.eql(u8, sv.string, session_name)) continue;
            const occ = lineScore(self.terms, line);
            if (occ == 0) continue;
            const text = try snippet(self.a, line, self.terms, snippet_chars);
            var stamp = stat.mtime.nanoseconds;
            if (v.object.get("ts")) |tv| {
                if (tv == .string) stamp = parseIsoUtc(tv.string) orelse stamp;
            }
            try self.add(path, line_no, text, occ, stamp);
        }
    }
};

fn candidateLess(_: void, a: Candidate, b: Candidate) bool {
    if (a.score != b.score) return a.score > b.score;
    const order = std.mem.order(u8, a.path, b.path);
    if (order != .eq) return order == .lt;
    return a.line < b.line;
}

/// Search every source of one session. Returns candidates ranked best first,
/// with their scores filled in. The result and its strings live in `a`.
pub fn collect(
    a: std.mem.Allocator,
    io: Io,
    base: []const u8,
    session_name: []const u8,
    cfg: config.Config,
    terms: []const []const u8,
) ![]Candidate {
    var col: Collector = .{ .a = a, .io = io, .terms = terms };
    const session_dir = try std.fmt.allocPrint(a, "{s}/{s}", .{ base, session_name });

    // Memory index and note files; memory.dirFor follows memory_dir and the
    // facet's shared <AI root>/memory store.
    const memory_dir = try memory.dirFor(a, base, session_dir, cfg);
    try col.scanFile(try memory.indexPath(a, memory_dir));
    const notes = try memory.listNotes(a, io, memory_dir);
    for (notes[0..@min(notes.len, max_memory_files)]) |note| {
        try col.scanFile(try std.fmt.allocPrint(a, "{s}/{s}", .{ memory_dir, note }));
    }

    // The session transcript and the last run's result.
    try col.scanFile(try std.fmt.allocPrint(a, "{s}/transcript.json", .{session_dir}));
    try col.scanFile(try std.fmt.allocPrint(a, "{s}/log/result.md", .{session_dir}));

    // The persona document a run would read: the facet file when set and a
    // valid name, else the session persona or persona_file.
    if (facet.configured(cfg)) |fname| {
        if (facet.validName(fname)) try col.scanFile(try facet.pathFor(a, base, cfg, fname));
    } else {
        try col.scanFile(try persona.pathFor(a, base, session_dir, cfg));
    }

    // The skill directories a run would advertise.
    var skill_dirs: std.ArrayList([]const u8) = .empty;
    if (cfg.skills_dir) |d| if (d.len > 0) try skill_dirs.append(a, d);
    if (cfg.project_skills_dir) |d| if (d.len > 0) try skill_dirs.append(a, d);
    if (skill_dirs.items.len > 0) {
        const skills = try prompt_text.listSkillsFrom(a, io, skill_dirs.items);
        for (skills) |s| try col.scanFile(s.path);
    }

    try col.scanLifeLog(try lifelog.logPath(a, base), session_name);

    var newest: i96 = 0;
    for (col.hits.items) |h| {
        if (h.stamp_ns > newest) newest = h.stamp_ns;
    }
    for (col.hits.items) |*h| h.score = scoreFor(h.occurrences, h.stamp_ns, newest);

    std.mem.sort(Candidate, col.hits.items, {}, candidateLess);
    return col.hits.toOwnedSlice(a);
}

/// `zaif recall QUERY [--json] [--limit N] [--session NAME]`.
pub fn run(alloc: std.mem.Allocator, io: Io, opts: Options) !u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const name = opts.session orelse "default";
    if (!session_mod.validSessionName(name)) {
        std.debug.print("zaif: invalid session name \"{s}\"\n", .{name});
        return 2;
    }

    const query = std.mem.trim(u8, opts.query, " \t\r\n");
    if (query.len == 0) {
        std.debug.print("zaif recall: needs words to search for\nusage: zaif recall QUERY [--json] [--limit N] [--session NAME]\n", .{});
        return 2;
    }
    if (query.len > max_query_chars) {
        std.debug.print("zaif recall: query is longer than {d} chars\n", .{max_query_chars});
        return 2;
    }

    var terms: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, query, " \t\r\n");
    while (it.next()) |term| {
        if (terms.items.len >= max_terms) {
            std.debug.print("zaif recall: too many words (at most {d})\n", .{max_terms});
            return 2;
        }
        try terms.append(a, term);
    }
    if (terms.items.len == 0) {
        std.debug.print("zaif recall: needs words to search for\n", .{});
        return 2;
    }

    const base = try session_mod.resolveBase(a);
    const cfg_path = try std.fmt.allocPrint(a, "{s}/{s}/config.json", .{ base, name });
    const cfg = try config.loadSessionConfig(a, base, cfg_path, io);
    const hits = try collect(a, io, base, name, cfg, terms.items);

    const requested: usize = if (opts.limit) |l| @intCast(l) else default_limit;
    const limit: usize = if (requested == 0) max_limit else @min(requested, max_limit);
    const shown = @min(limit, hits.len);

    var aw: std.Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    if (opts.json) {
        var arr = std.json.Array.init(a);
        for (hits[0..shown]) |h| {
            var om: std.json.ObjectMap = .{};
            try om.put(a, "path", .{ .string = h.path });
            try om.put(a, "line", .{ .integer = @intCast(h.line) });
            try om.put(a, "text", .{ .string = h.text });
            try om.put(a, "score", .{ .integer = @intCast(h.score) });
            try arr.append(.{ .object = om });
        }
        try std.json.Stringify.value(std.json.Value{ .array = arr }, .{ .whitespace = .indent_2 }, w);
        try w.writeAll("\n");
    } else if (shown == 0) {
        try w.print("no matches for \"{s}\"\n", .{query});
    } else {
        for (hits[0..shown]) |h| {
            try w.print("{s}:{d}: {s}  (score {d})\n", .{ h.path, h.line, h.text, h.score });
        }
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

test "recall terms are case-insensitive and all must occur" {
    const terms = [_][]const u8{ "terse", "answer" };
    try std.testing.expectEqual(@as(usize, 3), lineScore(&terms, "Terse ANSWER: terse"));
    try std.testing.expectEqual(@as(usize, 4), lineScore(&terms, "answer terse answer Terse"));
    try std.testing.expectEqual(@as(usize, 0), lineScore(&terms, "terse only"));
    try std.testing.expectEqual(@as(usize, 0), lineScore(&terms, "answer only"));
    try std.testing.expectEqual(@as(usize, 1), countOccurrences("a needle here", "needle"));
    try std.testing.expectEqual(@as(usize, 0), countOccurrences("x", "needle"));
}

test "recall snippets are bounded and keep the match" {
    const gpa = std.testing.allocator;
    var line: [600]u8 = undefined;
    @memset(&line, 'x');
    @memcpy(line[300..306], "needle");
    const terms = [_][]const u8{"needle"};
    const text = try snippet(gpa, &line, &terms, 60);
    defer gpa.free(text);
    try std.testing.expect(text.len <= 60);
    try std.testing.expect(std.mem.indexOf(u8, text, "needle") != null);
    try std.testing.expect(std.mem.startsWith(u8, text, "..."));
    try std.testing.expect(std.mem.endsWith(u8, text, "..."));
    const short = try snippet(gpa, "   a needle here \n", &terms, 60);
    defer gpa.free(short);
    try std.testing.expectEqualStrings("a needle here", short);
}

test "recall snippets do not split a UTF-8 character" {
    const gpa = std.testing.allocator;
    var line: [420]u8 = undefined;
    for (0..150) |i| {
        line[i * 2] = 0xC3;
        line[i * 2 + 1] = 0xA9;
    }
    @memcpy(line[300..306], "needle");
    @memset(line[306..], 'x');
    const terms = [_][]const u8{"needle"};
    const text = try snippet(gpa, &line, &terms, 29);
    defer gpa.free(text);
    try std.testing.expect(text.len <= 29);
    try std.testing.expect(std.unicode.utf8ValidateSlice(text));
    try std.testing.expect(std.mem.indexOf(u8, text, "needle") != null);
}

test "recall scores occurrences before recency" {
    const old = 100 * std.time.ns_per_s;
    const new = 200 * std.time.ns_per_s;
    try std.testing.expect(scoreFor(1, new, new) > scoreFor(1, old, new));
    try std.testing.expect(scoreFor(2, old, new) > scoreFor(1, new, new));
    try std.testing.expectEqual(@as(u64, 0), recencyBonus(0, new));
    try std.testing.expectEqual(@as(u64, 999), recencyBonus(new, new));
    try std.testing.expectEqual(@as(u64, 900), recencyBonus(old, new));
}

test "recall parses a life log timestamp" {
    var buf: [32]u8 = undefined;
    const formatted = lifelog.isoTimestamp(&buf, 1625159473 * std.time.ns_per_s);
    try std.testing.expectEqualStrings("2021-07-01T17:11:13Z", formatted);
    try std.testing.expectEqual(@as(?i96, 1625159473 * std.time.ns_per_s), parseIsoUtc(formatted));
    try std.testing.expectEqual(@as(?i96, 0), parseIsoUtc("1970-01-01T00:00:00Z"));
    try std.testing.expect(parseIsoUtc("not a time") == null);
}

fn hitWithSuffix(hits: []const Candidate, suffix: []const u8) ?Candidate {
    for (hits) |h| {
        if (std.mem.endsWith(u8, h.path, suffix)) return h;
    }
    return null;
}

test "recall searches memory notes, transcript, result and life log of one session" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const base = ".zig-cache/zaif-recall-test";
    const sd = base ++ "/work";
    try Io.Dir.cwd().createDirPath(io, sd ++ "/memory");
    try Io.Dir.cwd().createDirPath(io, sd ++ "/log");
    defer Io.Dir.cwd().deleteTree(io, base) catch {};

    try Io.Dir.cwd().writeFile(io, .{ .sub_path = sd ++ "/memory/index.md", .data = "- the needle is in the index\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = sd ++ "/memory/note.md", .data = "first line\nthe needle is in the note\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = sd ++ "/transcript.json", .data = "{\n \"version\": 1,\n \"items\": [\n  {\"role\": \"user\", \"content\": \"find the needle\"}\n ]\n}\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = sd ++ "/log/result.md", .data = "the result mentions needle\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = base ++ "/life.log", .data = "{\"ts\":\"2026-01-01T00:00:00Z\",\"session\":\"other\",\"task\":\"needle in another session\"}\n" ++
        "{\"ts\":\"2026-01-02T00:00:00Z\",\"session\":\"work\",\"task\":\"needle in the life log\"}\n" });

    const terms = [_][]const u8{"needle"};
    const hits = try collect(a, io, base, "work", .{}, &terms);
    try std.testing.expectEqual(@as(usize, 5), hits.len);

    const idx = hitWithSuffix(hits, "/memory/index.md").?;
    try std.testing.expectEqual(@as(usize, 1), idx.line);
    try std.testing.expectEqualStrings("- the needle is in the index", idx.text);

    const note = hitWithSuffix(hits, "/memory/note.md").?;
    try std.testing.expectEqual(@as(usize, 2), note.line);
    try std.testing.expectEqualStrings("the needle is in the note", note.text);

    const tr = hitWithSuffix(hits, "/transcript.json").?;
    try std.testing.expectEqual(@as(usize, 4), tr.line);
    try std.testing.expect(std.mem.indexOf(u8, tr.text, "find the needle") != null);

    const res = hitWithSuffix(hits, "/log/result.md").?;
    try std.testing.expectEqual(@as(usize, 1), res.line);

    const life = hitWithSuffix(hits, "/life.log").?;
    try std.testing.expectEqual(@as(usize, 2), life.line);
    try std.testing.expect(std.mem.indexOf(u8, life.text, "life log") != null);
    for (hits) |h| try std.testing.expect(std.mem.indexOf(u8, h.text, "another session") == null);
}

test "recall reads the shared memory store of a facet" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const base = ".zig-cache/zaif-recall-facet-test";
    const sd = base ++ "/work";
    try Io.Dir.cwd().createDirPath(io, sd ++ "/memory");
    try Io.Dir.cwd().createDirPath(io, base ++ "/memory");
    defer Io.Dir.cwd().deleteTree(io, base) catch {};
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = sd ++ "/memory/index.md", .data = "private needle\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = base ++ "/memory/index.md", .data = "shared needle\n" });

    const terms = [_][]const u8{"needle"};
    const plain = try collect(a, io, base, "work", .{}, &terms);
    try std.testing.expect(plain.len == 1 and std.mem.indexOf(u8, plain[0].text, "private") != null);

    const shared = try collect(a, io, base, "work", .{ .facet = "engineer" }, &terms);
    try std.testing.expect(shared.len == 1 and std.mem.indexOf(u8, shared[0].text, "shared") != null);
}
