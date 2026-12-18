//! FreeHand-style agent core for zaif: one bash tool, an editable transcript,
//! a per-turn meter line, and full session state on disk.

const std = @import("std");
const Io = std.Io;
/// Local copies of the two utils/home.zig helpers this module needs, so
/// src/ai stays a self-contained module (utils/home.zig belongs to the
/// `utils` module and cannot be imported from here in Zig 0.17).
fn ensureDirAll(alloc: std.mem.Allocator, path: []const u8) void {
    if (path.len == 0) return;
    var i: usize = if (path[0] == '/') 1 else 0;
    while (i <= path.len) : (i += 1) {
        if (i != path.len and path[i] != '/') continue;
        const prefix = path[0..i];
        const z = alloc.dupeSentinel(u8, prefix, 0) catch return;
        defer alloc.free(z);
        _ = std.c.mkdir(z.ptr, 0o700);
    }
}

/// mkdir keeps the mode of a directory that already exists, so a session made
/// before this change would stay world-readable; zaif owns these paths, so set
/// them owner-only explicitly.
fn chmodOwnerOnly(alloc: std.mem.Allocator, path: []const u8) void {
    if (path.len == 0) return;
    const z = alloc.dupeSentinel(u8, path, 0) catch return;
    defer alloc.free(z);
    _ = std.c.chmod(z.ptr, 0o700);
}
const meter = @import("meter.zig");
const provider = @import("provider.zig");
const anthropic = @import("anthropic.zig");
const queue = @import("queue.zig");
const bash_tool = @import("bash_tool.zig");
const changes = @import("changes.zig");
const config = @import("config.zig");
const prompt_text = @import("prompt.zig");
const session = @import("session.zig");
const interrupt = @import("interrupt.zig");
const context = @import("context.zig");
const persona = @import("persona.zig");
const memory = @import("memory.zig");
const lifelog = @import("lifelog.zig");
const registry = @import("registry.zig");
const facet = @import("facet.zig");
const attach = @import("attach.zig");
const guard = @import("guard.zig");
const hooks = @import("hooks.zig");
const host = @import("host.zig");
const sandbox = @import("sandbox.zig");
const mcp = @import("mcp.zig");

pub const Config = config.Config;
const getStr = config.getStr;
const getInt = config.getInt;
const loadSessionConfig = config.loadSessionConfig;
const renderPrompt = prompt_text.renderPrompt;
const detectTools = prompt_text.detectTools;
const buildEscalationNote = prompt_text.buildEscalationNote;
const resolveProfile = prompt_text.resolveProfile;
const loadProjectInstructions = prompt_text.loadProjectInstructions;
const ToolProfile = prompt_text.ToolProfile;

pub const Meta = session.Meta;
pub const Paths = session.Paths;
const saveMeta = session.saveMeta;
const loadMeta = session.loadMeta;
const resolveBase = session.resolveBase;
const resolvePaths = session.resolvePaths;
pub const validSessionName = session.validSessionName;
pub const removeSession = session.removeSession;
pub const listSessions = session.listSessions;
pub const listSessionInfos = session.listSessionInfos;
pub const SessionInfo = session.SessionInfo;
pub const Totals = session.Totals;
pub const ModelTotal = session.ModelTotal;
pub const model_unset = session.model_unset;
pub const totals = session.totals;
pub const byModel = session.byModel;
pub const humanTokens = context.humanTokens;

// ---------------------------------------------------------------- helpers

fn nowMs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divFloor(@as(i64, @intCast(ts.nsec)), std.time.ns_per_ms);
}

fn sha256Hex(alloc: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return try alloc.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
}

/// Environment for the bash tool. Secret-looking variables are dropped unless
/// the config lists them in bash_env_allow, so a transcript-reading or
/// prompt-injected model cannot just run `env` and walk off with an API key.
fn inheritEnviron(alloc: std.mem.Allocator, session_dir: []const u8, allow: []const []const u8) !std.process.Environ.Map {
    var map: std.process.Environ.Map = .init(alloc);
    errdefer map.deinit();
    var i: usize = 0;
    while (std.c.environ[i]) |entry| : (i += 1) {
        const kv = std.mem.span(entry);
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        const name = kv[0..eq];
        if (isSecretName(name) and !listedIn(name, allow)) continue;
        try map.put(name, kv[eq + 1 ..]);
    }
    try map.put("ZAIF_AI_SESSION", session_dir);
    return map;
}

fn isSecretName(name: []const u8) bool {
    return config.isSecretEnvName(name);
}

fn listedIn(name: []const u8, allow: []const []const u8) bool {
    for (allow) |item| {
        if (std.mem.eql(u8, item, name)) return true;
    }
    return false;
}

fn currentDirAlloc(alloc: std.mem.Allocator) ?[]const u8 {
    const Cwd = struct {
        extern "c" fn getcwd(buf: [*]u8, size: usize) ?[*:0]u8;
    };
    var buf: [4096]u8 = undefined;
    const p = Cwd.getcwd(&buf, buf.len) orelse return null;
    return alloc.dupe(u8, std.mem.span(p)) catch null;
}

/// Compact meter summary for the pane frame title (a host terminal can show pane
/// titles; the full [harness] line lives in the transcript and result file).
fn meterTitle(buf: []u8, turn: u32, last_ctx: i64, cost: f64, cost_known: bool, done: bool) []const u8 {
    const kctx = @as(f64, @floatFromInt(last_ctx)) / 1000.0;
    const label: []const u8 = if (done) "AI done t" else "AI t";
    if (cost_known) {
        return std.fmt.bufPrint(buf, "{s}{d} {d:.1}k ${d:.2}", .{ label, turn, kctx, cost }) catch buf[0..0];
    }
    return std.fmt.bufPrint(buf, "{s}{d} {d:.1}k", .{ label, turn, kctx }) catch buf[0..0];
}

/// Push the meter title into this pane's frame title so AI progress is
/// visible in the host terminal while the agent runs. An embedding host
/// supplies `title_fn`; otherwise host.zig picks the pane from the
/// environment (zeg via ZAIF_PANE_ID, or tmux via TMUX/TMUX_PANE) and spawns
/// its title command. No-op outside a pane.
fn pushPaneTitle(ctx: *Ctx, text: []const u8) void {
    if (ctx.title_fn) |f| {
        f(ctx.title_ctx, text);
        return;
    }
    host.pushTitle(ctx.alloc, ctx.io, text);
}

fn stdoutWriteAll(bytes: []const u8) void {
    const Cw = struct {
        extern "c" fn write(fd: i32, buf: [*]const u8, count: usize) isize;
    };
    var written: usize = 0;
    while (written < bytes.len) {
        const n = Cw.write(1, bytes.ptr + written, bytes.len - written);
        if (n <= 0) break;
        written += @as(usize, @intCast(n));
    }
    // An attached terminal sees the same output (a no-op when nobody is attached).
    attach.publish(bytes);
}

fn stderrPrint(comptime fmt: []const u8, args: anytype) void {
    const Cw = struct {
        extern "c" fn write(fd: i32, buf: [*]const u8, count: usize) isize;
    };
    var buf: [8192]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch return;
    var written: usize = 0;
    while (written < s.len) {
        const n = Cw.write(2, s.ptr + written, s.len - written);
        if (n <= 0) break;
        written += @as(usize, @intCast(n));
    }
    attach.publish(s);
}

// ---------------------------------------------------------------- agent

/// Called with each pane title. main.zig passes a socket client so a turn does
/// not fork the CLI; the spawn fallback below keeps the module standalone.
pub const TitleFn = *const fn (ctx: ?*anyopaque, text: []const u8) void;

pub const RunOpts = struct {
    session_name: []const u8 = "default",
    title_fn: ?TitleFn = null,
    title_ctx: ?*anyopaque = null,
    prompt: ?[]const u8 = null,
    model_override: ?[]const u8 = null,
    /// --facet NAME: use this persona facet for this run only (never saved).
    facet_override: ?[]const u8 = null,
    workdir_override: ?[]const u8 = null,
    /// Extra image files attached with -i/--image (paths as given).
    images: []const []const u8 = &.{},
    /// --max-cost USD; overrides the stored budget for this run (null keeps it).
    max_cost_override: ?f64 = null,
    /// Ignore the project's instruction file for this run.
    no_project: bool = false,
    /// --rm NAME: delete a session instead of running one.
    rm: ?[]const u8 = null,
};

const Agent = struct {
    alloc: std.mem.Allocator,
    io: Io,
    paths: Paths,
    cfg: Config,
    meta: Meta,
    /// Start of the current run; meta.t0 is the session birth.
    run_t0: i64 = 0,
    items: std.json.Array,
    /// Arena that owns all transcript json values (loaded + built).
    ta: *std.heap.ArenaAllocator,
    /// The workdir as it was when the current task started, so the result file
    /// can say what the task changed. Null when reporting is off.
    changes_before: ?changes.Snapshot = null,
    changes_root: []const u8 = "",
    /// One report per task, however many times a result file is written.
    changes_reported: bool = false,
};

/// Load transcript.json into ag.items (owned by the arena).
fn loadTranscript(ag: *Agent) !void {
    const a = ag.ta.allocator();
    const raw = Io.Dir.cwd().readFileAlloc(ag.io, ag.paths.transcript, ag.alloc, .limited(1 << 30)) catch |err| switch (err) {
        error.FileNotFound => return error.FileNotFound,
        else => return err,
    };
    defer ag.alloc.free(raw);
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{}) catch return error.BadTranscript;
    if (root != .object) return error.BadTranscript;
    switch (session.classifyVersion(root.object)) {
        .future => return error.UnsupportedSessionFormat,
        .invalid => return error.BadTranscript,
        else => {},
    }
    const items_v = root.object.get("items") orelse return error.BadTranscript;
    if (items_v != .array) return error.BadTranscript;
    ag.items = items_v.array;
}

fn pushUserItem(ag: *Agent, text: []const u8) !void {
    const a = ag.ta.allocator();
    var om: std.json.ObjectMap = .{};
    try om.put(a, "role", .{ .string = "user" });
    try om.put(a, "content", .{ .string = try a.dupe(u8, text) });
    try ag.items.append(.{ .object = om });
}

fn bodyHasImage(body: []const u8) bool {
    const needle = "image";
    if (body.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= body.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(body[i .. i + needle.len], needle)) return true;
    }
    return false;
}

const IMAGE_REMOVED_TEXT = "[harness] an attached image was removed because the API rejected it as invalid image data]";
const IMAGE_EXTS = [_][]const u8{ ".png", ".jpg", ".jpeg", ".gif", ".webp" };

fn imageMime(data: []const u8) ?[]const u8 {
    if (data.len >= 8 and std.mem.eql(u8, data[0..8], "\x89PNG\r\n\x1a\n")) return "image/png";
    if (data.len >= 6 and (std.mem.eql(u8, data[0..6], "GIF87a") or std.mem.eql(u8, data[0..6], "GIF89a"))) return "image/gif";
    if (data.len >= 3 and data[0] == 0xff and data[1] == 0xd8 and data[2] == 0xff) return "image/jpeg";
    if (data.len >= 12 and std.mem.eql(u8, data[0..4], "RIFF") and std.mem.eql(u8, data[8..12], "WEBP")) return "image/webp";
    return null;
}

fn hasImageExt(path: []const u8) bool {
    for (IMAGE_EXTS) |ext| {
        if (path.len >= ext.len and std.ascii.eqlIgnoreCase(path[path.len - ext.len ..], ext)) return true;
    }
    return false;
}

/// FreeHand find_images: image files named in the message text (quoted, or
/// bare tokens ending in an image extension). Paths resolve against the
/// working directory; -i/--image paths are passed explicitly.
fn scanPromptImages(a: std.mem.Allocator, text: []const u8, out: *std.ArrayListUnmanaged([]const u8)) !void {
    var it = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (it.next()) |tok_raw| {
        var tok = tok_raw;
        if (tok.len >= 2 and (tok[0] == '\'' or tok[0] == '"') and tok[tok.len - 1] == tok[0]) {
            tok = tok[1 .. tok.len - 1];
        } else if (tok.len >= 2 and (tok[0] == '\'' or tok[0] == '"')) {
            tok = tok[1..];
        }
        while (tok.len > 1) {
            const last = tok[tok.len - 1];
            if (last == '.' or last == ',' or last == ';' or last == ':' or last == ')' or last == '!' or last == '?') {
                tok = tok[0 .. tok.len - 1];
            } else break;
        }
        if (!hasImageExt(tok)) continue;
        if (std.mem.startsWith(u8, tok, "http://") or std.mem.startsWith(u8, tok, "https://")) continue;
        var path: std.ArrayListUnmanaged(u8) = .empty;
        var k: usize = 0;
        while (k < tok.len) : (k += 1) {
            if (tok[k] == '\\' and k + 1 < tok.len) k += 1;
            try path.append(a, tok[k]);
        }
        var dup = false;
        for (out.items) |p| {
            if (std.mem.eql(u8, p, path.items)) dup = true;
        }
        if (!dup) try out.append(a, path.items);
    }
}

/// One image part (FreeHand image_part): a provider-neutral input_image part
/// with a data: URL, or a problem note pushed as its own user item.
const ImageSize = struct { w: u32, h: u32 };

