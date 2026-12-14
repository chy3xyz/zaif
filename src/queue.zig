//! Queue provider: no model API call at all.
//!
//! The request is written to a directory as <id>.request.json and the caller
//! waits for <id>.reply.json. A local agent with tools (a coding agent, a
//! script, a human) answers the queue, so a turn costs no API tokens. It is
//! not interactive: use it for heavy work, and keep the API providers for
//! conversation.
//!
//! The reply is an ordinary OpenAI chat-completions response body, so the same
//! parser handles it:
//!
//!   {"choices":[{"message":{"content":"...","tool_calls":[
//!       {"id":"call_1","function":{"name":"bash","arguments":"{...}"}}]},
//!     "finish_reason":"tool_calls"}],"usage":{"prompt_tokens":0,"completion_tokens":0}}

const std = @import("std");
const Io = std.Io;
const provider = @import("provider.zig");
const interrupt = @import("interrupt.zig");

pub const Error = provider.Error;

/// How long a request waits for a reply before it is given up on.
pub const default_timeout_s: u32 = 900;

/// How often the reply file is looked for.
const poll_ms: u64 = 200;

pub const Queue = struct {
    dir: []const u8,
    timeout_s: u32 = default_timeout_s,
};

fn requestPath(alloc: std.mem.Allocator, dir: []const u8, id: []const u8) ![]const u8 {
    return std.fmt.allocPrint(alloc, "{s}/{s}.request.json", .{ dir, id });
}

fn replyPath(alloc: std.mem.Allocator, dir: []const u8, id: []const u8) ![]const u8 {
    return std.fmt.allocPrint(alloc, "{s}/{s}.reply.json", .{ dir, id });
}

/// The request file: everything the answering side needs, in one JSON object.
pub fn buildRequest(
    alloc: std.mem.Allocator,
    opts: provider.CallOpts,
    id: []const u8,
    reply_path: []const u8,
) ![]const u8 {
    // Everything below is scaffolding for one JSON document, so it lives in an
    // arena; only the finished text is handed back to the caller.
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    var aw: std.Io.Writer.Allocating = .init(a);
    const w = &aw.writer;

    var tools = std.json.Array.init(a);
    const tool = try std.json.parseFromSliceLeaky(std.json.Value, a, provider.bash_spec_json, .{});
    try tools.append(tool);

    var om: std.json.ObjectMap = .{};
    try om.put(a, "id", .{ .string = try a.dupe(u8, id) });
    try om.put(a, "format", .{ .string = "openai-chat" });
    try om.put(a, "model", .{ .string = try a.dupe(u8, opts.model) });
    try om.put(a, "system", .{ .string = try a.dupe(u8, opts.system) });
    try om.put(a, "items", opts.items.*);
    try om.put(a, "tools", .{ .array = tools });
    try om.put(a, "reply", .{ .string = try a.dupe(u8, reply_path) });

    try std.json.Stringify.value(std.json.Value{ .object = om }, .{ .whitespace = .indent_2 }, w);
    return alloc.dupe(u8, aw.written());
}

/// A fresh request id: the wall clock plus a counter, so two requests in the
/// same nanosecond still differ.
fn nextId(alloc: std.mem.Allocator, io: Io) ![]const u8 {
    const now = std.Io.Clock.real.now(io);
    const counter = @atomicRmw(usize, &id_counter, .Add, 1, .monotonic);
    return std.fmt.allocPrint(alloc, "{d}-{d}", .{ now.nanoseconds, counter });
}

var id_counter: usize = 0;

/// Write the request, wait for the reply and parse it like any other provider.
pub fn call(alloc: std.mem.Allocator, io: Io, opts: provider.CallOpts, diag: *provider.Diag, timeout_s: u32) !provider.Reply {
    diag.reset();

    const dir = opts.api_base;
    std.Io.Dir.cwd().createDirPath(io, dir) catch {
        diag.kind = .connection;
        return Error.Connection;
    };

    const id = try nextId(alloc, io);
    defer alloc.free(id);
    const req_path = try requestPath(alloc, dir, id);
    defer alloc.free(req_path);
    const rep_path = try replyPath(alloc, dir, id);
    defer alloc.free(rep_path);

    const body = try buildRequest(alloc, opts, id, rep_path);
    defer alloc.free(body);

    // Written through a temporary name so the answering side never sees a
    // half-written request.
    const tmp_path = try std.fmt.allocPrint(alloc, "{s}.tmp", .{req_path});
    defer alloc.free(tmp_path);
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp_path, .data = body }) catch {
        diag.kind = .connection;
        return Error.Connection;
    };
    std.Io.Dir.cwd().rename(tmp_path, std.Io.Dir.cwd(), req_path, io) catch {
        std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
        diag.kind = .connection;
        return Error.Connection;
    };

    const start = std.Io.Timestamp.now(io, .real);
    const budget_ms: i64 = @as(i64, timeout_s) * std.time.ms_per_s;
    while (true) {
        if (interrupt.requested()) return error.Interrupted;
        const elapsed = @divFloor(std.Io.Timestamp.now(io, .real).nanoseconds - start.nanoseconds, std.time.ns_per_ms);
        if (elapsed > budget_ms) {
            diag.kind = .connection;
            diag.body = try alloc.dupe(u8, "queue: no reply before the timeout");
            return Error.Connection;
        }
        if (std.Io.Dir.cwd().readFileAlloc(io, rep_path, alloc, .limited(64 << 20))) |text| {
            defer alloc.free(text);
            return provider.parseReply(alloc, 200, text, diag);
        } else |_| {}
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(@intCast(poll_ms)), .real) catch {};
    }
}

