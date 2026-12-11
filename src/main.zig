//! zaif - a terminal-based personal AI agent.
//!
//! Built from the agent that used to live inside zeg (zeg ai). One bash tool,
//! an editable transcript, two providers and a per-turn meter.

const std = @import("std");
const agent = @import("agent.zig");
const web = @import("web/cli.zig");

const version = "0.2.0";

const Args = struct {
    prompt: ?[]const u8 = null,
    session: []const u8 = "default",
    model: ?[]const u8 = null,
    workdir: ?[]const u8 = null,
    max_cost: ?f64 = null,
    rm: ?[]const u8 = null,
    no_project: bool = false,
    list: bool = false,
    stats: bool = false,
    json: bool = false,
    help: bool = false,
    images: std.ArrayListUnmanaged([]const u8) = .empty,

    // "zaif web ...": the browser gateway.
    web: bool = false,
    web_serve: bool = false,
    web_stop: bool = false,
    web_status: bool = false,
    web_up: bool = false,
    web_down: bool = false,
    web_read_only: bool = false,
    web_ip: ?[]const u8 = null,
    web_port: ?u16 = null,
    web_public_url: ?[]const u8 = null,
    web_base_path: ?[]const u8 = null,
    web_max_connections: ?u32 = null,
    web_terminal_cmd: ?[]const u8 = null,
};