/// Read pixel dimensions straight from the file header, without decoding. That is
/// enough to decide whether an image is worth resizing before it costs vision
/// tokens, and it keeps the dependency surface at zero.
fn imageSize(data: []const u8) ?ImageSize {
    if (data.len >= 24 and std.mem.eql(u8, data[0..8], "\x89PNG\r\n\x1a\n")) {
        return .{ .w = std.mem.readInt(u32, data[16..20], .big), .h = std.mem.readInt(u32, data[20..24], .big) };
    }
    if (data.len >= 10 and (std.mem.eql(u8, data[0..6], "GIF87a") or std.mem.eql(u8, data[0..6], "GIF89a"))) {
        return .{ .w = std.mem.readInt(u16, data[6..8], .little), .h = std.mem.readInt(u16, data[8..10], .little) };
    }
    if (data.len >= 30 and std.mem.eql(u8, data[0..4], "RIFF") and std.mem.eql(u8, data[8..12], "WEBP") and
        std.mem.eql(u8, data[12..16], "VP8X"))
    {
        const w = @as(u32, data[24]) | (@as(u32, data[25]) << 8) | (@as(u32, data[26]) << 16);
        const h = @as(u32, data[27]) | (@as(u32, data[28]) << 8) | (@as(u32, data[29]) << 16);
        return .{ .w = w + 1, .h = h + 1 };
    }
    if (data.len >= 4 and data[0] == 0xff and data[1] == 0xd8) {
        var i: usize = 2;
        while (i + 9 < data.len) {
            if (data[i] != 0xff) {
                i += 1;
                continue;
            }
            const marker = data[i + 1];
            if (marker == 0xd8 or marker == 0x01 or (marker >= 0xd0 and marker <= 0xd7)) {
                i += 2;
                continue;
            }
            const len = std.mem.readInt(u16, data[i + 2 ..][0..2], .big);
            if (marker >= 0xc0 and marker <= 0xcf and marker != 0xc4 and marker != 0xc8 and marker != 0xcc) {
                const h = std.mem.readInt(u16, data[i + 5 ..][0..2], .big);
                const w = std.mem.readInt(u16, data[i + 7 ..][0..2], .big);
                return .{ .w = w, .h = h };
            }
            i += 2 + len;
        }
        return null;
    }
    return null;
}

fn runQuiet(ag: *Agent, argv: []const []const u8) bool {
    var child = std.process.spawn(ag.io, .{
        .argv = argv,
        .environ_map = null,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return false;
    const term = child.wait(ag.io) catch return false;
    return term == .exited and term.exited == 0;
}

/// Shrink an oversized image with whatever the platform already has (sips on
/// macOS, ImageMagick elsewhere). No image codec is linked into zaif, and when no
/// tool exists the original is sent unchanged.
fn resizeImage(ag: *Agent, path: []const u8, max_pixels: usize) !?[]const u8 {
    const a = ag.ta.allocator();
    const side: u32 = @intFromFloat(@sqrt(@as(f64, @floatFromInt(max_pixels))));
    var side_buf: [16]u8 = undefined;
    const side_s = try std.fmt.bufPrint(&side_buf, "{d}", .{side});
    var box_buf: [32]u8 = undefined;
    const box_s = try std.fmt.bufPrint(&box_buf, "{d}x{d}", .{ side, side });
    const out = try std.fmt.allocPrint(a, "{s}/resized-{s}", .{ ag.paths.log_dir, std.fs.path.basename(path) });

    if (bash_tool.resolveExecutable(ag.alloc, ag.io, "sips", null) catch null) |exe| {
        defer ag.alloc.free(exe);
        const argv = [_][]const u8{ exe, "-Z", side_s, path, "--out", out };
        if (runQuiet(ag, &argv)) return out;
    }
    if (bash_tool.resolveExecutable(ag.alloc, ag.io, "magick", null) catch null) |exe| {
        defer ag.alloc.free(exe);
        const argv = [_][]const u8{ exe, path, "-resize", box_s, out };
        if (runQuiet(ag, &argv)) return out;
    }
    return null;
}

fn attachImage(ag: *Agent, path: []const u8) !?std.json.Value {
    const a = ag.ta.allocator();
    const data = Io.Dir.cwd().readFileAlloc(ag.io, path, a, .limited(4_000_001)) catch {
        try pushUserItem(ag, try std.fmt.allocPrint(a, "[harness] {s} was not attached (cannot be read)", .{path}));
        return null;
    };
    if (data.len > 4_000_000) {
        try pushUserItem(ag, try std.fmt.allocPrint(a, "[harness] {s} was not attached (too large: {d} bytes)", .{ path, data.len }));
        return null;
    }
    const mime = imageMime(data) orelse {
        try pushUserItem(ag, try std.fmt.allocPrint(a, "[harness] {s} was not attached (not a valid image)", .{path}));
        return null;
    };

    // Large images are pure token cost: shrink before attaching when the config
    // says the pixel budget is lower than the file.
    var payload: []const u8 = data;
    var payload_mime: []const u8 = mime;
    if (ag.cfg.image_max_pixels > 0) {
        if (imageSize(data)) |size| {
            const pixels = @as(usize, size.w) * @as(usize, size.h);
            if (pixels > ag.cfg.image_max_pixels) {
                if (try resizeImage(ag, path, ag.cfg.image_max_pixels)) |resized| {
                    const shrunk = Io.Dir.cwd().readFileAlloc(ag.io, resized, a, .limited(4_000_001)) catch null;
                    if (shrunk) |rd| {
                        if (imageMime(rd)) |new_mime| {
                            payload = rd;
                            payload_mime = new_mime;
                            if (imageSize(rd)) |after| {
                                try pushUserItem(ag, try std.fmt.allocPrint(a, "[harness] {s} resized from {d}x{d} to {d}x{d} (image_max_pixels)", .{ path, size.w, size.h, after.w, after.h }));
                            }
                        }
                    }
                } else {
                    try pushUserItem(ag, try std.fmt.allocPrint(a, "[harness] {s} is {d}x{d} and no image tool is installed to shrink it; sending as is", .{ path, size.w, size.h }));
                }
            }
        }
    }
    const enc = std.base64.standard.Encoder;
    const b64 = try a.alloc(u8, enc.calcSize(payload.len));
    _ = enc.encode(b64, payload);
    var om: std.json.ObjectMap = .{};
    try om.put(a, "type", .{ .string = "input_image" });
    try om.put(a, "image_url", .{ .string = try std.fmt.allocPrint(a, "data:{s};base64,{s}", .{ payload_mime, b64 }) });
    try om.put(a, "detail", .{ .string = "auto" });
    return .{ .object = om };
}

/// pushUserItem with image attachment: the prompt text plus every image file
/// named in it (and the -i/--image paths) becomes an array-content user item
/// of input_text + input_image parts.
fn pushUserItemWithImages(ag: *Agent, alloc: std.mem.Allocator, prompt: []const u8, extra: []const []const u8) !void {
    _ = alloc;
    const a = ag.ta.allocator();
    var paths: std.ArrayListUnmanaged([]const u8) = .empty;
    for (extra) |p| {
        var dup = false;
        for (paths.items) |q| {
            if (std.mem.eql(u8, p, q)) dup = true;
        }
        if (!dup) try paths.append(a, try a.dupe(u8, p));
    }
    try scanPromptImages(a, prompt, &paths);

    if (paths.items.len == 0) {
        try pushUserItem(ag, prompt);
        return;
    }
    var content = std.json.Array.init(a);
    try content.append(blk: {
        var tom: std.json.ObjectMap = .{};
        try tom.put(a, "type", .{ .string = "input_text" });
        try tom.put(a, "text", .{ .string = try a.dupe(u8, prompt) });
        break :blk .{ .object = tom };
    });
    for (paths.items) |p| {
        if (try attachImage(ag, p)) |part| try content.append(part);
    }
    var om: std.json.ObjectMap = .{};
    try om.put(a, "role", .{ .string = "user" });
    try om.put(a, "content", .{ .array = content });
    try ag.items.append(.{ .object = om });
}

/// FreeHand strip_images: replace every image part in the transcript with the
/// removal note; returns how many were removed.
fn stripImages(ag: *Agent) !u32 {
    var removed: u32 = 0;
    for (ag.items.items) |*it| {
        if (it.* != .object) continue;
        const cv = it.object.get("content") orelse continue;
        if (cv != .array) continue;
        for (cv.array.items) |*part| {
            if (part.* != .object) continue;
            const t = part.object.get("type") orelse continue;
            const is_img = switch (t) {
                .string => |s| std.mem.eql(u8, s, "input_image") or std.mem.eql(u8, s, "image_url") or std.mem.eql(u8, s, "image"),
                else => false,
            };
            if (!is_img) continue;
            var nom: std.json.ObjectMap = .{};
            try nom.put(ag.ta.allocator(), "type", .{ .string = "input_text" });
            try nom.put(ag.ta.allocator(), "text", .{ .string = IMAGE_REMOVED_TEXT });
            part.* = .{ .object = nom };
            removed += 1;
        }
    }
    return removed;
}

fn flushNotes(ag: *Agent, alloc: std.mem.Allocator, notes: *std.ArrayListUnmanaged([]const u8)) !void {
    for (notes.items) |n| {
        try pushUserItem(ag, n);
        alloc.free(n);
    }
    notes.clearRetainingCapacity();
}

fn saveTranscript(ag: *Agent, alloc: std.mem.Allocator, io: Io) !void {
    var wrapper_om: std.json.ObjectMap = .{};
    try wrapper_om.put(ag.ta.allocator(), "version", .{ .integer = session.format_version });
    try wrapper_om.put(ag.ta.allocator(), "items", .{ .array = ag.items });
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    try std.json.Stringify.value(std.json.Value{ .object = wrapper_om }, .{ .whitespace = .indent_1 }, &aw.writer);
    try aw.writer.writeAll("\n");
    const raw = aw.written();

    const tmp_path = try std.fmt.allocPrint(alloc, "{s}.tmp", .{ag.paths.transcript});
    defer alloc.free(tmp_path);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp_path, .data = raw, .flags = .{ .permissions = config.file_permissions } });
    try Io.Dir.renameAbsolute(tmp_path, ag.paths.transcript, io);

    if (ag.meta.transcript_sha.len > 0) alloc.free(ag.meta.transcript_sha);
    ag.meta.transcript_sha = try sha256Hex(alloc, raw);
    ag.meta.saved_len = ag.items.items.len;
    // last_good copy, only when no unadopted edit is pending.
    if (!ag.meta.transcript_edit_pending) {
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = ag.paths.last_good, .data = raw, .flags = .{ .permissions = config.file_permissions } });
    }
}

/// FreeHand load_transcript_if_edited: when transcript.json on disk no longer
/// matches the sha we last wrote, adopt the edit: disk items ++ our unsaved
/// tail. Requires meta.transcript_sha and meta.saved_len.
fn adoptEditedTranscript(ag: *Agent, alloc: std.mem.Allocator, notes: *std.ArrayListUnmanaged([]const u8)) !void {
    if (ag.meta.transcript_sha.len == 0) return;
    const raw = Io.Dir.cwd().readFileAlloc(ag.io, ag.paths.transcript, alloc, .limited(1 << 30)) catch return;
    defer alloc.free(raw);
    const disk_sha = try sha256Hex(alloc, raw);
    defer alloc.free(disk_sha);
    if (std.mem.eql(u8, disk_sha, ag.meta.transcript_sha)) return;

    const a = ag.ta.allocator();
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{}) catch {
        stderrPrint("zaif: transcript.json edit is not valid JSON; ignoring\n", .{});
        return;
    };
    if (root != .object) return;
    switch (session.classifyVersion(root.object)) {
        .future => {
            stderrPrint("zaif: transcript.json edit is from a newer format; ignoring\n", .{});
            return;
        },
        .invalid => return,
        else => {},
    }
    const items_v = root.object.get("items") orelse return;
    if (items_v != .array) return;

    const before = ag.items.items.len;
    // New agent-owned array: disk items ++ tail beyond saved_len.
    var merged = std.json.Array.init(a);
    for (items_v.array.items) |it| try merged.append(it);
    if (ag.meta.saved_len < ag.items.items.len) {
        for (ag.items.items[ag.meta.saved_len..]) |it| try merged.append(it);
    }
    ag.items = merged;
    ag.meta.transcript_edits += 1;
    ag.meta.transcript_edit_pending = true;
    ag.meta.saved_len = merged.items.len;
    const note = try std.fmt.allocPrint(alloc, "[harness] loaded your edited transcript.json ({d} -> {d} items).", .{ before, merged.items.len });
    try notes.append(alloc, note);
}

fn writeResult(alloc: std.mem.Allocator, io: Io, path: []const u8, content: []const u8, ag: *Agent) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var aw: std.Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    try w.writeAll(content);
    if (content.len == 0 or content[content.len - 1] != '\n') try w.writeAll("\n");
    try w.writeAll(try reportChanges(a, io, ag));
    const elapsed_min = @as(f64, @floatFromInt(nowMs() - ag.run_t0)) / 60_000.0;
    var sbuf: [512]u8 = undefined;
    const line = meter.statusLine(&sbuf, ag.meta.turn, ag.meta.last_context_tokens, ag.meta.input_tokens, ag.meta.cached_tokens, ag.meta.output_tokens, ag.meta.cost_usd, ag.meta.cost_known, elapsed_min);
    try w.writeAll("\n");
    try w.writeAll(line);
    try w.writeAll("\n");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = aw.written(), .flags = .{ .permissions = config.file_permissions } });
}

/// How many paths the "Files changed" section lists before it says "and N more".
const CHANGES_LINES = 40;

/// One section for result.md: what the task changed in the working directory.
/// Empty when nothing changed or reporting is off. Runs once per task, so a
/// failure path that writes a second result file does not walk the tree again.
fn reportChanges(alloc: std.mem.Allocator, io: Io, ag: *Agent) ![]const u8 {
    if (ag.changes_reported) return "";
    ag.changes_reported = true;
    if (ag.changes_before == null) return "";
    var after = changes.take(alloc, io, ag.changes_root, changes.MAX_ENTRIES);
    if (ag.changes_before.?.failed or after.failed) return "";
    const d = try changes.diff(alloc, &ag.changes_before.?, &after);
    stderrPrint("zaif: {s}\n", .{try changes.summary(alloc, d)});
    return try changes.render(alloc, d, CHANGES_LINES);
}

/// Replace long tool outputs that sit before the last N assistant turns with a
/// one-line note. The transcript on disk keeps everything (the model can still
/// read or edit it); only the request payload shrinks, which is where the money
/// goes in a long run. 0 turns means off.
const ELIDE_MIN_CHARS = 400;
const ELIDE_HEAD = 400;
const ELIDE_TAIL = 300;