test "buildRequest carries the system prompt, the items and the bash tool" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var items = std.json.Array.init(a);
    var om: std.json.ObjectMap = .{};
    try om.put(a, "role", .{ .string = "user" });
    try om.put(a, "content", .{ .string = "hello" });
    try items.append(.{ .object = om });

    const opts: provider.CallOpts = .{
        .model = "queue",
        .api_base = "/tmp/zaif-queue-test",
        .api_key = "",
        .system = "be brief",
        .items = &.{ .array = items },
    };

    const body = try buildRequest(gpa, opts, "abc", "/tmp/zaif-queue-test/abc.reply.json");
    defer gpa.free(body);

    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
    try std.testing.expectEqualStrings("abc", parsed.object.get("id").?.string);
    try std.testing.expectEqualStrings("openai-chat", parsed.object.get("format").?.string);
    try std.testing.expectEqualStrings("be brief", parsed.object.get("system").?.string);
    try std.testing.expectEqual(@as(usize, 1), parsed.object.get("items").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 1), parsed.object.get("tools").?.array.items.len);
    const tool_fn = parsed.object.get("tools").?.array.items[0].object.get("function").?.object;
    try std.testing.expectEqualStrings("bash", tool_fn.get("name").?.string);
}

test "call waits for a reply file and parses it" {
    const gpa = std.testing.allocator;
    // Two threads (the caller and the answerer) share this io, so it must be a
    // threaded one: global_single_threaded is documented not to support
    // concurrency, and under load the two threads deadlock on it.
    const io = std.testing.io;

    // A fresh directory per run: a request left behind by an earlier run must
    // not be answered instead of this one.
    const dir = try std.fmt.allocPrint(gpa, ".zig-cache/zaif-queue-test/{d}", .{std.Io.Clock.real.now(io).nanoseconds});
    defer gpa.free(dir);
    std.Io.Dir.cwd().createDirPath(io, dir) catch {};

    var items = std.json.Array.init(gpa);
    defer items.deinit();

    const opts: provider.CallOpts = .{
        .model = "queue",
        .api_base = dir,
        .api_key = "",
        .system = "be brief",
        .items = &.{ .array = items },
    };

    // Stand in for the answering agent: wait for the request, then write a
    // reply in the OpenAI shape.
    const Answerer = struct {
        dir: []const u8,
        io: Io,

        fn run(self: *@This()) void {
            var tries: usize = 0;
            while (tries < 500) : (tries += 1) {
                var dir_it = std.Io.Dir.cwd().openDir(self.io, self.dir, .{ .iterate = true }) catch return;
                defer dir_it.close(self.io);
                var it = dir_it.iterate();
                while (it.next(self.io) catch null) |entry| {
                    if (entry.kind != .file) continue;
                    if (!std.mem.endsWith(u8, entry.name, ".request.json")) continue;
                    const id = entry.name[0 .. entry.name.len - ".request.json".len];
                    const reply = std.fmt.allocPrint(std.heap.page_allocator, "{s}/{s}.reply.json", .{ self.dir, id }) catch return;
                    defer std.heap.page_allocator.free(reply);
                    const body =
                        \\{"choices":[{"message":{"content":"queued answer"},"finish_reason":"stop"}],
                        \\ "usage":{"prompt_tokens":1,"completion_tokens":2}}
                    ;
                    std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = reply, .data = body }) catch return;
                    return;
                }
                std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(10), .real) catch return;
            }
        }
    };

    var answerer = Answerer{ .dir = dir, .io = io };
    const thread = try std.Thread.spawn(.{}, Answerer.run, .{&answerer});
    defer thread.join();

    var diag: provider.Diag = .{};
    var reply = try call(gpa, io, opts, &diag, 10);
    defer reply.deinit();
    try std.testing.expectEqualStrings("queued answer", reply.content);
}