pub fn main(minimal: std.process.Init.Minimal) !void {
    const alloc = std.heap.c_allocator;

    var args_iter = std.process.Args.Iterator.init(minimal.args);
    defer args_iter.deinit();
    _ = args_iter.next() orelse "zaif";

    var args: Args = .{};
    while (args_iter.next()) |arg| {
        if (std.mem.eql(u8, arg, "-p") or std.mem.eql(u8, arg, "--prompt")) {
            args.prompt = args_iter.next() orelse return missingValue("--prompt");
        } else if (std.mem.eql(u8, arg, "--session")) {
            args.session = args_iter.next() orelse return missingValue("--session");
        } else if (std.mem.eql(u8, arg, "--model")) {
            args.model = args_iter.next() orelse return missingValue("--model");
        } else if (std.mem.eql(u8, arg, "--workdir")) {
            args.workdir = args_iter.next() orelse return missingValue("--workdir");
        } else if (std.mem.eql(u8, arg, "--max-cost")) {
            const v = args_iter.next() orelse return missingValue("--max-cost");
            args.max_cost = std.fmt.parseFloat(f64, v) catch {
                std.debug.print("zaif: --max-cost needs a number in USD (got '{s}')\n", .{v});
                std.process.exit(2);
            };
        } else if (std.mem.eql(u8, arg, "-i") or std.mem.eql(u8, arg, "--image")) {
            const img = args_iter.next() orelse return missingValue("--image");
            args.images.append(alloc, img) catch return error.OutOfMemory;
        } else if (std.mem.eql(u8, arg, "--rm")) {
            args.rm = args_iter.next() orelse return missingValue("--rm");
        } else if (std.mem.eql(u8, arg, "--no-project")) {
            args.no_project = true;
        } else if (std.mem.eql(u8, arg, "--list")) {
            args.list = true;
        } else if (std.mem.eql(u8, arg, "--stats")) {
            args.stats = true;
        } else if (std.mem.eql(u8, arg, "--json")) {
            args.json = true;
        } else if (std.mem.eql(u8, arg, "web")) {
            args.web = true;
        } else if (std.mem.eql(u8, arg, "--serve")) {
            args.web = true;
            args.web_serve = true;
        } else if (std.mem.eql(u8, arg, "--stop")) {
            args.web = true;
            args.web_stop = true;
        } else if (std.mem.eql(u8, arg, "--status")) {
            args.web = true;
            args.web_status = true;
        } else if (std.mem.eql(u8, arg, "--up")) {
            args.web = true;
            args.web_up = true;
        } else if (std.mem.eql(u8, arg, "--down")) {
            args.web = true;
            args.web_down = true;
        } else if (std.mem.eql(u8, arg, "--read-only")) {
            args.web_read_only = true;
        } else if (std.mem.eql(u8, arg, "--ip")) {
            args.web_ip = args_iter.next() orelse return missingValue("--ip");
        } else if (std.mem.eql(u8, arg, "--port")) {
            const v = args_iter.next() orelse return missingValue("--port");
            args.web_port = web.parsePort(v) orelse {
                std.debug.print("zaif: --port needs a number from 1 to 65535 (got '{s}')\n", .{v});
                std.process.exit(2);
            };
        } else if (std.mem.eql(u8, arg, "--public-url")) {
            args.web_public_url = args_iter.next() orelse return missingValue("--public-url");
        } else if (std.mem.eql(u8, arg, "--base-path")) {
            args.web_base_path = args_iter.next() orelse return missingValue("--base-path");
        } else if (std.mem.eql(u8, arg, "--terminal-cmd")) {
            args.web_terminal_cmd = args_iter.next() orelse return missingValue("--terminal-cmd");
        } else if (std.mem.eql(u8, arg, "--max-connections")) {
            const v = args_iter.next() orelse return missingValue("--max-connections");
            args.web_max_connections = std.fmt.parseInt(u32, v, 10) catch {
                std.debug.print("zaif: --max-connections needs a number (got '{s}')\n", .{v});
                std.process.exit(2);
            };
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            args.help = true;
        } else if (std.mem.eql(u8, arg, "-V") or std.mem.eql(u8, arg, "--version")) {
            stdoutPrint("zaif {s}\n", .{version});
            return;
        } else {
            std.debug.print("zaif: unknown option: {s}\n", .{arg});
            std.debug.print("Try 'zaif --help'.\n", .{});
            std.process.exit(2);
        }
    }

    if (args.help) {
        printHelp();
        return;
    }

    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    if (args.web) {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();

        // Only --status needs the session list; the others work on the name
        // given with --session.
        var names: std.ArrayList([]const u8) = .empty;
        if (!args.web_serve and !args.web_stop and !args.web_up and !args.web_down) {
            const sessions = agent.listSessionInfos(arena.allocator(), io) catch |err| {
                std.debug.print("zaif: cannot list sessions: {s}\n", .{@errorName(err)});
                std.process.exit(1);
            };
            for (sessions) |s| names.append(arena.allocator(), s.name) catch return error.OutOfMemory;
        }

        web.run(alloc, io, .{
            .serve = args.web_serve,
            .stop = args.web_stop,
            .status = args.web_status,
            .up = args.web_up,
            .down = args.web_down,
            .read_only = args.web_read_only,
            .ip = args.web_ip orelse "127.0.0.1",
            .port = args.web_port orelse 2010,
            .public_url = args.web_public_url,
            .base_path = args.web_base_path orelse "",
            .max_connections = args.web_max_connections orelse 0,
            .terminal_cmd = args.web_terminal_cmd,
            .session = args.session,
        }, names.items) catch |err| {
            std.debug.print("zaif web: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
        return;
    }

    if (args.stats) {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const sessions = agent.listSessionInfos(arena.allocator(), io) catch |err| {
            std.debug.print("zaif: cannot read sessions: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
        if (args.json) {
            printStatsJson(arena.allocator(), sessions);
        } else {
            printStatsText(arena.allocator(), sessions);
        }
        return;
    }

    if (args.list) {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const sessions = agent.listSessionInfos(arena.allocator(), io) catch |err| {
            std.debug.print("zaif: cannot list sessions: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
        if (args.json) {
            printSessionsJson(arena.allocator(), sessions);
            return;
        }
        if (sessions.len == 0) {
            stdoutPrint("no sessions yet (start one with zaif -p \"task\")\n", .{});
        } else {
            for (sessions) |s| {
                if (s.model.len == 0) {
                    stdoutPrint("{s}\t(no runs yet)\n", .{s.name});
                } else if (s.cost_known) {
                    stdoutPrint("{s}\t{s}\tturn {d}\t${d:.2}\n", .{ s.name, s.model, s.turns, s.cost_usd });
                } else {
                    stdoutPrint("{s}\t{s}\tturn {d}\tcost n/a\n", .{ s.name, s.model, s.turns });
                }
            }
        }
        return;
    }

    const code = agent.run(alloc, io, .{
        .session_name = args.session,
        .prompt = args.prompt,
        .model_override = args.model,
        .workdir_override = args.workdir,
        .images = args.images.items,
        .max_cost_override = args.max_cost,
        .no_project = args.no_project,
        .rm = args.rm,
    }) catch |err| {
        std.debug.print("zaif: error: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    std.process.exit(code);
}

fn missingValue(opt: []const u8) noreturn {
    std.debug.print("zaif: {s} requires a value\n", .{opt});
    std.process.exit(2);
}

fn printHelp() void {
    stdoutPrint(
        \\zaif {s} - a terminal-based personal AI agent.
        \\
        \\USAGE:
        \\  zaif -p "TASK" [OPTIONS]     one task, then exit
        \\  zaif                         interactive REPL
        \\  zaif --list [--json]         sessions
        \\  zaif --stats [--json]        spend across sessions
        \\  zaif --rm NAME               delete a session
        \\  zaif web --status            browser gateway and per session access
        \\
        \\WEB (zaif web):
        \\      --serve            run the browser gateway (foreground)
        \\      --stop             stop the recorded gateway
        \\      --status           gateway address, channels, attached browsers
        \\      --up [--read-only] enable the web channel of --session NAME
        \\      --down             disable it
        \\      --ip IP            bind address (default: 127.0.0.1)
        \\      --port N           port (default: 2010)
        \\      --public-url URL   address to advertise in --status
        \\      --base-path P     serve under a path prefix, e.g. /zaif
        \\      --max-connections N  cap simultaneously open browsers (0 = no cap)
        \\      --terminal-cmd CMD  command run in the browser terminal
        \\                          (default: zaif --session NAME; split on spaces)
        \\
        \\OPTIONS:
        \\  -p, --prompt TASK     The task; starts or continues a session
        \\      --session NAME    Agent session (default: default)
        \\      --model M         Override the model for this run
        \\      --workdir DIR     Working directory for the bash tool
        \\      --max-cost USD    Stop before the next request once spent
        \\  -i, --image FILE      Attach an image to the first user message
        \\      --no-project      Do not load AGENTS.md from the workdir
        \\  -h, --help            Show this help
        \\  -V, --version         Show the version
        \\
        \\ENVIRONMENT:
        \\  OPENAI_API_KEY        OpenAI-compatible endpoint (default provider)
        \\  ANTHROPIC_API_KEY     Anthropic Messages API (provider: anthropic)
        \\  ZAIF_AI_DIR           Session directory (default: <cache>/zaif/ai)
        \\  ZAIF_CACHE_DIR        Cache root (default: ~/.cache/zaif)
        \\  ZAIF_PANE_ID          Pane id of the host multiplexer (set by zeg)
        \\  ZAIF_HOST_BIN         Host binary for the pane title (default: zeg)
        \\
        \\Session config: <ZAIF_AI_DIR>/<session>/config.json (model, provider,
        \\api_base, api_key_env, workdir, max_cost_usd, ...). transcript.json and
        \\result.md live next to it. Files are created owner-only (0600).
        \\
        \\The agent runs commands as your user with no sandbox. Read the README
        \\before pointing it at anything you would not run yourself.
        \\
    , .{version});
}

fn printStatsText(alloc: std.mem.Allocator, sessions: []const agent.SessionInfo) void {
    const t = agent.totals(sessions);
    var ib: [32]u8 = undefined;
    var cb: [32]u8 = undefined;
    var ob: [32]u8 = undefined;
    stdoutPrint("sessions: {d}   turns: {d}   cost: ${d:.4}", .{ t.sessions, t.turns, t.cost_usd });
    if (t.cost_known < t.sessions) {
        stdoutPrint(" ({d} of {d} priced; the rest ran a model the price table does not know)", .{ t.cost_known, t.sessions });
    }
    stdoutPrint("\n", .{});
    stdoutPrint("tokens: {s} in ({s} cached), {s} out\n", .{
        agent.humanTokens(&ib, @intCast(t.input_tokens)),
        agent.humanTokens(&cb, @intCast(t.cached_tokens)),
        agent.humanTokens(&ob, @intCast(t.output_tokens)),
    });
    if (sessions.len == 0) {
        stdoutPrint("no sessions yet (start one with zaif -p \"task\")\n", .{});
        return;
    }
    const rows = agent.byModel(alloc, sessions) catch return;
    stdoutPrint("\n{s:<22}  {s:>8}  {s:>5}  {s:>8}  {s:>8}   {s}\n", .{ "model", "sessions", "turns", "in", "out", "cost" });
    var partial = false;
    for (rows) |r| {
        var rib: [32]u8 = undefined;
        var rob: [32]u8 = undefined;
        stdoutPrint("{s:<22}  {d:>8}  {d:>5}  {s:>8}  {s:>8}   ${d:.4}", .{
            r.model,
            r.sessions,
            r.turns,
            agent.humanTokens(&rib, @intCast(r.input_tokens)),
            agent.humanTokens(&rob, @intCast(r.output_tokens)),
            r.cost_usd,
        });
        if (r.cost_known < r.sessions) {
            stdoutPrint(" *", .{});
            partial = true;
        }
        stdoutPrint("\n", .{});
    }
    if (partial) stdoutPrint("\n * this row includes a session with no price\n", .{});
}

fn printStatsJson(alloc: std.mem.Allocator, sessions: []const agent.SessionInfo) void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const t = agent.totals(sessions);
    const rows = agent.byModel(a, sessions) catch return;
    var om: std.json.ObjectMap = .{};
    om.put(a, "sessions", .{ .integer = @intCast(t.sessions) }) catch return;
    om.put(a, "turns", .{ .integer = @intCast(t.turns) }) catch return;
    om.put(a, "input_tokens", .{ .integer = @intCast(t.input_tokens) }) catch return;
    om.put(a, "cached_tokens", .{ .integer = @intCast(t.cached_tokens) }) catch return;
    om.put(a, "output_tokens", .{ .integer = @intCast(t.output_tokens) }) catch return;
    om.put(a, "cost_usd", .{ .float = t.cost_usd }) catch return;
    om.put(a, "priced_sessions", .{ .integer = @intCast(t.cost_known) }) catch return;
    var arr = std.json.Array.init(a);
    for (rows) |r| {
        var mo: std.json.ObjectMap = .{};
        mo.put(a, "model", .{ .string = r.model }) catch continue;
        mo.put(a, "sessions", .{ .integer = @intCast(r.sessions) }) catch continue;
        mo.put(a, "turns", .{ .integer = @intCast(r.turns) }) catch continue;
        mo.put(a, "input_tokens", .{ .integer = @intCast(r.input_tokens) }) catch continue;
        mo.put(a, "cached_tokens", .{ .integer = @intCast(r.cached_tokens) }) catch continue;
        mo.put(a, "output_tokens", .{ .integer = @intCast(r.output_tokens) }) catch continue;
        mo.put(a, "cost_usd", .{ .float = r.cost_usd }) catch continue;
        mo.put(a, "priced_sessions", .{ .integer = @intCast(r.cost_known) }) catch continue;
        arr.append(.{ .object = mo }) catch continue;
    }
    om.put(a, "models", .{ .array = arr }) catch return;
    var aw: std.Io.Writer.Allocating = .init(a);
    std.json.Stringify.value(std.json.Value{ .object = om }, .{ .whitespace = .indent_1 }, &aw.writer) catch return;
    aw.writer.writeAll("\n") catch return;
    stdoutPrint("{s}", .{aw.written()});
}

fn printSessionsJson(alloc: std.mem.Allocator, sessions: []const agent.SessionInfo) void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var arr = std.json.Array.init(a);
    for (sessions) |s| {
        var om: std.json.ObjectMap = .{};
        om.put(a, "name", .{ .string = s.name }) catch continue;
        om.put(a, "model", .{ .string = s.model }) catch continue;
        om.put(a, "turns", .{ .integer = @intCast(s.turns) }) catch continue;
        om.put(a, "cost_usd", .{ .float = s.cost_usd }) catch continue;
        om.put(a, "cost_known", .{ .bool = s.cost_known }) catch continue;
        arr.append(.{ .object = om }) catch continue;
    }
    var aw: std.Io.Writer.Allocating = .init(a);
    std.json.Stringify.value(std.json.Value{ .array = arr }, .{ .whitespace = .indent_1 }, &aw.writer) catch return;
    aw.writer.writeAll("\n") catch return;
    stdoutPrint("{s}", .{aw.written()});
}

fn stdoutPrint(comptime fmt: []const u8, args: anytype) void {
    const Cw = struct {
        extern "c" fn write(fd: i32, buf: [*]const u8, count: usize) isize;
    };
    var buf: [16 * 1024]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch return;
    var written: usize = 0;
    while (written < s.len) {
        const n = Cw.write(1, s.ptr + written, s.len - written);
        if (n <= 0) return;
        written += @as(usize, @intCast(n));
    }
}