/// Keep the head and tail of an old output: the model usually needs the shape of
/// it, not every line, and a placeholder with no content only makes it re-run the
/// command.
fn elidedText(alloc: std.mem.Allocator, text: []const u8) ![]const u8 {
    const head = @min(text.len, ELIDE_HEAD);
    const tail = @min(text.len - head, ELIDE_TAIL);
    return try std.fmt.allocPrint(alloc, "{s}\n[harness] {d} chars elided to save context; re-run the command if you need the middle.\n{s}", .{
        text[0..head],
        text.len - head - tail,
        text[text.len - tail ..],
    });
}

fn itemRole(value: std.json.Value) ?[]const u8 {
    if (value != .object) return null;
    const v = value.object.get("role") orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn compactItems(alloc: std.mem.Allocator, items: std.json.Array, keep_turns: u32) !std.json.Array {
    var assistant_total: usize = 0;
    for (items.items) |it| {
        if (itemRole(it)) |role| {
            if (std.mem.eql(u8, role, "assistant")) assistant_total += 1;
        }
    }
    if (assistant_total <= keep_turns) return items;
    const cutoff = assistant_total - keep_turns;
    var out = std.json.Array.init(alloc);
    var seen: usize = 0;
    for (items.items) |it| {
        const role = itemRole(it) orelse "";
        if (std.mem.eql(u8, role, "assistant")) seen += 1;
        const old = seen <= cutoff;
        if (old and std.mem.eql(u8, role, "tool")) {
            const content = it.object.get("content") orelse {
                try out.append(it);
                continue;
            };
            const text = switch (content) {
                .string => |s| s,
                else => "",
            };
            if (text.len <= ELIDE_MIN_CHARS) {
                try out.append(it);
                continue;
            }
            var om: std.json.ObjectMap = .{};
            try om.put(alloc, "role", .{ .string = "tool" });
            if (it.object.get("tool_call_id")) |id| try om.put(alloc, "tool_call_id", id);
            try om.put(alloc, "content", .{ .string = try elidedText(alloc, text) });
            try out.append(.{ .object = om });
            continue;
        }
        try out.append(it);
    }
    return out;
}

fn countRole(items: std.json.Array, name: []const u8) usize {
    var n: usize = 0;
    for (items.items) |it| {
        if (itemRole(it)) |r| {
            if (std.mem.eql(u8, r, name)) n += 1;
        }
    }
    return n;
}

/// Does this rejection body say the request was longer than the model's context
/// window? The wording differs per provider ("maximum context length is 8192
/// tokens", "prompt is too long"), so the check looks for the theme rather than
/// one phrasing.
fn looksLikeContextOverflow(body: []const u8) bool {
    if (!provider.containsIgnoreCase(body, "context") and
        !provider.containsIgnoreCase(body, "prompt is too long")) return false;
    return provider.containsIgnoreCase(body, "length") or
        provider.containsIgnoreCase(body, "window") or
        provider.containsIgnoreCase(body, "too long") or
        provider.containsIgnoreCase(body, "tokens");
}

/// How many user messages to keep: half of them, at least two, so an overflow
/// near the start of a session does not throw away the task itself.
fn keepUserOnOverflow(user_total: usize) usize {
    return @max(@as(usize, 2), user_total / 2);
}

/// Put the note in front of the first kept user message rather than adding an
/// item of its own: provider APIs want user and assistant turns to alternate,
/// and the kept message keeps its images when the content is a part list.
fn prefixNote(alloc: std.mem.Allocator, item: *std.json.Value, note: []const u8) !void {
    if (item.* != .object) return;
    const content = item.object.get("content") orelse {
        try item.object.put(alloc, "content", .{ .string = note });
        return;
    };
    switch (content) {
        .string => |s| {
            const text = if (s.len == 0) note else try std.fmt.allocPrint(alloc, "{s}\n\n{s}", .{ note, s });
            try item.object.put(alloc, "content", .{ .string = text });
        },
        .array => |arr| {
            var parts = std.json.Array.init(alloc);
            var om: std.json.ObjectMap = .{};
            try om.put(alloc, "type", .{ .string = "input_text" });
            try om.put(alloc, "text", .{ .string = note });
            try parts.append(.{ .object = om });
            for (arr.items) |p| try parts.append(p);
            try item.object.put(alloc, "content", .{ .array = parts });
        },
        else => {},
    }
}

/// Keep the newest keep_user messages and everything after the earliest kept
/// one, so the cut lands on a user boundary and no tool result loses the
/// tool_call that produced it.
fn trimOldTurns(alloc: std.mem.Allocator, items: std.json.Array, keep_user: usize, note: []const u8) !std.json.Array {
    const user_total = countRole(items, "user");
    if (user_total <= keep_user) return items;
    const cut_before = user_total - keep_user + 1; // 1-based index of the first kept
    var seen: usize = 0;
    var start: usize = 0;
    for (items.items, 0..) |it, i| {
        if (itemRole(it)) |r| {
            if (std.mem.eql(u8, r, "user")) {
                seen += 1;
                if (seen == cut_before) {
                    start = i;
                    break;
                }
            }
        }
    }
    var out = std.json.Array.init(alloc);
    var first = items.items[start];
    try prefixNote(alloc, &first, note);
    try out.append(first);
    for (items.items[start + 1 ..]) |it| try out.append(it);
    return out;
}

/// Shrink an oversized payload and retry. Returns how many items were dropped,
/// 0 when this is not a context overflow or there is nothing left to drop.
fn shrinkForContextOverflow(alloc: std.mem.Allocator, io: Io, ag: *Agent, paths: Paths, body: []const u8, attempts: u32) !usize {
    if (attempts >= 2) return 0;
    if (!looksLikeContextOverflow(body)) return 0;
    const user_total = countRole(ag.items, "user");
    const keep = keepUserOnOverflow(user_total);
    if (user_total <= keep) return 0;

    // The transcript on disk is the model's memory: dropping lines from it is
    // the one edit it cannot take back itself, so keep a copy first.
    const backup = try std.fmt.allocPrint(alloc, "{s}/state/trim-{d}.json", .{ paths.dir, ag.meta.turn });
    if (Io.Dir.cwd().readFileAlloc(io, paths.transcript, alloc, .limited(1 << 30))) |raw| {
        Io.Dir.cwd().writeFile(io, .{ .sub_path = backup, .data = raw, .flags = .{ .permissions = config.file_permissions } }) catch {};
    } else |_| {}

    const note = try std.fmt.allocPrint(alloc, "[harness] the request was longer than this model's context window, so the oldest messages were dropped from it (a copy is at state/trim-{d}.json).", .{ag.meta.turn});
    const old_len = ag.items.items.len;
    // The trimmed array becomes the transcript, so it belongs to the transcript
    // arena: ordinary allocator memory would leak and the next append would mix
    // two owners.
    ag.items = try trimOldTurns(ag.ta.allocator(), ag.items, keep, note);
    const dropped = old_len - ag.items.items.len;
    try saveTranscript(ag, alloc, io);
    stderrPrint("zaif: the model refused the request as too long; dropped {d} of {d} messages and retrying (copy: {s})\n", .{ dropped, old_len, backup });
    return dropped;
}

/// Written when a run ends without a final answer, so a truncated or failed run
/// still leaves a result file that says why (and carries the meter line).
fn writeFailureResult(alloc: std.mem.Allocator, io: Io, path: []const u8, reason: []const u8, ag: *Agent) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const elapsed_min = @as(f64, @floatFromInt(nowMs() - ag.run_t0)) / 60_000.0;
    var sbuf: [512]u8 = undefined;
    const line = meter.statusLine(&sbuf, ag.meta.turn, ag.meta.last_context_tokens, ag.meta.input_tokens, ag.meta.cached_tokens, ag.meta.output_tokens, ag.meta.cost_usd, ag.meta.cost_known, elapsed_min);
    const extra = try reportChanges(a, io, ag);
    const content = try std.fmt.allocPrint(a, "[zaif] no final answer: {s}\n{s}\n{s}\n", .{ reason, extra, line });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = content, .flags = .{ .permissions = config.file_permissions } });
}

const Ctx = struct {
    alloc: std.mem.Allocator,
    io: Io,
    paths: Paths,
    cfg: *Config,
    ag: *Agent,
    api_key: []const u8,
    system_prompt: []const u8,
    /// The prompt around the persona/memory blocks: the fixed rules and
    /// tools note (lead), and the project instructions (tail). Kept so that
    /// a REPL /facet can rebuild the middle without redoing the rest.
    prompt_lead: []const u8,
    prompt_tail: []const u8,
    /// The facet config.json should keep on a REPL save. A --facet override
    /// is per-run and never lands here until /facet names a new facet.
    stored_facet: ?[]const u8,
    escalation: []const u8,
    title_fn: ?TitleFn = null,
    title_ctx: ?*anyopaque = null,
    model_slug: []const u8,
    session_name: []const u8,
    workdir: []const u8,
    environ: *std.process.Environ.Map,
    seq: u32 = 0,
    headless: bool = true,
    /// Instruction-source paths the guard saw change during the latest task.
    /// Set by finishGuardTask before runTask returns; recordLifeLog reads it.
    guard_changes: []const []const u8 = &.{},
};

const TaskResult = union(enum) {
    done,
    max_turns,
    failed,
};

/// Compaction is a pressure valve, not a schedule: it runs once the last
/// request already used more than compact_over_tokens, or more than
/// compact_at_window_fraction of the context window, so short runs are never
/// touched and the cost of eliding is paid only where context is the problem.
/// Either trigger at 0 turns that trigger off; an unknown window disables the
/// share trigger.
fn shouldCompact(cfg: Config, context_tokens: i64, window: usize) bool {
    if (context_tokens <= 0) return false;
    if (cfg.compact_over_tokens != 0 and context_tokens > @as(i64, @intCast(cfg.compact_over_tokens))) return true;
    if (cfg.compact_at_window_fraction > 0 and window > 0) {
        const threshold = @as(f64, @floatFromInt(window)) * cfg.compact_at_window_fraction;
        return @as(f64, @floatFromInt(context_tokens)) > threshold;
    }
    return false;
}

/// The part of a tool result that says something: everything but the trailing
/// "[exit N, 0.1s]" line, whose duration wobbles between runs and would make
/// two identical outputs look different to the repeat guard.
fn stableOutput(text: []const u8) []const u8 {
    if (std.mem.startsWith(u8, text, "[exit ")) return "";
    if (std.mem.lastIndexOf(u8, text, "\n[exit ")) |i| return text[0..i];
    return text;
}

/// How much context this session is assumed to have: the configured number,
/// else what the model's name implies. Null means "no opinion", which keeps
/// the headroom warning quiet for models we know nothing about.
fn contextWindow(cfg: Config) ?usize {
    if (cfg.context_window > 0) return cfg.context_window;
    const guess = context.windowFor(cfg.model);
    if (guess == 0) return null;
    return guess;
}

/// One task: the FreeHand multi-turn loop (model call -> tool execution ->
/// meter note -> save) until the model replies without calling any tool.
/// Prints the final reply and the meter line itself; returns the outcome.
fn runTask(ctx: *Ctx) !TaskResult {
    const alloc = ctx.alloc;
    const io = ctx.io;
    const paths = ctx.paths;
    const api_key = ctx.api_key;
    const system_prompt = ctx.system_prompt;
    const model_slug = ctx.model_slug;
    const workdir = ctx.workdir;
    const ag = ctx.ag;
    const cfg = ctx.cfg.*;
    const a = ag.ta.allocator();

    var notes: std.ArrayListUnmanaged([]const u8) = .empty;
    defer notes.deinit(alloc);

    // A press at the idle prompt is not meant for the task that follows: the
    // flag starts clean, and anything set from here on stops this run.
    interrupt.clear();

    // What the task changed is the first question a person asks of a run that
    // touched the tree, and a stat walk is cheap. The old snapshot belongs to the
    // previous task, so it goes before the new one is taken.
    if (ag.changes_before) |*old| {
        changes.deinit(old, a);
        ag.changes_before = null;
    }
    ag.changes_reported = false;
    ag.changes_root = workdir;
    if (cfg.report_changes) ag.changes_before = changes.take(a, io, workdir, changes.MAX_ENTRIES);

    // The instruction guard: snapshot the files that shape the prompt before
    // the loop, then poll after every bash call and at the end of the task. It
    // is a detector: a warning never stops the loop.
    ctx.guard_changes = &.{};
    var guard_tracker: ?guard.Tracker = null;
    if (cfg.guard_instructions) {
        guard_tracker = guard.Tracker.init(alloc, io, paths.base, paths.dir, cfg, workdir) catch |err| blk: {
            stderrPrint("zaif: the instruction guard could not take a snapshot: {s}\n", .{@errorName(err)});
            break :blk null;
        };
    }
    var guard_reported: usize = 0;
    defer if (guard_tracker) |*gt| finishGuardTask(ctx, gt, &guard_reported);

    var empty_replies: u32 = 0;
    var image_strips: u32 = 0;
    var context_trims: u32 = 0;
    var context_warned = false;
    // A model that runs the same command and reads the same answer is not
    // making progress; this catches the loop before it spends the budget.
    var last_sig: ?[]const u8 = null;
    var repeat_run: u32 = 0;
    var seq: u32 = ctx.seq;
    ag.run_t0 = nowMs();
    defer ctx.seq = seq;

    var failed_cmds: std.ArrayListUnmanaged([]const u8) = .empty;
    defer failed_cmds.deinit(alloc);
    var escalated = false;

    // ---- main loop
    while (ag.meta.turn < cfg.max_turns) {
        // The budget is checked before the next request, so the transcript ends
        // with the previous tool result: raising the limit resumes exactly where
        // the run stopped instead of paying for a half-answered turn.
        if (cfg.max_cost_usd > 0 and ag.meta.cost_known and ag.meta.cost_usd >= cfg.max_cost_usd) {
            const reason = try std.fmt.allocPrint(alloc, "cost budget reached: ${d:.4} of ${d:.4}; raise it with --max-cost or /budget", .{ ag.meta.cost_usd, cfg.max_cost_usd });
            stderrPrint("zaif: {s}\n", .{reason});
            try writeFailureResult(alloc, io, paths.result, reason, ag);
            try saveMeta(alloc, io, paths.meta, ag.meta);
            return .failed;
        }

        // Ctrl+C stops between turns, where the transcript ends with the tool
        // result the last command produced, so the same task continues from here.
        if (interrupt.requested()) {
            const reason = "interrupted (Ctrl+C); run the same task again to continue";
            stderrPrint("zaif: {s}\n", .{reason});
            try writeFailureResult(alloc, io, paths.result, reason, ag);
            try saveMeta(alloc, io, paths.meta, ag.meta);
            return .failed;
        }

        // Adopt an externally edited transcript, flush notes, save.
        try adoptEditedTranscript(ag, alloc, &notes);
        try flushNotes(ag, alloc, &notes);
        try saveTranscript(ag, alloc, io);

        // A request that will not fit is cheaper to catch here than as a 400
        // from the provider: the estimate is rough, so only a clear overshoot is
        // reported, and only once per task.
        if (!context_warned) {
            if (contextWindow(cfg)) |window| {
                const est = context.requestTokens(ag.items, system_prompt);
                const pct = context.percentUsed(est, window);
                if (pct >= 85) {
                    context_warned = true;
                    stderrPrint("zaif: about {d} of {d} context tokens are in use ({d}%); /compact TOKENS prunes old tool output, and a new session starts clean\n", .{ est, window, pct });
                }
            }
        }

        // ---- call the model (with retries)
        var diag: provider.Diag = .{};
        var reply_opt: ?provider.Reply = null;
        var attempt: u32 = 0;
        while (true) {
            // The compacted view exists only while this request is in flight;
            // giving it its own arena keeps a long session from accumulating one
            // transcript copy per turn.
            var compact_arena = std.heap.ArenaAllocator.init(alloc);
            defer compact_arena.deinit();
            const req_items = if (shouldCompact(cfg, ag.meta.last_context_tokens, contextWindow(cfg) orelse 0))
                try compactItems(compact_arena.allocator(), ag.items, cfg.compact_after_turns)
            else
                ag.items;
            const call_opts: provider.CallOpts = .{
                .model = cfg.model,
                .api_base = cfg.api_base,
                .api_key = api_key,
                .system = system_prompt,
                .items = &.{ .array = req_items },
                .temperature = cfg.temperature,
                .max_tokens = cfg.max_tokens,
                .extra_headers = cfg.extra_headers,
            };
            // Track output from this attempt only, so a retry cannot be
            // started after the terminal already showed half an answer.
            stream_printed = false;
            const call_res: anyerror!provider.Reply = if (std.mem.eql(u8, cfg.provider, "anthropic"))
                anthropic.callStream(alloc, io, call_opts, &diag, aiOnDelta, null)
            else if (std.mem.eql(u8, cfg.provider, "queue"))
                queue.call(alloc, io, call_opts, &diag, cfg.queue_timeout_s)
            else
                provider.callStream(alloc, io, call_opts, &diag, aiOnDelta, null);
            if (call_res) |reply| {
                reply_opt = reply;
                break;
            } else |err| switch (err) {
                error.Api, error.Connection => {
                    // FreeHand: an API rejection of image data strips every
                    // image part and continues (up to three times).
                    if (err == error.Api and (diag.status == 400 or diag.status == 422) and
                        bodyHasImage(diag.body) and image_strips < 3)
                    {
                        image_strips += 1;
                        const removed = try stripImages(ag);
                        if (removed > 0) {
                            const strip_note = try std.fmt.allocPrint(alloc, "[harness] the API rejected the image(s); removed {d} image part(s), continuing.", .{removed});
                            try pushUserItem(ag, strip_note);
                            try saveTranscript(ag, alloc, io);
                            continue;
                        }
                    }
                    // A request longer than the context window fails every
                    // retry the same way: shrink the payload instead.
                    if (err == error.Api and (diag.status == 400 or diag.status == 413)) {
                        const dropped = try shrinkForContextOverflow(alloc, io, ag, paths, diag.body, context_trims);
                        if (dropped > 0) {
                            context_trims += 1;
                            continue;
                        }
                    }
                    const retryable = err == error.Connection or
                        diag.status == 408 or diag.status == 409 or diag.status == 429 or
                        diag.status == 500 or diag.status == 502 or diag.status == 503 or diag.status == 504;
                    if (retryable and stream_printed) {
                        // The reply is already half on screen; retrying would
                        // print it again from the top.
                        stderrPrint("zaif: the reply was interrupted after partial output; not retrying (it would be printed twice)\n", .{});
                    }
                    if (shouldRetryRequest(retryable, attempt, cfg.request_max_retries, stream_printed)) {
                        attempt += 1;
                        const delay_s: u64 = attempt;
                        stderrPrint("zaif: {s} (HTTP {d}); retry {d}/{d} in {d}s\n", .{
                            if (err == error.Connection) @as([]const u8, "connection error") else @as([]const u8, "api error"), diag.status, attempt, cfg.request_max_retries, delay_s,
                        });
                        try io.sleep(std.Io.Duration.fromSeconds(@intCast(delay_s)), .awake);
                        continue;
                    }
                    const reason = if (err == error.Api)
                        try std.fmt.allocPrint(alloc, "HTTP {d}: {s}", .{ diag.status, diag.body })
                    else
                        try std.fmt.allocPrint(alloc, "connection error: cannot reach {s}", .{cfg.api_base});
                    if (err == error.Api) {
                        stderrPrint("zaif: HTTP {d}: {s}\n", .{ diag.status, diag.body });
                    } else {
                        stderrPrint("zaif: connection error: cannot reach {s}\n", .{cfg.api_base});
                    }
                    try writeFailureResult(alloc, io, paths.result, reason, ag);
                    try saveMeta(alloc, io, paths.meta, ag.meta);
                    return .failed;
                },
                error.Interrupted => {
                    const reason = "interrupted (Ctrl+C); the request was dropped before it finished";
                    stderrPrint("zaif: {s}\n", .{reason});
                    try writeFailureResult(alloc, io, paths.result, reason, ag);
                    try saveMeta(alloc, io, paths.meta, ag.meta);
                    return .failed;
                },
                else => return err,
            }
        }
        var reply = reply_opt.?;
        defer reply.deinit();

        // Usage + cost.
        const u: meter.Usage = .{
            .input_tokens = reply.usage.input_tokens,
            .cached_tokens = reply.usage.cached_tokens,
            .output_tokens = reply.usage.output_tokens,
        };
        const uc = meter.costFor(model_slug, u, cfg.prices_usd_per_mtok);
        ag.meta.input_tokens += u.input_tokens;
        ag.meta.cached_tokens += u.cached_tokens;
        ag.meta.output_tokens += u.output_tokens;
        ag.meta.cost_usd += uc.cost_usd;
        if (!uc.cost_known) ag.meta.cost_known = false;
        ag.meta.last_context_tokens = @intCast(u.input_tokens);

        // Empty reply with no tool calls: retry without touching the transcript.
        if (reply.content.len == 0 and reply.tool_calls.len == 0) {
            empty_replies += 1;
            if (empty_replies <= 3) {
                try io.sleep(.{ .nanoseconds = 2 * std.time.ns_per_s }, .awake);
                continue;
            }
            stderrPrint("zaif: model returned an empty reply three times; giving up\n", .{});
            try writeFailureResult(alloc, io, paths.result, "the model returned an empty reply three times", ag);
            try saveMeta(alloc, io, paths.meta, ag.meta);
            return .failed;
        }
        empty_replies = 0;

        // Append the assistant item (copied into the transcript arena).
        {
            var om: std.json.ObjectMap = .{};
            try om.put(a, "role", .{ .string = "assistant" });
            try om.put(a, "content", .{ .string = try a.dupe(u8, reply.content) });
            if (reply.tool_calls.len > 0) {
                var tcs = std.json.Array.init(a);
                for (reply.tool_calls) |tc| {
                    var tc_om: std.json.ObjectMap = .{};
                    try tc_om.put(a, "id", .{ .string = try a.dupe(u8, tc.id) });
                    try tc_om.put(a, "type", .{ .string = "function" });
                    var fn_om: std.json.ObjectMap = .{};
                    try fn_om.put(a, "name", .{ .string = try a.dupe(u8, tc.name) });
                    try fn_om.put(a, "arguments", .{ .string = try a.dupe(u8, tc.arguments) });
                    try tc_om.put(a, "function", .{ .object = fn_om });
                    try tcs.append(.{ .object = tc_om });
                }
                try om.put(a, "tool_calls", .{ .array = tcs });
            }
            try ag.items.append(.{ .object = om });
        }
        ag.meta.turn += 1;
        ag.meta.tool_calls += @intCast(reply.tool_calls.len);

        // ---- execute tool calls
        for (reply.tool_calls) |tc| {
            var result_text: []const u8 = undefined;
            var description: []const u8 = "";
            var failed = false;
            var ran_cmd: ?[]const u8 = null;
            if (!std.mem.eql(u8, tc.name, "bash")) {
                result_text = try std.fmt.allocPrint(a, "[error] unknown tool \"{s}\" (only bash is available)", .{tc.name});
                failed = true;
            } else {
                const args = std.json.parseFromSliceLeaky(std.json.Value, a, tc.arguments, .{}) catch null;
                if (args == null or args.? != .object) {
                    result_text = "[error] invalid arguments: expected a JSON object with a \"command\" string";
                    failed = true;
                } else if (getStr(args.?.object, "command")) |cmd| blk2: {
                    if (getStr(args.?.object, "description")) |d| description = d;
                    var timeout_s: u32 = cfg.bash_timeout_s;
                    if (getInt(args.?.object, "timeout_s")) |n| {
                        if (n >= 1 and n <= 86400) timeout_s = @intCast(n);
                    }
                    ag.meta.bash_calls += 1;
                    seq += 1;
                    stderrPrint("[zaif] turn {d}: {s}\n", .{ ag.meta.turn, if (description.len > 0) description else cmd });
                    // Hook logs live beside the command's output, one directory
                    // per bash call, so their files cannot collide with outputs/.
                    const hook_log_dir = try std.fmt.allocPrint(alloc, "{s}/hooks/{d}", .{ paths.log_dir, seq });
                    defer alloc.free(hook_log_dir);
                    if (try hooks.runPre(alloc, io, cfg.hooks, .{
                        .command = cmd,
                        .workdir = workdir,
                        .session = ctx.session_name,
                        .base_env = ctx.environ,
                        .log_dir = hook_log_dir,
                    })) |blocked| {
                        // A pre_bash hook said no: the command never ran and its
                        // refusal is the tool result the model reads.
                        result_text = try a.dupe(u8, blocked);
                        alloc.free(blocked);
                        failed = true;
                        ran_cmd = cmd;
                        break :blk2;
                    }
                    const rr = bash_tool.run(alloc, io, .{
                        .command = cmd,
                        .timeout_s = timeout_s,
                        .workdir = workdir,
                        .log_dir = paths.log_dir,
                        .seq = seq,
                        .max_chars = cfg.tool_output_max_chars,
                        .environ = ctx.environ,
                        .sandbox = cfg.sandbox,
                        .sandbox_network = cfg.sandbox_network,
                    }) catch |err| {
                        result_text = try sandbox.failureText(a, err, cfg.sandbox);
                        failed = true;
                        break :blk2;
                    };
                    result_text = try a.dupe(u8, rr.text);
                    failed = rr.exit_code == null or rr.exit_code.? != 0;
                    if (interrupt.requested()) {
                        // Killed mid-flight: say so in the tool result, so a later
                        // resume does not read a truncated output as complete.
                        result_text = try std.fmt.allocPrint(a, "{s}\n[harness] the command was interrupted with Ctrl+C", .{result_text});
                        failed = true;
                    }
                    // post_bash hooks see the command's exit code and duration;
                    // their bounded output is appended to the tool result.
                    if (!interrupt.requested() and cfg.hooks.post_bash.len > 0) {
                        if (try hooks.runPost(alloc, io, cfg.hooks, .{
                            .command = cmd,
                            .workdir = workdir,
                            .session = ctx.session_name,
                            .base_env = ctx.environ,
                            .log_dir = hook_log_dir,
                            .exit_code = rr.exit_code,
                            .elapsed_ms = @intFromFloat(rr.duration_s * 1000.0),
                        })) |post_text| {
                            result_text = try std.fmt.allocPrint(a, "{s}\n{s}", .{ result_text, post_text });
                            alloc.free(post_text);
                        }
                    }
                    // The command registry counts which commands succeed across
                    // runs; a failure is said on stderr and the task goes on.
                    if (cfg.command_registry) {
                        registry.recordCommand(alloc, io, paths.base, cmd, registry.succeeded(rr.exit_code) and !interrupt.requested()) catch |err| {
                            stderrPrint("zaif: cannot update the command registry: {s}\n", .{@errorName(err)});
                        };
                    }
                    ran_cmd = cmd;
                    alloc.free(rr.text);
                    alloc.free(rr.outfile);
                } else {
                    result_text = "[error] invalid arguments: \"command\" (string) is required";
                    failed = true;
                }
            }
            if (guard_tracker) |*gt| reportGuardChanges(gt, &guard_reported);
            if (failed) {
                if (ran_cmd) |cmd| {
                    var seen = false;
                    for (failed_cmds.items) |prev| {
                        if (std.mem.eql(u8, prev, cmd)) seen = true;
                    }
                    if (!seen) try failed_cmds.append(alloc, try alloc.dupe(u8, cmd));
                    if (seen and !escalated and ctx.escalation.len > 0) {
                        result_text = try std.fmt.allocPrint(a, "{s}\n\n{s}", .{ result_text, ctx.escalation });
                        escalated = true;
                    }
                }
            }
            // Identical command, identical answer: nothing moved, and the
            // result itself is pure noise in the window. Say so in the result.
            if (cfg.repeat_guard > 0 and ran_cmd != null and !interrupt.requested()) {
                const sig = try std.fmt.allocPrint(alloc, "{s}\x1f{s}\x1f{s}", .{ tc.name, tc.arguments, stableOutput(result_text) });
                if (last_sig) |prev| {
                    if (std.mem.eql(u8, prev, sig)) {
                        repeat_run += 1;
                    } else {
                        repeat_run = 0;
                    }
                    alloc.free(prev);
                }
                last_sig = sig;
                if (repeat_run > 0) {
                    result_text = try std.fmt.allocPrint(a, "{s}\n[harness] this is the same command as the previous call and it produced the same output ({d} in a row); nothing has changed, so take a different step.", .{ result_text, repeat_run + 1 });
                }
            }
            var om: std.json.ObjectMap = .{};
            try om.put(a, "role", .{ .string = "tool" });
            try om.put(a, "tool_call_id", .{ .string = try a.dupe(u8, tc.id) });
            try om.put(a, "content", .{ .string = result_text });
            try ag.items.append(.{ .object = om });
        }

        // The guard above counted the run; once it is long enough the task
        // stops with the transcript intact, so a better prompt can resume it.
        if (cfg.repeat_guard > 0 and repeat_run + 1 >= cfg.repeat_guard) {
            const reason = try std.fmt.allocPrint(alloc, "the same command returned the same output {d} times in a row; stopped so the rest of the budget is not spent on a loop (repeat_guard in the config allows more)", .{repeat_run + 1});
            stderrPrint("zaif: {s}\n", .{reason});
            try saveTranscript(ag, alloc, io);
            try writeFailureResult(alloc, io, paths.result, reason, ag);
            try saveMeta(alloc, io, paths.meta, ag.meta);
            return .failed;
        }

        // Mid-turn transcript adoption (the model may edit while tools ran).
        try adoptEditedTranscript(ag, alloc, &notes);

        // Meter line.
        {
            const elapsed_min = @as(f64, @floatFromInt(nowMs() - ag.run_t0)) / 60_000.0;
            var sbuf: [512]u8 = undefined;
            const line = meter.statusLine(&sbuf, ag.meta.turn, ag.meta.last_context_tokens, ag.meta.input_tokens, ag.meta.cached_tokens, ag.meta.output_tokens, ag.meta.cost_usd, ag.meta.cost_known, elapsed_min);
            try notes.append(alloc, try alloc.dupe(u8, line));
            var tbuf: [64]u8 = undefined;
            const tline = meterTitle(&tbuf, ag.meta.turn, ag.meta.last_context_tokens, ag.meta.cost_usd, ag.meta.cost_known, false);
            pushPaneTitle(ctx, tline);
        }
        try flushNotes(ag, alloc, &notes);
        try saveTranscript(ag, alloc, io);
        try saveMeta(alloc, io, paths.meta, ag.meta);

        // Task finished when the model replied without calling any tool and
        // was not cut off by the context limit.
        if (reply.tool_calls.len == 0 and !std.mem.eql(u8, reply.finish_reason, "length")) {
            try writeResult(alloc, io, paths.result, reply.content, ag);
            if (!reply.streamed) stdoutWriteAll(reply.content);
            if (reply.content.len == 0 or reply.content[reply.content.len - 1] != '\n') stdoutWriteAll("\n");
            stdoutWriteAll("\n");
            const elapsed_min = @as(f64, @floatFromInt(nowMs() - ag.run_t0)) / 60_000.0;
            var sbuf: [512]u8 = undefined;
            const line = meter.statusLine(&sbuf, ag.meta.turn, ag.meta.last_context_tokens, ag.meta.input_tokens, ag.meta.cached_tokens, ag.meta.output_tokens, ag.meta.cost_usd, ag.meta.cost_known, elapsed_min);
            stdoutWriteAll(line);
            stdoutWriteAll("\n");
            {
                var tbuf: [64]u8 = undefined;
                const tline = meterTitle(&tbuf, ag.meta.turn, ag.meta.last_context_tokens, ag.meta.cost_usd, ag.meta.cost_known, true);
                pushPaneTitle(ctx, tline);
            }
            if (ctx.headless) {
                const tail = try std.fmt.allocPrint(alloc, "session: {s}\n", .{paths.dir});
                defer alloc.free(tail);
                stdoutWriteAll(tail);
            }
            return .done;
        }
    }

    stderrPrint("zaif: reached max_turns ({d}) without finishing\n", .{cfg.max_turns});
    try writeFailureResult(alloc, io, paths.result, "max_turns reached without a final answer", ag);
    try saveMeta(alloc, io, paths.meta, ag.meta);
    return .max_turns;
}

/// Save the REPL's session config with the facet the session had stored.
/// --facet is a per-run override, so other commands that persist config
/// (/model, /budget, ...) must not make it stick; /facet updates
/// ctx.stored_facet along with ctx.cfg.facet.
fn saveReplConfig(ctx: *Ctx) !void {
    var cfg = ctx.cfg.*;
    cfg.facet = ctx.stored_facet;
    try config.saveConfig(ctx.alloc, ctx.io, ctx.paths.config, cfg);
}

/// Interactive REPL over an existing session: `zaif` with no -p. Each line
/// is a new task in the same transcript; the model keeps all context.
fn runRepl(ctx: *Ctx) !u8 {
    const alloc = ctx.alloc;
    const io = ctx.io;
    const paths = ctx.paths;
    const ag = ctx.ag;

    // The meter line and /status measure from run_t0; without a task yet it would
    // otherwise read as "now minus the epoch".
    ag.run_t0 = nowMs();

    // Attach: a per-session local socket lets `zaif attach --session NAME` in
    // another terminal share this REPL's output and input. Only a REPL serves
    // it: a one-shot -p run has no socket. The session lock is untouched.
    const attach_srv: ?*attach.Server = attach.Server.start(alloc, io, paths.base, paths.dir) catch |err| blk: {
        stderrPrint("zaif: attach is unavailable: {s}\n", .{@errorName(err)});
        break :blk null;
    };
    if (attach_srv) |srv| attach.activate(srv);
    defer {
        attach.deactivate();
        if (attach_srv) |srv| srv.stop();
    }

    stderrPrint("zaif: interactive session {s} (commands: /model NAME, /facet [NAME], /status, /tokens [WINDOW], /tools, /compact TOKENS, /budget USD, /quit)\n", .{paths.dir});
    if (attach_srv != null) stderrPrint("zaif: attach from another terminal: zaif attach --session {s}\n", .{ctx.session_name});

    var stdin_buf: [8192]u8 = undefined;
    var fin = Io.File.stdin().readerStreaming(io, &stdin_buf);

    while (true) {
        stdoutWriteAll("zaif> ");
        var queued: ?[]u8 = null;
        const line_opt: ?[]const u8 = if (attach_srv) |srv| blk: {
            queued = srv.nextLine();
            break :blk queued;
        } else blk: {
            break :blk fin.interface.takeDelimiter('\n') catch |err| {
                stderrPrint("zaif: stdin read failed: {s}\n", .{@errorName(err)});
                return 0;
            };
        };
        defer if (queued) |q| alloc.free(q);
        const line = line_opt orelse {
            stdoutWriteAll("\n");
            return 0;
        };
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        if (std.mem.eql(u8, trimmed, "/quit") or std.mem.eql(u8, trimmed, "/exit") or std.mem.eql(u8, trimmed, "/q")) return 0;
        if (std.mem.startsWith(u8, trimmed, "/model")) {
            const arg = std.mem.trim(u8, trimmed["/model".len..], " \t");
            if (arg.len == 0) {
                stdoutWriteAll("model: ");
                stdoutWriteAll(ctx.cfg.model);
                stdoutWriteAll("\n");
                continue;
            }
            ctx.cfg.model = try alloc.dupe(u8, arg);
            try saveReplConfig(ctx);
            ctx.model_slug = try meter.baseModel(alloc, ctx.cfg.model);
            ag.meta.model = try alloc.dupe(u8, ctx.cfg.model);
            try saveMeta(alloc, io, paths.meta, ag.meta);
            stdoutWriteAll("model switched, persisted\n");
            continue;
        }
        if (std.mem.startsWith(u8, trimmed, "/facet")) {
            const arg = std.mem.trim(u8, trimmed["/facet".len..], " \t");
            if (arg.len == 0) {
                stdoutWriteAll("facet: ");
                stdoutWriteAll(facet.configured(ctx.cfg.*) orelse "none");
                stdoutWriteAll("\n");
                continue;
            }
            if (!facet.validName(arg)) {
                stdoutWriteAll("zaif: invalid facet name \"");
                stdoutWriteAll(arg);
                stdoutWriteAll("\": use 1-32 lowercase letters, digits, '.', '_' or '-', not starting with '.'\n");
                continue;
            }
            const facet_path = try facet.pathFor(alloc, paths.base, ctx.cfg.*, arg);
            defer alloc.free(facet_path);
            if (Io.Dir.cwd().access(io, facet_path, .{})) |_| {} else |_| {
                stdoutWriteAll("zaif: no facet file at ");
                stdoutWriteAll(facet_path);
                stdoutWriteAll("\nwrite one with: zaif facet init ");
                stdoutWriteAll(arg);
                stdoutWriteAll("\n");
                continue;
            }
            ctx.cfg.facet = try alloc.dupe(u8, arg);
            ctx.stored_facet = ctx.cfg.facet;
            try saveReplConfig(ctx);
            // The persona block and the default memory store both follow the
            // facet: rebuild the prompt over the same lead/tail for the next turn.
            ctx.system_prompt = try composeSystemPrompt(alloc, io, paths, ctx.cfg.*, ctx.prompt_lead, ctx.prompt_tail);
            stdoutWriteAll("facet switched, persisted\n");
            continue;
        }
        if (std.mem.eql(u8, trimmed, "/status")) {
            const elapsed_min = @as(f64, @floatFromInt(nowMs() - ag.run_t0)) / 60_000.0;
            var sbuf: [512]u8 = undefined;
            const sline = meter.statusLine(&sbuf, ag.meta.turn, ag.meta.last_context_tokens, ag.meta.input_tokens, ag.meta.cached_tokens, ag.meta.output_tokens, ag.meta.cost_usd, ag.meta.cost_known, elapsed_min);
            stdoutWriteAll(sline);
            stdoutWriteAll("\n");
            if (ctx.cfg.max_cost_usd > 0) {
                var bbuf: [128]u8 = undefined;
                stdoutWriteAll(std.fmt.bufPrint(&bbuf, "budget: ${d:.4} of ${d:.4}\n", .{ ag.meta.cost_usd, ctx.cfg.max_cost_usd }) catch "");
            }
            if (contextWindow(ctx.cfg.*)) |window| {
                var hbuf: [256]u8 = undefined;
                const est = context.requestTokens(ag.items, ctx.system_prompt);
                stdoutWriteAll(std.fmt.bufPrint(&hbuf, "context: about {d}% of {d} tokens\n", .{
                    context.percentUsed(est, window),
                    window,
                }) catch "");
            }
            continue;
        }
        if (std.mem.startsWith(u8, trimmed, "/budget")) {
            const arg = std.mem.trim(u8, trimmed["/budget".len..], " \t");
            if (arg.len == 0) {
                var bbuf: [128]u8 = undefined;
                if (ctx.cfg.max_cost_usd > 0) {
                    stdoutWriteAll(std.fmt.bufPrint(&bbuf, "budget: ${d:.4} of ${d:.4}\n", .{ ag.meta.cost_usd, ctx.cfg.max_cost_usd }) catch "");
                } else {
                    stdoutWriteAll("budget: off (no USD limit)\n");
                }
                continue;
            }
            const v = std.fmt.parseFloat(f64, arg) catch {
                stdoutWriteAll("usage: /budget USD (0 turns the limit off)\n");
                continue;
            };
            if (!(v >= 0)) {
                stdoutWriteAll("usage: /budget USD (0 turns the limit off)\n");
                continue;
            }
            ctx.cfg.max_cost_usd = v;
            try saveReplConfig(ctx);
            if (v > 0) {
                stdoutWriteAll("cost budget updated, persisted\n");
            } else {
                stdoutWriteAll("cost budget off, persisted\n");
            }
            continue;
        }
        if (std.mem.startsWith(u8, trimmed, "/tokens")) {
            const arg = std.mem.trim(u8, trimmed["/tokens".len..], " \t");
            if (arg.len > 0) {
                const n = std.fmt.parseInt(usize, arg, 10) catch {
                    stdoutWriteAll("usage: /tokens [WINDOW] (no argument shows the estimate; WINDOW sets it, 0 detects it)\n");
                    continue;
                };
                ctx.cfg.context_window = n;
                try saveReplConfig(ctx);
                if (n > 0) {
                    stdoutWriteAll("context window updated, persisted\n");
                } else {
                    stdoutWriteAll("context window will be detected from the model name, persisted\n");
                }
                continue;
            }
            var uses: [64]u8 = undefined;
            var wbuf: [64]u8 = undefined;
            const est = context.requestTokens(ag.items, ctx.system_prompt);
            stdoutWriteAll("context: about ");
            stdoutWriteAll(context.humanTokens(&uses, est));
            var mbuf: [64]u8 = undefined;
            stdoutWriteAll(std.fmt.bufPrint(&mbuf, " tokens in {d} messages", .{ag.items.items.len}) catch "");
            if (contextWindow(ctx.cfg.*)) |window| {
                stdoutWriteAll(" of ");
                stdoutWriteAll(context.humanTokens(&wbuf, window));
                var pbuf: [32]u8 = undefined;
                stdoutWriteAll(std.fmt.bufPrint(&pbuf, " ({d}%)", .{context.percentUsed(est, window)}) catch "");
            } else {
                stdoutWriteAll(" (window unknown; /tokens 200000 sets it)");
            }
            stdoutWriteAll("\n");
            if (ag.meta.last_context_tokens > 0) {
                var lbuf2: [64]u8 = undefined;
                stdoutWriteAll("last request: ");
                stdoutWriteAll(context.humanTokens(&lbuf2, @intCast(ag.meta.last_context_tokens)));
                stdoutWriteAll(" tokens as the provider counted them\n");
            }
            continue;
        }
        if (std.mem.eql(u8, trimmed, "/tools")) {
            const profile = resolveProfile(ctx.cfg.*);
            const tools = try detectTools(alloc, io, ctx.cfg.extra_tools);
            var tbuf: [256]u8 = undefined;
            const profile_name: []const u8 = switch (profile) {
                .off => "off",
                .minimal => "minimal",
                .full => "full",
            };
            stdoutWriteAll(std.fmt.bufPrint(&tbuf, "profile: {s} (model {s})\n", .{ profile_name, ctx.cfg.model }) catch "");
            if (tools.len == 0) {
                stdoutWriteAll("tools: only bash\n");
            } else {
                var lbuf: [512]u8 = undefined;
                stdoutWriteAll(std.fmt.bufPrint(&lbuf, "tools: {s}\n", .{tools}) catch "");
            }
            var sbuf2: [192]u8 = undefined;
            stdoutWriteAll(std.fmt.bufPrint(&sbuf2, "escalation: {s}, compaction: over {d} tokens or {d:.0}% of the window (keep {d} turns)\n", .{
                if (ctx.cfg.escalate) "on" else "off",
                ctx.cfg.compact_over_tokens,
                ctx.cfg.compact_at_window_fraction * 100,
                ctx.cfg.compact_after_turns,
            }) catch "");
            stdoutWriteAll(if (ctx.cfg.report_changes) "changes report: the workdir before and after each task\n" else "changes report: off\n");
            if (ctx.cfg.repeat_guard > 0) {
                var rbuf: [96]u8 = undefined;
                stdoutWriteAll(std.fmt.bufPrint(&rbuf, "repeat guard: stops after {d} identical results in a row\n", .{ctx.cfg.repeat_guard}) catch "");
            } else {
                stdoutWriteAll("repeat guard: off\n");
            }
            continue;
        }
        if (std.mem.startsWith(u8, trimmed, "/compact")) {
            const arg = std.mem.trim(u8, trimmed["/compact".len..], " \t");
            if (arg.len == 0) {
                stdoutWriteAll("compaction threshold: ");
                var cb: [32]u8 = undefined;
                stdoutWriteAll(std.fmt.bufPrint(&cb, "{d}\n", .{ctx.cfg.compact_over_tokens}) catch "");
                continue;
            }
            const n = std.fmt.parseInt(usize, arg, 10) catch {
                stdoutWriteAll("usage: /compact TOKENS (0 turns compaction off)\n");
                continue;
            };
            ctx.cfg.compact_over_tokens = n;
            try saveReplConfig(ctx);
            stdoutWriteAll("compaction threshold updated, persisted\n");
            continue;
        }
        if (trimmed[0] == '/') {
            stdoutWriteAll("unknown command (try /model NAME, /facet [NAME], /status, /tokens [WINDOW], /tools, /compact TOKENS, /budget USD, /quit)\n");
            continue;
        }

        try pushUserItemWithImages(ag, alloc, trimmed, &.{});
        const meta_before = ag.meta;
        const outcome = try runTask(ctx);
        recordLifeLog(ctx, meta_before, trimmed, outcome);
        if (outcome == .failed and interrupt.requested()) {
            stdoutWriteAll("\n[interrupted] back to the prompt; what finished is kept\n");
        }
    }
}

/// Print instruction-source changes the tracker has not reported yet and
/// remember how many it knows about, so the next poll only reports new ones.
fn reportGuardChanges(gt: *guard.Tracker, reported: *usize) void {
    gt.poll() catch |err| {
        stderrPrint("zaif: the instruction guard could not check for changes: {s}\n", .{@errorName(err)});
        return;
    };
    while (reported.* < gt.changes.items.len) : (reported.* += 1) {
        const ch = gt.changes.items[reported.*];
        stderrPrint("[harness] instruction file changed during this run: {s} ({s}, {s})\n", .{ ch.path, ch.kind, @tagName(ch.change) });
    }
}

/// The end of a task's guard: a last poll, the path list the life log entry
/// records, and the <session>/state/guard.json report zaif guard reads.
fn finishGuardTask(ctx: *Ctx, gt: *guard.Tracker, reported: *usize) void {
    reportGuardChanges(gt, reported);

    var paths: std.ArrayListUnmanaged([]const u8) = .empty;
    for (gt.changes.items) |ch| {
        var seen = false;
        for (paths.items) |prev| {
            if (std.mem.eql(u8, prev, ch.path)) {
                seen = true;
                break;
            }
        }
        if (seen) continue;
        const copy = ctx.alloc.dupe(u8, ch.path) catch return;
        paths.append(ctx.alloc, copy) catch {
            ctx.alloc.free(copy);
            return;
        };
    }
    if (paths.items.len > 0) {
        ctx.guard_changes = paths.toOwnedSlice(ctx.alloc) catch |err| blk: {
            stderrPrint("zaif: the instruction guard could not record its change list: {s}\n", .{@errorName(err)});
            break :blk &.{};
        };
    } else {
        paths.deinit(ctx.alloc);
    }

    var tsbuf: [32]u8 = undefined;
    const ts = lifelog.isoTimestamp(&tsbuf, std.Io.Timestamp.now(ctx.io, .real).nanoseconds);
    gt.writeReport(ctx.session_name, ts) catch |err| {
        stderrPrint("zaif: the instruction guard could not write its report: {s}\n", .{@errorName(err)});
    };
}

/// Record a finished task in the life log: one JSON line in the AI root,
/// with the per-task delta of the session counters. Best effort: a failure is
/// said on stderr and the task's result stands.
fn recordLifeLog(ctx: *Ctx, before: Meta, task_text: []const u8, outcome: TaskResult) void {
    if (!ctx.cfg.life_log) return;
    var arena = std.heap.ArenaAllocator.init(ctx.alloc);
    defer arena.deinit();
    const a = arena.allocator();

    var tsbuf: [32]u8 = undefined;
    const ts = lifelog.isoTimestamp(&tsbuf, std.Io.Timestamp.now(ctx.io, .real).nanoseconds);
    const first = lifelog.taskLine(a, task_text) catch return;
    const path = lifelog.logPath(a, ctx.paths.base) catch return;
    const after = ctx.ag.meta;
    const outcome_name: []const u8 = if (outcome != .done and interrupt.requested()) "interrupted" else @tagName(outcome);

    lifelog.append(a, ctx.io, path, .{
        .ts = ts,
        .session = ctx.session_name,
        .workdir = ctx.workdir,
        .outcome = outcome_name,
        .turns = after.turn - before.turn,
        .input_tokens = after.input_tokens - before.input_tokens,
        .cached_tokens = after.cached_tokens - before.cached_tokens,
        .output_tokens = after.output_tokens - before.output_tokens,
        .cost_usd = after.cost_usd - before.cost_usd,
        .cost_known = after.cost_known,
        .model = ctx.cfg.model,
        .task = first,
        .instruction_changes = ctx.guard_changes,
    }) catch |err| {
        stderrPrint("zaif: cannot write the life log {s}: {s}\n", .{ path, @errorName(err) });
    };
}

/// The person-dependent blocks of the system prompt: the persona (a named
/// facet, persona_file or persona.md) and the memory index whose default
/// directory follows the facet. Reads those files again on every call, so a
/// REPL /facet switch takes effect on the next request. `lead` is the rules
/// and tools note; `tail` is the project instructions.
fn composeSystemPrompt(
    alloc: std.mem.Allocator,
    io: Io,
    paths: Paths,
    cfg: Config,
    lead: []const u8,
    tail: []const u8,
) ![]const u8 {
    const memory_dir = try memory.dirFor(alloc, paths.base, paths.dir, cfg);
    defer alloc.free(memory_dir);
    ensureDirAll(alloc, memory_dir);
    chmodOwnerOnly(alloc, memory_dir);

    var out = try alloc.dupe(u8, lead);

    // The persona document: a named facet when the config says so, else the
    // session's persona.md or persona_file. A facet also moves the default
    // memory store to <AI root>/memory (memory.dirFor).
    {
        const facet_name = facet.configured(cfg);
        const persona_path = if (facet_name) |fname|
            try facet.pathFor(alloc, paths.base, cfg, fname)
        else
            try persona.pathFor(alloc, paths.base, paths.dir, cfg);
        defer alloc.free(persona_path);
        const persona_note: ?persona.Note = persona.load(alloc, io, persona_path, cfg.persona_max_chars) catch |err| blk: {
            stderrPrint("zaif: cannot read {s} {s}: {s}\n", .{ if (facet_name != null) "facet file" else "persona file", persona_path, @errorName(err) });
            break :blk null;
        };
        defer if (persona_note) |p| alloc.free(p.text);
        if (persona_note) |p| {
            stderrPrint("[harness] {s}: {s} ({d} chars{s})\n", .{
                if (facet_name != null) "facet" else "persona",
                p.path,
                p.chars,
                if (p.truncated) ", truncated" else "",
            });
            const block = try persona.renderBlock(alloc, p);
            const joined = try std.fmt.allocPrint(alloc, "{s}{s}", .{ out, block });
            alloc.free(block);
            alloc.free(out);
            out = joined;
        } else if (facet_name) |fname| {
            // A configured facet that is missing or blank is worth a note: the run
            // still works, but the voice the settings promise is not there.
            if (Io.Dir.cwd().access(io, persona_path, .{})) |_| {
                stderrPrint("[harness] facet \"{s}\": {s} is blank or still the --init template; no persona block\n", .{ fname, persona_path });
            } else |_| {
                stderrPrint("[harness] facet \"{s}\": no file at {s}; no persona block\n", .{ fname, persona_path });
            }
        }
    }

    // The long-term memory index the agent curates across runs, plus the
    // names of the note files beside it.
    {
        const memory_note: ?memory.Note = memory.loadIndex(alloc, io, memory_dir, cfg.memory_max_chars) catch |err| blk: {
            stderrPrint("zaif: cannot read the memory index in {s}: {s}\n", .{ memory_dir, @errorName(err) });
            break :blk null;
        };
        defer if (memory_note) |n| memory.freeNote(alloc, n);
        const memory_notes = memory.listNotes(alloc, io, memory_dir) catch |err| blk: {
            stderrPrint("zaif: cannot list the memory notes in {s}: {s}\n", .{ memory_dir, @errorName(err) });
            break :blk try alloc.alloc([]u8, 0);
        };
        defer memory.freeNotes(alloc, memory_notes);
        const mem_block = try memory.renderBlock(alloc, memory_dir, memory_note, memory_notes);
        const joined = try std.fmt.allocPrint(alloc, "{s}{s}", .{ out, mem_block });
        alloc.free(mem_block);
        alloc.free(out);
        out = joined;
    }

    if (tail.len == 0) return out;
    const finished = try std.fmt.allocPrint(alloc, "{s}{s}", .{ out, tail });
    alloc.free(out);
    return finished;
}

/// Run the headless agent loop or the interactive REPL. Returns the exit code.
pub fn run(alloc: std.mem.Allocator, io: Io, opts: RunOpts) !u8 {
    // Ctrl+C stops a run at a point the transcript can resume from; installing
    // once here covers the task loop and the REPL alike.
    interrupt.install();
    interrupt.clear();

    if (opts.rm) |name| {
        if (opts.prompt != null) {
            stderrPrint("zaif: use either -p or --rm, not both\n", .{});
            return 2;
        }
        const removed = removeSession(alloc, io, name) catch |err| switch (err) {
            error.InvalidSessionName => {
                stderrPrint("zaif: invalid session name \"{s}\": use 1-64 letters, digits, dots, dashes or underscores\n", .{name});
                return 2;
            },
            error.SessionBusy => {
                stderrPrint("zaif: session \"{s}\" is busy or its lock cannot be opened; nothing was removed\n", .{name});
                return 1;
            },
            else => return err,
        };
        if (!removed) {
            stderrPrint("zaif: no session named \"{s}\"\n", .{name});
            return 1;
        }
        var rbuf: [128]u8 = undefined;
        stdoutWriteAll(std.fmt.bufPrint(&rbuf, "removed session {s}\n", .{name}) catch "");
        return 0;
    }

    const paths = resolvePaths(alloc, opts.session_name) catch |err| switch (err) {
        error.InvalidSessionName => {
            stderrPrint("zaif: invalid session name \"{s}\": use 1-64 letters, digits, dots, dashes or underscores\n", .{opts.session_name});
            return 2;
        },
        else => return err,
    };

    // Directories. Created owner-only, and tightened in case an older run made
    // them with the umask default.
    ensureDirAll(alloc, paths.base);
    chmodOwnerOnly(alloc, paths.base);
    ensureDirAll(alloc, paths.dir);
    chmodOwnerOnly(alloc, paths.dir);
    ensureDirAll(alloc, paths.log_dir);
    chmodOwnerOnly(alloc, paths.log_dir);
    {
        const state_dir = try std.fmt.allocPrint(alloc, "{s}/state", .{paths.dir});
        defer alloc.free(state_dir);
        ensureDirAll(alloc, state_dir);
        chmodOwnerOnly(alloc, state_dir);
    }

    // Session lock (flock, non-blocking). Failing to create it is fatal, and
    // saying so beats exiting 1 without a word.
    const lock_file = Io.Dir.cwd().createFile(io, paths.lock, .{ .read = true }) catch |err| {
        stderrPrint("zaif: cannot create the session lock {s}: {s}\n", .{ paths.lock, @errorName(err) });
        return 1;
    };
    defer lock_file.close(io);
    const locked = lock_file.tryLock(io, .exclusive) catch false;
    if (!locked) {
        stderrPrint("zaif: session \"{s}\" is busy (another agent holds the lock)\n", .{opts.session_name});
        return 1;
    }
    defer lock_file.unlock(io);

    // Config.
    var cfg = try loadSessionConfig(alloc, paths.base, paths.config, io);
    // The session's stored facet; a --facet override applies to this run
    // only and must not be written back by a config save.
    const stored_facet = cfg.facet;
    if (opts.model_override) |mo| cfg.model = try alloc.dupe(u8, mo);
    if (opts.facet_override) |fo| {
        if (!facet.validName(fo)) {
            stderrPrint("zaif: invalid facet name \"{s}\": use 1-32 lowercase letters, digits, '.', '_' or '-', not starting with '.'\n", .{fo});
            return 2;
        }
        cfg.facet = try alloc.dupe(u8, fo);
    }
    if (opts.workdir_override) |wo| cfg.workdir = try alloc.dupe(u8, wo);
    if (opts.max_cost_override) |mc| cfg.max_cost_usd = mc;
    if (opts.no_project) cfg.project_file = "";
    // Negative or NaN means "no budget"; the check below only runs on > 0.
    if (!(cfg.max_cost_usd > 0)) cfg.max_cost_usd = 0;
    if (cfg.workdir == null) {
        cfg.workdir = try alloc.dupe(u8, currentDirAlloc(alloc) orelse ".");
    }
    // A facet name becomes a file name, so reject anything that could leave
    // the facets directory before it reaches a path.
    if (facet.configured(cfg)) |fname| {
        if (!facet.validName(fname)) {
            stderrPrint("zaif: invalid facet name \"{s}\": use 1-32 lowercase letters, digits, '.', '_' or '-', not starting with '.'\n", .{fname});
            return 2;
        }
    }

    // An explicit --facet must name a facet file that exists: a typo should
    // fail now, not quietly run without the voice that was asked for.
    if (opts.facet_override) |fo| {
        const facet_path = try facet.pathFor(alloc, paths.base, cfg, fo);
        defer alloc.free(facet_path);
        if (Io.Dir.cwd().access(io, facet_path, .{})) |_| {} else |_| {
            stderrPrint("zaif: no facet file at {s}\nwrite one with: zaif facet init {s}\n", .{ facet_path, fo });
            return 1;
        }
    }

    // API key.
    const key_env_z = try alloc.dupeSentinel(u8, cfg.api_key_env, 0);
    const api_key: []const u8 = blk: {
        if (std.c.getenv(key_env_z.ptr)) |k| {
            const s = std.mem.span(k);
            if (s.len > 0) break :blk try alloc.dupe(u8, s);
        }
        break :blk &.{};
    };
    // The queue provider talks to a directory, not an API, so it needs no key.
    if (api_key.len == 0 and !std.mem.eql(u8, cfg.provider, "queue")) {
        stderrPrint("zaif: environment variable {s} is not set (override with api_key_env in config.json)\n", .{cfg.api_key_env});
        return 1;
    }

    // Transcript arena + state.
    const ta = try alloc.create(std.heap.ArenaAllocator);
    ta.* = std.heap.ArenaAllocator.init(alloc);
    defer {
        ta.deinit();
        alloc.destroy(ta);
    }
    var ag = Agent{
        .alloc = alloc,
        .io = io,
        .paths = paths,
        .cfg = cfg,
        .meta = loadMeta(alloc, io, paths.meta) catch |err| switch (err) {
            error.UnsupportedSessionFormat => {
                stderrPrint("zaif: state/meta.json is from a newer zaif (format version above {d}); refusing to touch session\n", .{session.format_version});
                return 1;
            },
            else => return err,
        },
        .items = undefined,
        .ta = ta,
    };
    ag.items = std.json.Array.init(ta.allocator());

    var resumed = true;
    loadTranscript(&ag) catch |err| switch (err) {
        error.FileNotFound => resumed = false,
        error.BadTranscript => {
            stderrPrint("zaif: transcript.json is malformed; refusing to touch session\n", .{});
            return 1;
        },
        error.UnsupportedSessionFormat => {
            stderrPrint("zaif: transcript.json is from a newer zaif (format version above {d}); refusing to touch session\n", .{session.format_version});
            return 1;
        },
        else => return err,
    };

    if (resumed and ag.meta.transcript_sha.len == 0) {
        // Adopt an existing transcript without prior meta knowledge.
        const raw = Io.Dir.cwd().readFileAlloc(io, paths.transcript, alloc, .limited(1 << 30)) catch null;
        if (raw) |r| {
            defer alloc.free(r);
            ag.meta.transcript_sha = try sha256Hex(alloc, r);
            ag.meta.saved_len = ag.items.items.len;
        }
    }

    if (!resumed) {
        // No -p on a session that has never run: open the REPL anyway. It
        // starts empty and writes nothing until the first line, so quitting
        // leaves no transcript behind and the next run is still a new session.
        if (opts.prompt) |prompt| {
            try pushUserItemWithImages(&ag, alloc, prompt, opts.images);
            ag.meta.t0 = nowMs();
        }
    } else {
        if (opts.prompt) |p| try pushUserItemWithImages(&ag, alloc, p, opts.images);
        if (ag.meta.t0 == 0) ag.meta.t0 = nowMs();
    }
    if (ag.meta.model.len == 0 or !std.mem.eql(u8, ag.meta.model, cfg.model)) {
        ag.meta.model = try alloc.dupe(u8, cfg.model);
    }

    // Persist config on first creation (resume keeps the stored one). The
    // stored facet is saved, not a --facet override: that is for this run.
    if (!resumed) {
        var saved = cfg;
        saved.facet = stored_facet;
        try config.saveConfig(alloc, io, paths.config, saved);
    }

    var environ = try inheritEnviron(alloc, paths.dir, cfg.bash_env_allow);
    defer environ.deinit();

    const profile = resolveProfile(cfg);
    const tools = if (profile == .off) "" else try detectTools(alloc, io, cfg.extra_tools);
    var tools_note: []const u8 = "";
    if (tools.len > 0) {
        tools_note = try std.fmt.allocPrint(alloc, "\nOn this machine bash also has: {s}. Use them when they save you work.\n", .{tools});
        if (profile == .full) {
            tools_note = try std.fmt.allocPrint(alloc, "{s}When a file is long and you need to change only a few lines, use the exact-replace command instead of rewriting the whole file.\n", .{tools_note});
        }
    }
    // Cheap models burn turns re-reading files and re-running passed checks; the
    // prompt says so directly (measured on deepseek-flash: 5.3 turns / 10.8k
    // tokens versus 5.7 / 19.5k without). A user instruction replaces it.
    const guidance = if (cfg.instruction.len > 0)
        cfg.instruction
    else if (profile == .full)
        "After a check passes, stop and report. Never print a whole file: read only the lines you need with grep -n or sed -n."
    else
        "";
    if (guidance.len > 0) {
        tools_note = try std.fmt.allocPrint(alloc, "{s}\n{s}\n", .{ tools_note, guidance });
    }
    // One-line usage hints for the built-in commands that are really on PATH,
    // and the commands the project itself names (Makefile targets, npm
    // scripts). Both are built once per run, so they sit in the cached prefix.
    if (profile != .off) {
        const hints = try prompt_text.builtinToolHints(alloc, io);
        defer alloc.free(hints);
        if (hints.len > 0) {
            const with_hints = try std.fmt.allocPrint(alloc, "{s}{s}", .{ tools_note, hints });
            if (tools_note.len > 0) alloc.free(tools_note);
            tools_note = with_hints;
        }
        const project_commands = try prompt_text.projectCommandsNote(alloc, io, cfg.workdir.?);
        defer alloc.free(project_commands);
        if (project_commands.len > 0) {
            const with_project = try std.fmt.allocPrint(alloc, "{s}{s}", .{ tools_note, project_commands });
            if (tools_note.len > 0) alloc.free(tools_note);
            tools_note = with_project;
        }
    }
    // autocli: one paragraph, and only when it is installed, because the
    // prompt is paid for on every request.
    const autocli = try prompt_text.autocliNote(alloc, io);
    defer alloc.free(autocli);
    if (autocli.len > 0) {
        const with_autocli = try std.fmt.allocPrint(alloc, "{s}\n{s}\n", .{ tools_note, autocli });
        if (tools_note.len > 0) alloc.free(tools_note);
        tools_note = with_autocli;
    }
    // zcli: the Zig CLI framework's meta-CLI. The note appears only when it
    // is installed, with project wording when the workdir is a zcli project.
    const zcli = try prompt_text.zcliNote(alloc, io, cfg.workdir.?);
    defer alloc.free(zcli);
    if (zcli.len > 0) {
        const with_zcli = try std.fmt.allocPrint(alloc, "{s}\n{s}\n", .{ tools_note, zcli });
        if (tools_note.len > 0) alloc.free(tools_note);
        tools_note = with_zcli;
    }
    // MCP servers: a bounded note naming the configured stdio servers and
    // their tools, obtained with one handshake each. A server that cannot be
    // reached is named as unavailable; it never fails the run.
    const mcp_note = try mcp.promptNote(alloc, io, cfg);
    defer alloc.free(mcp_note);
    if (mcp_note.len > 0) {
        const with_mcp = try std.fmt.allocPrint(alloc, "{s}\n{s}\n", .{ tools_note, mcp_note });
        if (tools_note.len > 0) alloc.free(tools_note);
        tools_note = with_mcp;
    }
    // Skills: files written ahead of time (by a person or a local agent) that the
    // model may read instead of working the same answer out again. Built once per
    // run, so the paragraph stays in the cached prompt prefix.
    var skill_dirs = std.ArrayList([]const u8).empty;
    defer skill_dirs.deinit(alloc);
    if (cfg.skills_dir) |dir| try skill_dirs.append(alloc, dir);
    if (cfg.project_skills_dir) |dir| try skill_dirs.append(alloc, dir);
    const skills = if (skill_dirs.items.len == 0)
        try alloc.dupe(u8, "")
    else
        try prompt_text.renderSkillsFrom(alloc, io, skill_dirs.items);
    defer alloc.free(skills);
    if (skills.len > 0) {
        const with_skills = try std.fmt.allocPrint(alloc, "{s}{s}", .{ tools_note, skills });
        if (tools_note.len > 0) alloc.free(tools_note);
        tools_note = with_skills;
    }
    // The command registry: commands that succeeded here before, shared by
    // every session under the AI directory root. Read once per run, so the
    // short note stays in the cached prompt prefix.
    if (cfg.command_registry) {
        const registry_note = try registry.promptNote(alloc, io, paths.base);
        defer alloc.free(registry_note);
        if (registry_note.len > 0) {
            const with_registry = try std.fmt.allocPrint(alloc, "{s}{s}", .{ tools_note, registry_note });
            if (tools_note.len > 0) alloc.free(tools_note);
            tools_note = with_registry;
        }
    }
    const escalation = if (profile == .off or !cfg.escalate) "" else try buildEscalationNote(alloc, io, cfg.extra_tools);

    // The project's own rules ride along with the fixed prompt, looked up from
    // the workdir upwards so a task in a subdirectory still sees the conventions
    // kept at the repository root. The prompt has three parts: the fixed rules
    // and tools note (lead), the persona and memory blocks in between (rebuilt
    // by /facet), and the project instructions last (tail).
    const project = if (cfg.project_file.len == 0)
        null
    else
        try loadProjectInstructions(alloc, io, cfg.workdir.?, cfg.project_file, cfg.project_max_chars);
    const sandbox_note: []const u8 = if (sandbox.parseMode(cfg.sandbox)) |m|
        try sandbox.promptNote(alloc, m, cfg.sandbox_network)
    else
        try std.fmt.allocPrint(alloc, "The sandbox setting \"{s}\" is not valid (use off, read-only or workspace): bash commands will be refused.\n", .{cfg.sandbox});
    const prompt_lead = try renderPrompt(alloc, paths.transcript, cfg.workdir.?, tools_note, sandbox_note);
    const prompt_tail: []const u8 = if (project) |note| blk: {
        stderrPrint("[harness] project instructions: {s} ({d} chars{s})\n", .{
            note.path,
            note.chars,
            if (note.truncated) ", truncated" else "",
        });
        break :blk try std.fmt.allocPrint(alloc, "\n\n## Project instructions\n\n{s} holds the instructions this project keeps for you. Follow it together with the rules above; where the two disagree, the rules above win.\n\n---\n{s}\n", .{ note.path, note.text });
    } else "";
    const system_prompt = try composeSystemPrompt(alloc, io, paths, cfg, prompt_lead, prompt_tail);
    const model_slug = try meter.baseModel(alloc, cfg.model);
    defer alloc.free(model_slug);

    const workdir = cfg.workdir.?;

    var ctx: Ctx = .{
        .alloc = alloc,
        .io = io,
        .paths = paths,
        .cfg = &cfg,
        .ag = &ag,
        .api_key = api_key,
        .system_prompt = system_prompt,
        .prompt_lead = prompt_lead,
        .prompt_tail = prompt_tail,
        .stored_facet = stored_facet,
        .escalation = escalation,
        .title_fn = opts.title_fn,
        .title_ctx = opts.title_ctx,
        .model_slug = model_slug,
        .session_name = opts.session_name,
        .workdir = workdir,
        .environ = &environ,
        .seq = ag.meta.bash_calls,
        .headless = opts.prompt != null,
    };

    // No -p on an existing session: interactive REPL.
    if (opts.prompt == null) return try runRepl(&ctx);

    const meta_before = ag.meta;
    const outcome = try runTask(&ctx);
    recordLifeLog(&ctx, meta_before, opts.prompt.?, outcome);
    // 130 is what a shell reports for a command stopped by Ctrl+C.
    if (outcome != .done and interrupt.requested()) return 130;
    return switch (outcome) {
        .done => @as(u8, 0),
        .max_turns, .failed => @as(u8, 1),
    };
}

/// Set once any reply text has reached the terminal. A retry after that would
/// print the reply from the start, so the request is failed instead.
var stream_printed: bool = false;

/// Whether a failed request may be retried. A retry re-prints the whole reply,
/// so it is only safe while nothing has been streamed yet.
fn shouldRetryRequest(retryable: bool, attempt: u32, max_retries: u32, printed_partial: bool) bool {
    return retryable and attempt < max_retries and !printed_partial;
}

fn aiOnDelta(ctx: ?*anyopaque, delta: []const u8) void {
    _ = ctx;
    stdoutWriteAll(delta);
    stream_printed = true;
}

test "a request that already streamed text is not retried" {
    // Nothing on screen yet: retries are allowed up to the configured count.
    try std.testing.expect(shouldRetryRequest(true, 0, 3, false));
    try std.testing.expect(shouldRetryRequest(true, 2, 3, false));
    // Half an answer is already printed: a retry would print it again.
    try std.testing.expect(!shouldRetryRequest(true, 0, 3, true));
    // Out of retries, or not a retryable failure.
    try std.testing.expect(!shouldRetryRequest(true, 3, 3, false));
    try std.testing.expect(!shouldRetryRequest(false, 0, 3, false));
}

test "imageMime recognises the formats we accept" {
    try std.testing.expectEqualStrings("image/png", imageMime("\x89PNG\r\n\x1a\n").?);
    try std.testing.expectEqualStrings("image/gif", imageMime("GIF89a").?);
    try std.testing.expectEqualStrings("image/jpeg", imageMime("\xff\xd8\xff\xe0").?);
    try std.testing.expectEqualStrings("image/webp", imageMime("RIFF\x00\x00\x00\x00WEBP").?);
    try std.testing.expect(imageMime("definitely not an image") == null);
}

test "scanPromptImages takes bare paths, skips urls and other files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    try scanPromptImages(arena.allocator(), "look at ./chart.png and photo.JPG, ignore https://x/y.png and notes.md", &out);
    try std.testing.expectEqual(@as(usize, 2), out.items.len);
    try std.testing.expectEqualStrings("./chart.png", out.items[0]);
    try std.testing.expectEqualStrings("photo.JPG", out.items[1]);
}

test "secret env names are recognised" {
    try std.testing.expect(isSecretName("DEEPSEEK_KEY"));
    try std.testing.expect(isSecretName("ANTHROPIC_API_KEY"));
    try std.testing.expect(isSecretName("GH_TOKEN"));
    try std.testing.expect(isSecretName("aws_secret_access_key"));
    try std.testing.expect(!isSecretName("PATH"));
    try std.testing.expect(!isSecretName("HOME"));
}

test "imageSize reads headers without decoding" {
    var png: [24]u8 = @splat(0);
    @memcpy(png[0..8], "\x89PNG\r\n\x1a\n");
    @memcpy(png[12..16], "IHDR");
    std.mem.writeInt(u32, png[16..20], 1920, .big);
    std.mem.writeInt(u32, png[20..24], 1080, .big);
    try std.testing.expectEqual(@as(u32, 1920), imageSize(&png).?.w);
    try std.testing.expectEqual(@as(u32, 1080), imageSize(&png).?.h);

    var gif: [10]u8 = @splat(0);
    @memcpy(gif[0..6], "GIF89a");
    std.mem.writeInt(u16, gif[6..8], 320, .little);
    std.mem.writeInt(u16, gif[8..10], 200, .little);
    try std.testing.expectEqual(@as(u32, 320), imageSize(&gif).?.w);

    const jpeg = [_]u8{ 0xff, 0xd8, 0xff, 0xc0, 0x00, 0x11, 0x08, 0x02, 0x58, 0x03, 0x84, 0, 0, 0, 0 };
    try std.testing.expectEqual(@as(u32, 600), imageSize(&jpeg).?.h);
    try std.testing.expectEqual(@as(u32, 900), imageSize(&jpeg).?.w);

    try std.testing.expect(imageSize("not an image at all") == null);
}

test "compaction elides only old, long tool outputs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const H = struct {
        fn item(alloc: std.mem.Allocator, role: []const u8, content: []const u8, id: ?[]const u8) !std.json.Value {
            var om: std.json.ObjectMap = .{};
            try om.put(alloc, "role", .{ .string = role });
            try om.put(alloc, "content", .{ .string = content });
            if (id) |x| try om.put(alloc, "tool_call_id", .{ .string = x });
            return .{ .object = om };
        }
    };

    const long = try a.alloc(u8, ELIDE_MIN_CHARS + 10);
    @memset(long, 'x');
    const short = "tiny";

    var items = std.json.Array.init(a);
    try items.append(try H.item(a, "user", "task", null));
    try items.append(try H.item(a, "assistant", "", "c1"));
    try items.append(try H.item(a, "tool", long, "c1"));
    try items.append(try H.item(a, "tool", short, "c2"));
    try items.append(try H.item(a, "assistant", "working", "c3"));
    try items.append(try H.item(a, "tool", long, "c3"));

    const compacted = try compactItems(a, items, 1);
    try std.testing.expectEqual(items.items.len, compacted.items.len);

    const first_tool = compacted.items[2].object.get("content").?.string;
    const short_tool = compacted.items[3].object.get("content").?.string;
    const recent_tool = compacted.items[5].object.get("content").?.string;
    try std.testing.expect(std.mem.startsWith(u8, first_tool, long[0..ELIDE_HEAD]));
    try std.testing.expect(std.mem.indexOf(u8, first_tool, "elided to save context") != null);
    try std.testing.expectEqualStrings(short, short_tool);
    try std.testing.expectEqual(long.len, recent_tool.len);

    const untouched = try compactItems(a, items, 10);
    try std.testing.expectEqual(long.len, untouched.items[2].object.get("content").?.string.len);
}

test "compaction triggers on context pressure only" {
    try std.testing.expect(!shouldCompact(.{}, 1_000_000, 200_000));
    try std.testing.expect(!shouldCompact(.{ .compact_over_tokens = 10_000 }, 9_999, 200_000));
    try std.testing.expect(shouldCompact(.{ .compact_over_tokens = 10_000 }, 10_001, 200_000));
    try std.testing.expect(!shouldCompact(.{ .compact_over_tokens = 10_000 }, 0, 200_000));

    // The share trigger needs a known window.
    try std.testing.expect(!shouldCompact(.{ .compact_at_window_fraction = 0.6 }, 130_000, 0));
    try std.testing.expect(!shouldCompact(.{ .compact_at_window_fraction = 0.6 }, 100_000, 200_000));
    try std.testing.expect(shouldCompact(.{ .compact_at_window_fraction = 0.6 }, 130_000, 200_000));
}

test "compaction cuts the estimated context of old tool output" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const long = try a.alloc(u8, 20_000);
    @memset(long, 'x');

    var items = std.json.Array.init(a);
    for (0..6) |_| {
        var assistant: std.json.ObjectMap = .{};
        try assistant.put(a, "role", .{ .string = "assistant" });
        try assistant.put(a, "content", .{ .string = "" });
        try items.append(.{ .object = assistant });
        var tool: std.json.ObjectMap = .{};
        try tool.put(a, "role", .{ .string = "tool" });
        try tool.put(a, "content", .{ .string = long });
        try items.append(.{ .object = tool });
    }

    const before = context.itemsTokens(items);
    const compacted = try compactItems(a, items, 3);
    const after = context.itemsTokens(compacted);

    // Three of six tool outputs are elided, each 20000 chars down to a 700-char
    // head and tail, so the estimate drops by about half: the number that makes
    // the default worth revisiting.
    try std.testing.expect(after * 3 < before * 2);
}

// Tests live beside the code they cover. Zig collects the tests of a file only
// when a test block reaches it, so the modules below are named here: without
// this, prompt/session/interrupt tests never ran in CI.
fn testItem(a: std.mem.Allocator, role: []const u8, content: []const u8) !std.json.Value {
    var om: std.json.ObjectMap = .{};
    try om.put(a, "role", .{ .string = role });
    try om.put(a, "content", .{ .string = content });
    return .{ .object = om };
}

test "an oversized transcript keeps its newest turns whole" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var items = std.json.Array.init(a);
    try items.append(try testItem(a, "user", "first task"));
    try items.append(try testItem(a, "assistant", "one"));
    try items.append(try testItem(a, "user", "second task"));
    try items.append(try testItem(a, "assistant", "two"));
    try items.append(try testItem(a, "user", "third task"));
    try items.append(try testItem(a, "assistant", "three"));
    try items.append(try testItem(a, "user", "fourth task"));
    try items.append(try testItem(a, "assistant", "four"));

    const trimmed = try trimOldTurns(a, items, 2, "NOTE");
    try std.testing.expectEqual(@as(usize, 4), trimmed.items.len);
    const first_role = trimmed.items[0].object.get("role").?.string;
    const first_text = trimmed.items[0].object.get("content").?.string;
    try std.testing.expectEqualStrings("user", first_role);
    try std.testing.expect(std.mem.startsWith(u8, first_text, "NOTE\n\n"));
    try std.testing.expect(std.mem.indexOf(u8, first_text, "third task") != null);
    try std.testing.expectEqualStrings("assistant", trimmed.items[1].object.get("role").?.string);
    // The dropped turns are really gone, not merely noted.
    try std.testing.expect(std.mem.indexOf(u8, first_text, "first task") == null);
}

test "a transcript short enough to fit is left alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var items = std.json.Array.init(a);
    try items.append(try testItem(a, "user", "the task"));
    try items.append(try testItem(a, "assistant", "an answer"));
    const same = try trimOldTurns(a, items, 4, "NOTE");
    try std.testing.expectEqual(items.items.len, same.items.len);
    try std.testing.expectEqualStrings("the task", same.items[0].object.get("content").?.string);
}

test "the exit line is not part of a tool result's identity" {
    try std.testing.expectEqualStrings("same", stableOutput("same\n[exit 0, 0.1s]"));
    try std.testing.expectEqualStrings("", stableOutput("[exit 1, 0.0s]"));
    // The marker is written last, so whatever follows it is not result text.
    try std.testing.expectEqualStrings("a", stableOutput("a\n[exit 0, 0.0s]\nb"));
}

test "a context overflow is recognised in both providers' words" {
    try std.testing.expect(looksLikeContextOverflow("This model's maximum context length is 8192 tokens"));
    try std.testing.expect(looksLikeContextOverflow("prompt is too long: 210000 tokens > 200000 maximum"));
    try std.testing.expect(!looksLikeContextOverflow("invalid api key"));
    try std.testing.expect(!looksLikeContextOverflow("the image is too large"));
}

test "a prompt rebuild picks up the facet and the shared memory store" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dir = ".zig-cache/zaif-facet-switch-test";
    const session_dir = dir ++ "/session";
    Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};

    try Io.Dir.cwd().createDirPath(io, session_dir ++ "/memory");
    try Io.Dir.cwd().createDirPath(io, dir ++ "/memory");
    try Io.Dir.cwd().createDirPath(io, dir ++ "/facets");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = session_dir ++ "/persona.md", .data = "You are a patient teacher.\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = session_dir ++ "/memory/index.md", .data = "- SESSION-ONLY fact\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = dir ++ "/memory/index.md", .data = "- SHARED-FACET fact\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = dir ++ "/facets/engineer.md", .data = "You are a terse engineer.\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = dir ++ "/facets/poet.md", .data = "You are a short-verse poet.\n" });

    const paths = Paths{
        .base = dir,
        .dir = session_dir,
        .transcript = session_dir ++ "/transcript.json",
        .config = session_dir ++ "/config.json",
        .meta = session_dir ++ "/state/meta.json",
        .last_good = session_dir ++ "/state/transcript.last_good.json",
        .lock = session_dir ++ "/state/lock",
        .log_dir = session_dir ++ "/log",
        .result = session_dir ++ "/log/result.md",
    };
    var cfg: Config = .{};

    // No facet: the session persona and its own memory store.
    const before = try composeSystemPrompt(gpa, io, paths, cfg, "LEAD", "TAIL");
    defer gpa.free(before);
    try std.testing.expect(std.mem.indexOf(u8, before, "patient teacher") != null);
    try std.testing.expect(std.mem.indexOf(u8, before, "SESSION-ONLY fact") != null);
    try std.testing.expect(std.mem.indexOf(u8, before, "SHARED-FACET fact") == null);
    try std.testing.expect(std.mem.startsWith(u8, before, "LEAD"));
    try std.testing.expect(std.mem.endsWith(u8, before, "TAIL"));

    // A facet replaces the persona and moves the default memory store to
    // <AI root>/memory; the next rebuild picks up a different facet.
    cfg.facet = "engineer";
    const eng = try composeSystemPrompt(gpa, io, paths, cfg, "LEAD", "TAIL");
    defer gpa.free(eng);
    try std.testing.expect(std.mem.indexOf(u8, eng, "terse engineer") != null);
    try std.testing.expect(std.mem.indexOf(u8, eng, "patient teacher") == null);
    try std.testing.expect(std.mem.indexOf(u8, eng, "SHARED-FACET fact") != null);
    try std.testing.expect(std.mem.indexOf(u8, eng, "SESSION-ONLY fact") == null);
    try std.testing.expect(std.mem.indexOf(u8, eng, "Directory: " ++ dir ++ "/memory") != null);

    cfg.facet = "poet";
    const poet = try composeSystemPrompt(gpa, io, paths, cfg, "LEAD", "TAIL");
    defer gpa.free(poet);
    try std.testing.expect(std.mem.indexOf(u8, poet, "short-verse poet") != null);
    try std.testing.expect(std.mem.indexOf(u8, poet, "terse engineer") == null);
    try std.testing.expect(std.mem.indexOf(u8, poet, "SHARED-FACET fact") != null);
}
test {
    _ = @import("changes.zig");
    _ = @import("bash_tool.zig");
    _ = @import("sandbox.zig");
    _ = @import("config.zig");
    _ = @import("context.zig");
    _ = @import("interrupt.zig");
    _ = @import("meter.zig");
    _ = @import("probe.zig");
    _ = @import("prompt.zig");
    _ = @import("queue.zig");
    _ = @import("provider.zig");
    _ = @import("anthropic.zig");
    _ = @import("sse.zig");
    _ = @import("session.zig");
    _ = @import("skills.zig");
    _ = @import("persona.zig");
    _ = @import("memory.zig");
    _ = @import("recall.zig");
    _ = @import("facet.zig");
    _ = @import("lifelog.zig");
    _ = @import("registry.zig");
    _ = @import("zcli.zig");
    _ = @import("attach.zig");
    _ = @import("host.zig");
    _ = @import("mcp.zig");
    _ = @import("capabilities.zig");
    _ = @import("guard.zig");
    _ = @import("hooks.zig");
    _ = @import("migrate.zig");
    _ = @import("export.zig");
}
