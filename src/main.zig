//! zaif - a terminal-based personal AI agent.
//!
//! Built from the agent that used to live inside zeg (zeg ai). One bash tool,
//! an editable transcript, two providers and a per-turn meter.

const std = @import("std");
const agent = @import("agent.zig");
const web = @import("web/cli.zig");
const skills = @import("skills.zig");
const persona = @import("persona.zig");
const memory = @import("memory.zig");
const recall = @import("recall.zig");
const lifelog = @import("lifelog.zig");
const registry = @import("registry.zig");
const facet = @import("facet.zig");
const attach = @import("attach.zig");
const capabilities = @import("capabilities.zig");
const guard = @import("guard.zig");
const migrate = @import("migrate.zig");
const export_mod = @import("export.zig");
const mcp = @import("mcp.zig");

const version = std.mem.trim(u8, @embedFile("VERSION"), " \r\n");

const Args = struct {
    prompt: ?[]const u8 = null,
    session: []const u8 = "default",
    session_explicit: bool = false,
    model: ?[]const u8 = null,
    workdir: ?[]const u8 = null,
    max_cost: ?f64 = null,
    rm: ?[]const u8 = null,
    no_project: bool = false,
    list: bool = false,
    stats: bool = false,
    skills: bool = false,
    skills_check: bool = false,
    persona: bool = false,
    memory: bool = false,
    recall: bool = false,
    recall_terms: std.ArrayListUnmanaged([]const u8) = .empty,
    facet: bool = false,
    facet_action: ?[]const u8 = null,
    facet_name: ?[]const u8 = null,
    /// --facet NAME: a facet for this run only, not saved to the config.
    facet_override: ?[]const u8 = null,
    log: bool = false,
    commands: bool = false,
    attach: bool = false,
    capabilities: bool = false,
    guard: bool = false,
    mcp: bool = false,
    mcp_action: ?[]const u8 = null,
    mcp_server: ?[]const u8 = null,
    mcp_tool: ?[]const u8 = null,
    mcp_args: ?[]const u8 = null,
    migrate: bool = false,
    migrate_dry_run: bool = false,
    migrate_check: bool = false,
    export_cmd: bool = false,
    export_all: bool = false,
    export_output: ?[]const u8 = null,
    import_cmd: bool = false,
    import_file: ?[]const u8 = null,
    force: bool = false,
    log_limit: ?u32 = null,
    init: bool = false,
    json: bool = false,
    help: bool = false,
    version: bool = false,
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

pub const ParseError = error{ UnknownOption, MissingValue, BadPort, BadCost, BadConnections, BadLimit, OutOfMemory };

/// What the parser was looking at when it gave up, for the CLI message.
pub const ParseFailure = struct {
    option: []const u8 = "",
    value: []const u8 = "",
};

/// The value that follows an option, or error.MissingValue with the option
/// recorded in "failure".
fn optionValue(
    argv: []const []const u8,
    i: *usize,
    option: []const u8,
    failure: *ParseFailure,
) ParseError![]const u8 {
    failure.option = option;
    if (i.* + 1 >= argv.len) return error.MissingValue;
    i.* += 1;
    failure.value = argv[i.*];
    return argv[i.*];
}

/// Parse the command line without argv[0]. The caller reports the failure, so
/// the same parser serves the CLI and its tests.
pub fn parseArgs(
    alloc: std.mem.Allocator,
    argv: []const []const u8,
    failure: *ParseFailure,
) ParseError!Args {
    var args: Args = .{};
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        // Everything after `recall` that is not an option is a query word, even
        // when it happens to spell another subcommand ("log", "web", ...).
        if (args.recall and arg.len > 0 and arg[0] != '-') {
            args.recall_terms.append(alloc, arg) catch return error.OutOfMemory;
            continue;
        }
        if (std.mem.eql(u8, arg, "-p") or std.mem.eql(u8, arg, "--prompt")) {
            args.prompt = try optionValue(argv, &i, "--prompt", failure);
        } else if (std.mem.eql(u8, arg, "--session")) {
            args.session = try optionValue(argv, &i, "--session", failure);
            args.session_explicit = true;
        } else if (std.mem.eql(u8, arg, "--model")) {
            args.model = try optionValue(argv, &i, "--model", failure);
        } else if (std.mem.eql(u8, arg, "--facet")) {
            args.facet_override = try optionValue(argv, &i, "--facet", failure);
        } else if (std.mem.eql(u8, arg, "--workdir")) {
            args.workdir = try optionValue(argv, &i, "--workdir", failure);
        } else if (std.mem.eql(u8, arg, "--max-cost")) {
            const v = try optionValue(argv, &i, "--max-cost", failure);
            args.max_cost = std.fmt.parseFloat(f64, v) catch return error.BadCost;
        } else if (std.mem.eql(u8, arg, "-i") or std.mem.eql(u8, arg, "--image")) {
            const img = try optionValue(argv, &i, "--image", failure);
            args.images.append(alloc, img) catch return error.OutOfMemory;
        } else if (std.mem.eql(u8, arg, "--rm")) {
            args.rm = try optionValue(argv, &i, "--rm", failure);
        } else if (std.mem.eql(u8, arg, "--no-project")) {
            args.no_project = true;
        } else if (std.mem.eql(u8, arg, "--list")) {
            args.list = true;
        } else if (std.mem.eql(u8, arg, "--stats")) {
            args.stats = true;
        } else if (std.mem.eql(u8, arg, "skills")) {
            args.skills = true;
        } else if (std.mem.eql(u8, arg, "--check")) {
            args.skills_check = true;
            args.migrate_check = true;
        } else if (std.mem.eql(u8, arg, "persona")) {
            args.persona = true;
        } else if (std.mem.eql(u8, arg, "memory")) {
            args.memory = true;
        } else if (std.mem.eql(u8, arg, "recall")) {
            args.recall = true;
        } else if (std.mem.eql(u8, arg, "facet")) {
            args.facet = true;
        } else if (args.facet and args.facet_action == null and
            (std.mem.eql(u8, arg, "list") or std.mem.eql(u8, arg, "init") or std.mem.eql(u8, arg, "use")))
        {
            args.facet_action = arg;
        } else if (args.facet and args.facet_action != null and args.facet_name == null and
            !std.mem.eql(u8, args.facet_action.?, "list"))
        {
            args.facet_name = arg;
        } else if (std.mem.eql(u8, arg, "log")) {
            args.log = true;
        } else if (std.mem.eql(u8, arg, "commands")) {
            args.commands = true;
        } else if (std.mem.eql(u8, arg, "attach")) {
            args.attach = true;
        } else if (std.mem.eql(u8, arg, "capabilities")) {
            args.capabilities = true;
        } else if (std.mem.eql(u8, arg, "guard")) {
            args.guard = true;
        } else if (std.mem.eql(u8, arg, "mcp")) {
            args.mcp = true;
        } else if (args.mcp and args.mcp_action == null and
            (std.mem.eql(u8, arg, "list") or std.mem.eql(u8, arg, "call")))
        {
            args.mcp_action = arg;
        } else if (args.mcp and args.mcp_action != null and
            std.mem.eql(u8, args.mcp_action.?, "call") and args.mcp_server == null and
            arg.len > 0 and arg[0] != '-')
        {
            args.mcp_server = arg;
        } else if (args.mcp and args.mcp_action != null and
            std.mem.eql(u8, args.mcp_action.?, "call") and args.mcp_server != null and
            args.mcp_tool == null and arg.len > 0 and arg[0] != '-')
        {
            args.mcp_tool = arg;
        } else if (std.mem.eql(u8, arg, "--args")) {
            args.mcp_args = try optionValue(argv, &i, "--args", failure);
        } else if (std.mem.eql(u8, arg, "migrate")) {
            args.migrate = true;
        } else if (std.mem.eql(u8, arg, "export")) {
            args.export_cmd = true;
        } else if (std.mem.eql(u8, arg, "import")) {
            args.import_cmd = true;
        } else if (std.mem.eql(u8, arg, "--all")) {
            args.export_all = true;
        } else if (std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--output")) {
            args.export_output = try optionValue(argv, &i, "--output", failure);
        } else if (std.mem.eql(u8, arg, "--force")) {
            args.force = true;
        } else if (args.import_cmd and args.import_file == null and arg.len > 0 and arg[0] != '-') {
            args.import_file = arg;
        } else if (std.mem.eql(u8, arg, "--dry-run")) {
            args.migrate_dry_run = true;
        } else if (std.mem.eql(u8, arg, "--limit")) {
            const v = try optionValue(argv, &i, "--limit", failure);
            args.log_limit = std.fmt.parseInt(u32, v, 10) catch return error.BadLimit;
        } else if (std.mem.eql(u8, arg, "--init")) {
            args.init = true;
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
            args.web_ip = try optionValue(argv, &i, "--ip", failure);
        } else if (std.mem.eql(u8, arg, "--port")) {
            const v = try optionValue(argv, &i, "--port", failure);
            args.web_port = web.parsePort(v) orelse return error.BadPort;
        } else if (std.mem.eql(u8, arg, "--public-url")) {
            args.web_public_url = try optionValue(argv, &i, "--public-url", failure);
        } else if (std.mem.eql(u8, arg, "--base-path")) {
            args.web_base_path = try optionValue(argv, &i, "--base-path", failure);
        } else if (std.mem.eql(u8, arg, "--terminal-cmd")) {
            args.web_terminal_cmd = try optionValue(argv, &i, "--terminal-cmd", failure);
        } else if (std.mem.eql(u8, arg, "--max-connections")) {
            const v = try optionValue(argv, &i, "--max-connections", failure);
            args.web_max_connections = std.fmt.parseInt(u32, v, 10) catch return error.BadConnections;
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            args.help = true;
        } else if (std.mem.eql(u8, arg, "-V") or std.mem.eql(u8, arg, "--version")) {
            args.version = true;
        } else {
            failure.option = arg;
            return error.UnknownOption;
        }
    }
    return args;
}

fn printParseFailure(err: ParseError, failure: ParseFailure) void {
    switch (err) {
        error.UnknownOption => {
            std.debug.print("zaif: unknown option: {s}\n", .{failure.option});
            std.debug.print("Try 'zaif --help'.\n", .{});
        },
        error.MissingValue => std.debug.print("zaif: {s} requires a value\n", .{failure.option}),
        error.BadPort => std.debug.print("zaif: --port needs a number from 1 to 65535 (got '{s}')\n", .{failure.value}),
        error.BadCost => std.debug.print("zaif: --max-cost needs a number in USD (got '{s}')\n", .{failure.value}),
        error.BadConnections => std.debug.print("zaif: --max-connections needs a number (got '{s}')\n", .{failure.value}),
        error.BadLimit => std.debug.print("zaif: --limit needs a number (got '{s}')\n", .{failure.value}),
        error.OutOfMemory => std.debug.print("zaif: out of memory\n", .{}),
    }
}

/// A command's exit code (or its chosen exit status on failure).
const CommandRun = *const fn (alloc: std.mem.Allocator, io: std.Io, args: *const Args) anyerror!u8;

/// One row of the subcommand dispatch table.
const Command = struct {
    name: []const u8,
    description: []const u8,
    matches: *const fn (args: *const Args) bool,
    run: CommandRun,
};

/// Subcommands in dispatch order: when the args name several of them, the
/// first match wins. --help has its own order in usage_lines.
const commands = [_]Command{
    .{
        .name = "web",
        .description = "browser gateway and per session access",
        .matches = matchesWeb,
        .run = runWeb,
    },
    .{
        .name = "mcp",
        .description = "the configured MCP servers and the tools they list",
        .matches = matchesMcp,
        .run = runMcp,
    },
    .{
        .name = "persona",
        .description = "show the persona file a run would read",
        .matches = matchesPersona,
        .run = runPersona,
    },
    .{
        .name = "migrate",
        .description = "upgrade session files to the current format",
        .matches = matchesMigrate,
        .run = runMigrate,
    },
    .{
        .name = "export",
        .description = "write a session (or all sessions) to a tar.gz archive",
        .matches = matchesExport,
        .run = runExport,
    },
    .{
        .name = "import",
        .description = "restore a session archive into this AI directory",
        .matches = matchesImport,
        .run = runImport,
    },
    .{
        .name = "facet",
        .description = "list the persona facets in <AI root>/facets",
        .matches = matchesFacet,
        .run = runFacet,
    },
    .{
        .name = "log",
        .description = "the life log: one line per finished task",
        .matches = matchesLog,
        .run = runLog,
    },
    .{
        .name = "commands",
        .description = "commands that have paid off before",
        .matches = matchesCommands,
        .run = runCommands,
    },
    .{
        .name = "memory",
        .description = "show the long-term memory index a run would read",
        .matches = matchesMemory,
        .run = runMemory,
    },
    .{
        .name = "recall",
        .description = "search memory, notes, transcript, life log and results",
        .matches = matchesRecall,
        .run = runRecall,
    },
    .{
        .name = "skills",
        .description = "list the skills a run would see, flag bad files",
        .matches = matchesSkills,
        .run = runSkills,
    },
    .{
        .name = "stats",
        .description = "spend across sessions",
        .matches = matchesStats,
        .run = runStats,
    },
    .{
        .name = "list",
        .description = "sessions",
        .matches = matchesList,
        .run = runList,
    },
    .{
        .name = "attach",
        .description = "attach another terminal to a running REPL",
        .matches = matchesAttach,
        .run = runAttach,
    },
    .{
        .name = "capabilities",
        .description = "the effective capability summary of a session",
        .matches = matchesCapabilities,
        .run = runCapabilities,
    },
    .{
        .name = "guard",
        .description = "the instruction guard: protected files and what changed last run",
        .matches = matchesGuard,
        .run = runGuard,
    },
};

fn matchesWeb(args: *const Args) bool {
    return args.web;
}

fn matchesMcp(args: *const Args) bool {
    return args.mcp;
}

fn matchesPersona(args: *const Args) bool {
    return args.persona;
}

fn matchesMigrate(args: *const Args) bool {
    return args.migrate;
}

fn matchesExport(args: *const Args) bool {
    return args.export_cmd;
}

fn matchesImport(args: *const Args) bool {
    return args.import_cmd;
}

fn matchesFacet(args: *const Args) bool {
    return args.facet;
}

fn matchesLog(args: *const Args) bool {
    return args.log;
}

fn matchesCommands(args: *const Args) bool {
    return args.commands;
}

fn matchesMemory(args: *const Args) bool {
    return args.memory;
}

fn matchesRecall(args: *const Args) bool {
    return args.recall;
}

fn matchesSkills(args: *const Args) bool {
    return args.skills;
}

fn matchesStats(args: *const Args) bool {
    return args.stats;
}

fn matchesList(args: *const Args) bool {
    return args.list;
}

fn matchesAttach(args: *const Args) bool {
    return args.attach;
}

fn matchesCapabilities(args: *const Args) bool {
    return args.capabilities;
}

fn matchesGuard(args: *const Args) bool {
    return args.guard;
}

/// Run the first command the parsed args select, then exit with its code.
/// Returns when no table command matched: that is the task/REPL path.
/// Command failures share one "zaif <name>: <error>" line; error.Reported is
/// for commands that already printed a more specific message.
fn dispatch(alloc: std.mem.Allocator, io: std.Io, args: *const Args) void {
    for (commands) |cmd| {
        if (!cmd.matches(args)) continue;
        const code = cmd.run(alloc, io, args) catch |err| {
            if (err != error.Reported) {
                std.debug.print("zaif {s}: {s}\n", .{ cmd.name, @errorName(err) });
            }
            std.process.exit(1);
        };
        std.process.exit(code);
    }
}

fn runWeb(alloc: std.mem.Allocator, io: std.Io, args: *const Args) anyerror!u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    // Only --status needs the session list; the others work on the name
    // given with --session.
    var names: std.ArrayList([]const u8) = .empty;
    if (!args.web_serve and !args.web_stop and !args.web_up and !args.web_down) {
        const sessions = agent.listSessionInfos(arena.allocator(), io) catch |err| {
            std.debug.print("zaif: cannot list sessions: {s}\n", .{@errorName(err)});
            return error.Reported;
        };
        for (sessions) |s| names.append(arena.allocator(), s.name) catch return error.OutOfMemory;
    }

    try web.run(alloc, io, .{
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
    }, names.items);
    return 0;
}

fn runMcp(alloc: std.mem.Allocator, io: std.Io, args: *const Args) anyerror!u8 {
    const code = try mcp.run(alloc, io, .{
        .action = args.mcp_action,
        .server = args.mcp_server,
        .tool = args.mcp_tool,
        .args_json = args.mcp_args,
        .session = args.session,
        .json = args.json,
    });
    return code;
}

fn runPersona(alloc: std.mem.Allocator, io: std.Io, args: *const Args) anyerror!u8 {
    const code = try persona.run(alloc, io, .{
        .session = args.session,
        .json = args.json,
        .init = args.init,
    });
    return code;
}

fn runMigrate(alloc: std.mem.Allocator, io: std.Io, args: *const Args) anyerror!u8 {
    const code = try migrate.run(alloc, io, .{
        .session = if (args.session_explicit) args.session else null,
        .dry_run = args.migrate_dry_run,
        .check_only = args.migrate_check,
    });
    return code;
}

fn runExport(alloc: std.mem.Allocator, io: std.Io, args: *const Args) anyerror!u8 {
    const code = try export_mod.runExport(alloc, io, .{
        .session = if (args.session_explicit) args.session else null,
        .all = args.export_all,
        .output = args.export_output,
        .json = args.json,
        .zaif_version = version,
    });
    return code;
}

fn runImport(alloc: std.mem.Allocator, io: std.Io, args: *const Args) anyerror!u8 {
    const file = args.import_file orelse {
        std.debug.print("zaif import: needs an archive file (zaif import FILE [--session NAME] [--force])\n", .{});
        return 2;
    };
    const code = try export_mod.runImport(alloc, io, .{
        .file = file,
        .rename = if (args.session_explicit) args.session else null,
        .force = args.force,
        .json = args.json,
    });
    return code;
}

fn runFacet(alloc: std.mem.Allocator, io: std.Io, args: *const Args) anyerror!u8 {
    const code = try facet.run(alloc, io, .{
        .action = args.facet_action,
        .name = args.facet_name,
        .session = if (args.session_explicit) args.session else null,
        .json = args.json,
    });
    return code;
}

fn runLog(alloc: std.mem.Allocator, io: std.Io, args: *const Args) anyerror!u8 {
    const code = try lifelog.run(alloc, io, .{
        .session = if (args.session_explicit) args.session else null,
        .json = args.json,
        .limit = args.log_limit,
    });
    return code;
}

fn runCommands(alloc: std.mem.Allocator, io: std.Io, args: *const Args) anyerror!u8 {
    const code = try registry.run(alloc, io, .{ .json = args.json });
    return code;
}

fn runMemory(alloc: std.mem.Allocator, io: std.Io, args: *const Args) anyerror!u8 {
    const code = try memory.run(alloc, io, .{
        .session = args.session,
        .json = args.json,
        .init = args.init,
    });
    return code;
}

fn runRecall(alloc: std.mem.Allocator, io: std.Io, args: *const Args) anyerror!u8 {
    const query = std.mem.join(alloc, " ", args.recall_terms.items) catch return error.OutOfMemory;
    defer alloc.free(query);
    const code = try recall.run(alloc, io, .{
        .query = query,
        .session = args.session,
        .json = args.json,
        .limit = args.log_limit,
    });
    return code;
}

fn runSkills(alloc: std.mem.Allocator, io: std.Io, args: *const Args) anyerror!u8 {
    const code = try skills.run(alloc, io, .{
        .session = if (args.session.len > 0 and !std.mem.eql(u8, args.session, "default")) args.session else if (args.session_explicit) args.session else null,
        .json = args.json,
        .check_only = args.skills_check,
    });
    return code;
}

fn runStats(alloc: std.mem.Allocator, io: std.Io, args: *const Args) anyerror!u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const sessions = agent.listSessionInfos(arena.allocator(), io) catch |err| {
        std.debug.print("zaif: cannot read sessions: {s}\n", .{@errorName(err)});
        return error.Reported;
    };
    if (args.json) {
        printStatsJson(arena.allocator(), sessions);
    } else {
        printStatsText(arena.allocator(), sessions);
    }
    return 0;
}

fn runList(alloc: std.mem.Allocator, io: std.Io, args: *const Args) anyerror!u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const sessions = agent.listSessionInfos(arena.allocator(), io) catch |err| {
        std.debug.print("zaif: cannot list sessions: {s}\n", .{@errorName(err)});
        return error.Reported;
    };
    if (args.json) {
        printSessionsJson(arena.allocator(), sessions);
        return 0;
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
    return 0;
}

fn runAttach(alloc: std.mem.Allocator, io: std.Io, args: *const Args) anyerror!u8 {
    const code = try attach.run(alloc, io, args.session);
    return code;
}

fn runCapabilities(alloc: std.mem.Allocator, io: std.Io, args: *const Args) anyerror!u8 {
    const code = try capabilities.run(alloc, io, .{
        .session = args.session,
        .json = args.json,
    });
    return code;
}

fn runGuard(alloc: std.mem.Allocator, io: std.Io, args: *const Args) anyerror!u8 {
    const code = try guard.run(alloc, io, .{
        .session = args.session,
        .json = args.json,
    });
    return code;
}

pub fn main(minimal: std.process.Init.Minimal) !void {
    const alloc = std.heap.c_allocator;

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(alloc);
    var args_iter = std.process.Args.Iterator.init(minimal.args);
    defer args_iter.deinit();
    _ = args_iter.next() orelse "zaif";
    while (args_iter.next()) |arg| argv.append(alloc, arg) catch return error.OutOfMemory;

    var failure: ParseFailure = .{};
    const args = parseArgs(alloc, argv.items, &failure) catch |err| {
        printParseFailure(err, failure);
        std.process.exit(2);
    };

    if (args.version) {
        stdoutPrint("zaif {s}\n", .{version});
        return;
    }

    if (args.help) {
        printHelp();
        return;
    }

    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    dispatch(alloc, io, &args);

    const code = agent.run(alloc, io, .{
        .session_name = args.session,
        .prompt = args.prompt,
        .model_override = args.model,
        .facet_override = args.facet_override,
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

/// One row of the --help USAGE block. "command" ties the row to the dispatch
/// table so a test can check that every command still has help. For a
/// command's main row the description is the same string as Command.description.
const UsageLine = struct {
    usage: []const u8,
    description: []const u8,
    command: ?[]const u8 = null,
    same_line: bool = false,
    column: u8 = 31,
};

/// The --help USAGE block in display order. Rows that do not fit their
/// description on the same line put it on the next line at column 31.
const usage_lines = [_]UsageLine{
    .{ .usage = "zaif -p \"TASK\" [OPTIONS]", .description = "one task, then exit", .same_line = true },
    .{ .usage = "zaif", .description = "interactive REPL", .same_line = true },
    .{ .command = "list", .usage = "zaif --list [--json]", .description = "sessions", .same_line = true },
    .{ .command = "stats", .usage = "zaif --stats [--json]", .description = "spend across sessions", .same_line = true },
    .{ .command = "skills", .usage = "zaif skills [--json] [--check] [--session NAME]", .description = "list the skills a run would see, flag bad files" },
    .{ .command = "persona", .usage = "zaif persona [--session NAME] [--json]", .description = "show the persona file a run would read" },
    .{ .command = "persona", .usage = "zaif persona --init [--session NAME]", .description = "write a starter persona.md for that session" },
    .{ .command = "memory", .usage = "zaif memory [--session NAME] [--json]", .description = "show the long-term memory index a run would read" },
    .{ .command = "memory", .usage = "zaif memory --init [--session NAME]", .description = "write a starter memory index for that session" },
    .{ .command = "recall", .usage = "zaif recall QUERY [--json] [--limit N] [--session NAME]", .description = "search memory, notes, transcript, life log and results" },
    .{ .command = "facet", .usage = "zaif facet list [--json] [--session NAME]", .description = "list the persona facets in <AI root>/facets" },
    .{ .command = "facet", .usage = "zaif facet init NAME", .description = "write a starter facet file", .same_line = true },
    .{ .command = "facet", .usage = "zaif facet use NAME [--session NAME]", .description = "set the facet of that session (shared memory)" },
    .{ .command = "log", .usage = "zaif log [--json] [--limit N] [--session NAME]", .description = "the life log: one line per finished task" },
    .{ .command = "commands", .usage = "zaif commands [--json]", .description = "commands that have paid off before", .same_line = true, .column = 30 },
    .{ .usage = "zaif --rm NAME", .description = "delete a session", .same_line = true },
    .{ .command = "attach", .usage = "zaif attach --session NAME", .description = "attach another terminal to a running REPL", .same_line = true },
    .{ .command = "migrate", .usage = "zaif migrate [--session NAME] [--dry-run] [--check]", .description = "upgrade session files to the current format" },
    .{ .command = "export", .usage = "zaif export [--session NAME] [--all] [-o FILE] [--json]", .description = "write a session (or all sessions) to a tar.gz archive" },
    .{ .command = "import", .usage = "zaif import FILE [--session NAME] [--force] [--json]", .description = "restore a session archive into this AI directory" },
    .{ .command = "web", .usage = "zaif web --status", .description = "browser gateway and per session access", .same_line = true },
    .{ .command = "capabilities", .usage = "zaif capabilities [--session NAME] [--json]", .description = "the effective capability summary of a session" },
    .{ .command = "guard", .usage = "zaif guard [--session NAME] [--json]", .description = "the instruction guard: protected files and what changed last run" },
    .{ .command = "mcp", .usage = "zaif mcp list [--json] [--session NAME]", .description = "the configured MCP servers and the tools they list" },
    .{ .command = "mcp", .usage = "zaif mcp call SERVER TOOL [--args JSON]", .description = "call one MCP tool; prints its text, exits 1 on isError" },
};

const help_spaces = "                               ";

fn printUsageLine(line: UsageLine) void {
    if (line.same_line) {
        const gap: usize = @as(usize, line.column) - 2 - line.usage.len;
        stdoutPrint("  {s}{s}{s}\n", .{ line.usage, help_spaces[0..gap], line.description });
    } else {
        stdoutPrint("  {s}\n{s}{s}\n", .{ line.usage, help_spaces[0..], line.description });
    }
}

fn printHelp() void {
    stdoutPrint("zaif {s} - a terminal-based personal AI agent.\n\nUSAGE:\n", .{version});
    for (usage_lines) |line| printUsageLine(line);
    stdoutPrint(
        \\
        \\ATTACH (zaif attach):
        \\      --session NAME     session of the running REPL (default: default)
        \\      Ctrl+C asks the running task to stop; Ctrl+D detaches; the REPL
        \\      keeps running and the session lock stays with it.
        \\
        \\MIGRATE (zaif migrate):
        \\      --session NAME     only this session (default: every session)
        \\      --dry-run          show what would change; write nothing
        \\      --check            exit 1 if any session needs migration
        \\
        \\EXPORT / IMPORT:
        \\      --all              export: every session in one archive
        \\  -o, --output FILE      export: archive to write (default: zaif-<session>.tar.gz,
        \\                          or zaif-all.tar.gz with --all)
        \\      --session NAME     export: the session; import: rename a single-session archive
        \\      --force            import: replace an existing session (refused while busy)
        \\  --json                 print what was exported or imported as JSON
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
        \\MCP (zaif mcp):
        \\      list               servers -> tools from their tools/list (no model call)
        \\      call SERVER TOOL   tools/call; the text content goes to stdout
        \\      --args JSON        arguments object for tools/call (default: {{}})
        \\      --json             with list: servers, tools, descriptions, inputSchema
        \\      --session NAME     whose config.json mcp_servers to read (default: default)
        \\RECALL (zaif recall):
        \\      QUERY              words that must all occur on one line (case-insensitive)
        \\      --limit N          hits to print (default 10, 0 = up to 100)
        \\      --session NAME     session whose memory and transcript to search
        \\      --json             print [{{path, line, text, score}}]
        \\
        \\OPTIONS:
        \\  -p, --prompt TASK     The task; starts or continues a session
        \\      --session NAME    Agent session (default: default)
        \\      --model M         Override the model for this run
        \\      --facet NAME      Use this persona facet for this run only (not saved)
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
        \\  TMUX, TMUX_PANE       Inside tmux, set the pane title with select-pane
        \\
        \\Session config: <ZAIF_AI_DIR>/<session>/config.json (model, provider,
        \\api_base, api_key_env, workdir, max_cost_usd, ...). transcript.json and
        \\state/meta.json are format version 1 (docs/session-format.md); the run's
        \\result is log/result.md. Files are created owner-only (0600).
        \\
        \\By default the agent runs commands as your user with no sandbox. Set
        \\"sandbox" in config.json (read-only or workspace) to bound its file
        \\writes and network. Read the README before pointing it at anything you
        \\would not run yourself.
        \\
    , .{});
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

test "zaif main parses a task run" {
    const alloc = std.testing.allocator;
    var failure: ParseFailure = .{};
    var args = try parseArgs(
        alloc,
        &.{ "-p", "fix the failing test", "--session", "dev", "--max-cost", "1.5", "-i", "a.png", "-i", "b.png" },
        &failure,
    );
    defer args.images.deinit(alloc);
    try std.testing.expectEqualStrings("fix the failing test", args.prompt.?);
    try std.testing.expectEqualStrings("dev", args.session);
    try std.testing.expectEqual(@as(?f64, 1.5), args.max_cost);
    try std.testing.expectEqual(@as(usize, 2), args.images.items.len);
    try std.testing.expect(!args.web);
    try std.testing.expect(!args.help);
}

test "zaif main parses the web flags" {
    const alloc = std.testing.allocator;
    var failure: ParseFailure = .{};
    var args = try parseArgs(
        alloc,
        &.{ "web", "--serve", "--ip", "0.0.0.0", "--port", "2019", "--public-url", "https://x.example", "--base-path", "/zaif", "--max-connections", "4", "--terminal-cmd", "/bin/cat" },
        &failure,
    );
    defer args.images.deinit(alloc);
    try std.testing.expect(args.web);
    try std.testing.expect(args.web_serve);
    try std.testing.expectEqualStrings("0.0.0.0", args.web_ip.?);
    try std.testing.expectEqual(@as(?u16, 2019), args.web_port);
    try std.testing.expectEqualStrings("https://x.example", args.web_public_url.?);
    try std.testing.expectEqualStrings("/zaif", args.web_base_path.?);
    try std.testing.expectEqual(@as(?u32, 4), args.web_max_connections);
    try std.testing.expectEqualStrings("/bin/cat", args.web_terminal_cmd.?);

    var up = try parseArgs(alloc, &.{ "--session", "dev", "--up", "--read-only" }, &failure);
    defer up.images.deinit(alloc);
    try std.testing.expect(up.web);
    try std.testing.expect(up.web_up);
    try std.testing.expect(up.web_read_only);
    try std.testing.expectEqualStrings("dev", up.session);
}

test "zaif main rejects what it cannot use" {
    const alloc = std.testing.allocator;

    var failure: ParseFailure = .{};
    try std.testing.expectError(error.UnknownOption, parseArgs(alloc, &.{"--nope"}, &failure));
    try std.testing.expectEqualStrings("--nope", failure.option);

    failure = .{};
    try std.testing.expectError(error.MissingValue, parseArgs(alloc, &.{"--session"}, &failure));
    try std.testing.expectEqualStrings("--session", failure.option);

    failure = .{};
    try std.testing.expectError(error.BadPort, parseArgs(alloc, &.{ "web", "--port", "http" }, &failure));
    try std.testing.expectEqualStrings("http", failure.value);

    failure = .{};
    try std.testing.expectError(error.BadCost, parseArgs(alloc, &.{ "--max-cost", "lots" }, &failure));

    failure = .{};
    try std.testing.expectError(error.BadConnections, parseArgs(alloc, &.{ "web", "--max-connections", "-1" }, &failure));
}

test "zaif main parses attach with a session" {
    const alloc = std.testing.allocator;
    var failure: ParseFailure = .{};
    var args = try parseArgs(alloc, &.{ "attach", "--session", "dev" }, &failure);
    defer args.images.deinit(alloc);
    try std.testing.expect(args.attach);
    try std.testing.expect(args.session_explicit);
    try std.testing.expectEqualStrings("dev", args.session);
    try std.testing.expect(args.prompt == null);

    var plain = try parseArgs(alloc, &.{ "--session", "dev" }, &failure);
    defer plain.images.deinit(alloc);
    try std.testing.expect(!plain.attach);
}

test "zaif main keeps the defaults when nothing is given" {
    const alloc = std.testing.allocator;
    var failure: ParseFailure = .{};
    var args = try parseArgs(alloc, &.{}, &failure);
    defer args.images.deinit(alloc);
    try std.testing.expectEqualStrings("default", args.session);
    try std.testing.expect(args.prompt == null);
    try std.testing.expect(!args.web);
}

test "zaif main parses facet list, init and use" {
    const alloc = std.testing.allocator;
    var failure: ParseFailure = .{};

    var list = try parseArgs(alloc, &.{ "facet", "list", "--json", "--session", "dev" }, &failure);
    defer list.images.deinit(alloc);
    try std.testing.expect(list.facet);
    try std.testing.expectEqualStrings("list", list.facet_action.?);
    try std.testing.expect(list.facet_name == null);
    try std.testing.expect(list.json);
    try std.testing.expectEqualStrings("dev", list.session);

    var init = try parseArgs(alloc, &.{ "facet", "init", "engineer" }, &failure);
    defer init.images.deinit(alloc);
    try std.testing.expectEqualStrings("init", init.facet_action.?);
    try std.testing.expectEqualStrings("engineer", init.facet_name.?);

    var use = try parseArgs(alloc, &.{ "facet", "use", "engineer", "--session", "dev" }, &failure);
    defer use.images.deinit(alloc);
    try std.testing.expectEqualStrings("use", use.facet_action.?);
    try std.testing.expectEqualStrings("engineer", use.facet_name.?);
    try std.testing.expectEqualStrings("dev", use.session);
}

test "zaif main parses the --facet override" {
    const alloc = std.testing.allocator;
    var failure: ParseFailure = .{};

    var args = try parseArgs(alloc, &.{ "-p", "hi", "--facet", "engineer" }, &failure);
    defer args.images.deinit(alloc);
    try std.testing.expectEqualStrings("engineer", args.facet_override.?);
    try std.testing.expect(!args.facet);
    try std.testing.expectEqualStrings("hi", args.prompt.?);

    var repl = try parseArgs(alloc, &.{ "--facet", "poet", "--session", "dev" }, &failure);
    defer repl.images.deinit(alloc);
    try std.testing.expectEqualStrings("poet", repl.facet_override.?);
    try std.testing.expectEqualStrings("dev", repl.session);
    try std.testing.expect(repl.prompt == null);

    failure = .{};
    try std.testing.expectError(error.MissingValue, parseArgs(alloc, &.{"--facet"}, &failure));
    try std.testing.expectEqualStrings("--facet", failure.option);
}

test "zaif main parses capabilities with a session and json" {
    const alloc = std.testing.allocator;
    var failure: ParseFailure = .{};
    var args = try parseArgs(alloc, &.{ "capabilities", "--session", "dev", "--json" }, &failure);
    defer args.images.deinit(alloc);
    try std.testing.expect(args.capabilities);
    try std.testing.expect(args.json);
    try std.testing.expectEqualStrings("dev", args.session);
    try std.testing.expect(args.prompt == null);

    var plain = try parseArgs(alloc, &.{"capabilities"}, &failure);
    defer plain.images.deinit(alloc);
    try std.testing.expect(plain.capabilities);
    try std.testing.expectEqualStrings("default", plain.session);
}

test "zaif main parses the instruction guard command" {
    const alloc = std.testing.allocator;
    var failure: ParseFailure = .{};
    var args = try parseArgs(alloc, &.{ "guard", "--session", "dev", "--json" }, &failure);
    defer args.images.deinit(alloc);
    try std.testing.expect(args.guard);
    try std.testing.expect(args.json);
    try std.testing.expectEqualStrings("dev", args.session);
    try std.testing.expect(args.prompt == null);

    var plain = try parseArgs(alloc, &.{"guard"}, &failure);
    defer plain.images.deinit(alloc);
    try std.testing.expect(plain.guard);
    try std.testing.expectEqualStrings("default", plain.session);
}

test "zaif main has a build version" {
    try std.testing.expect(version.len > 0);
    try std.testing.expect(std.mem.indexOfAny(u8, version, " \t\r\n") == null);
}

test "zaif main parses the command registry command" {
    const alloc = std.testing.allocator;
    var failure: ParseFailure = .{};
    var args = try parseArgs(alloc, &.{ "commands", "--json" }, &failure);
    defer args.images.deinit(alloc);
    try std.testing.expect(args.commands);
    try std.testing.expect(args.json);
    try std.testing.expect(args.prompt == null);

    var plain = try parseArgs(alloc, &.{"commands"}, &failure);
    defer plain.images.deinit(alloc);
    try std.testing.expect(plain.commands);
    try std.testing.expect(!plain.json);
}

test "zaif main parses migrate flags" {
    const alloc = std.testing.allocator;
    var failure: ParseFailure = .{};
    var args = try parseArgs(alloc, &.{ "migrate", "--session", "old", "--dry-run", "--check" }, &failure);
    defer args.images.deinit(alloc);
    try std.testing.expect(args.migrate);
    try std.testing.expect(args.migrate_dry_run);
    try std.testing.expect(args.migrate_check);
    try std.testing.expect(args.session_explicit);
    try std.testing.expectEqualStrings("old", args.session);
    try std.testing.expect(args.prompt == null);

    var all = try parseArgs(alloc, &.{"migrate"}, &failure);
    defer all.images.deinit(alloc);
    try std.testing.expect(all.migrate);
    try std.testing.expect(!all.session_explicit);

    var check = try parseArgs(alloc, &.{ "skills", "--check" }, &failure);
    defer check.images.deinit(alloc);
    try std.testing.expect(check.skills);
    try std.testing.expect(check.skills_check);
}

test "zaif main parses export and import" {
    const alloc = std.testing.allocator;
    var failure: ParseFailure = .{};

    var exp = try parseArgs(alloc, &.{ "export", "--session", "dev", "-o", "dev.tar.gz", "--json" }, &failure);
    defer exp.images.deinit(alloc);
    try std.testing.expect(exp.export_cmd);
    try std.testing.expect(!exp.import_cmd);
    try std.testing.expect(exp.session_explicit);
    try std.testing.expectEqualStrings("dev", exp.session);
    try std.testing.expectEqualStrings("dev.tar.gz", exp.export_output.?);
    try std.testing.expect(exp.json);
    try std.testing.expect(exp.prompt == null);

    var all = try parseArgs(alloc, &.{ "export", "--all" }, &failure);
    defer all.images.deinit(alloc);
    try std.testing.expect(all.export_cmd);
    try std.testing.expect(all.export_all);
    try std.testing.expect(!all.session_explicit);

    var imp = try parseArgs(alloc, &.{ "import", "backup.tar.gz", "--session", "restored", "--force" }, &failure);
    defer imp.images.deinit(alloc);
    try std.testing.expect(imp.import_cmd);
    try std.testing.expectEqualStrings("backup.tar.gz", imp.import_file.?);
    try std.testing.expectEqualStrings("restored", imp.session);
    try std.testing.expect(imp.session_explicit);
    try std.testing.expect(imp.force);

    var bare = try parseArgs(alloc, &.{"import"}, &failure);
    defer bare.images.deinit(alloc);
    try std.testing.expect(bare.import_cmd);
    try std.testing.expect(bare.import_file == null);
}

test "zaif main parses recall terms, limit and session" {
    const alloc = std.testing.allocator;
    var failure: ParseFailure = .{};
    var args = try parseArgs(alloc, &.{ "recall", "terse", "answers", "--json", "--limit", "5", "--session", "dev" }, &failure);
    defer args.images.deinit(alloc);
    defer args.recall_terms.deinit(alloc);
    try std.testing.expect(args.recall);
    try std.testing.expectEqual(@as(usize, 2), args.recall_terms.items.len);
    try std.testing.expectEqualStrings("terse", args.recall_terms.items[0]);
    try std.testing.expectEqualStrings("answers", args.recall_terms.items[1]);
    try std.testing.expect(args.json);
    try std.testing.expectEqual(@as(?u32, 5), args.log_limit);
    try std.testing.expectEqualStrings("dev", args.session);

    // A query word that is also a subcommand is still a query word.
    var word = try parseArgs(alloc, &.{ "recall", "log", "--limit", "2" }, &failure);
    defer word.images.deinit(alloc);
    defer word.recall_terms.deinit(alloc);
    try std.testing.expect(word.recall and !word.log);
    try std.testing.expectEqualStrings("log", word.recall_terms.items[0]);
}

test "zaif main parses the mcp list and call commands" {
    const alloc = std.testing.allocator;
    var failure: ParseFailure = .{};

    var list = try parseArgs(alloc, &.{ "mcp", "list", "--json", "--session", "dev" }, &failure);
    defer list.images.deinit(alloc);
    try std.testing.expect(list.mcp);
    try std.testing.expectEqualStrings("list", list.mcp_action.?);
    try std.testing.expect(list.json);
    try std.testing.expectEqualStrings("dev", list.session);
    try std.testing.expect(list.mcp_server == null);

    var call = try parseArgs(alloc, &.{ "mcp", "call", "fs", "read_file", "--args", "{\"path\":\"/tmp\"}", "--session", "dev" }, &failure);
    defer call.images.deinit(alloc);
    try std.testing.expect(call.mcp);
    try std.testing.expectEqualStrings("call", call.mcp_action.?);
    try std.testing.expectEqualStrings("fs", call.mcp_server.?);
    try std.testing.expectEqualStrings("read_file", call.mcp_tool.?);
    try std.testing.expectEqualStrings("{\"path\":\"/tmp\"}", call.mcp_args.?);
    try std.testing.expect(call.prompt == null);
}

test "zaif main command table is unique and has a usage line" {
    for (commands, 0..) |cmd, i| {
        for (commands[i + 1 ..]) |other| {
            try std.testing.expect(!std.mem.eql(u8, cmd.name, other.name));
        }
        var has_usage = false;
        var has_description = false;
        for (usage_lines) |line| {
            const name = line.command orelse continue;
            if (!std.mem.eql(u8, name, cmd.name)) continue;
            has_usage = true;
            if (std.mem.eql(u8, line.description, cmd.description)) has_description = true;
        }
        try std.testing.expect(has_usage);
        try std.testing.expect(has_description);
    }

    for (usage_lines) |line| {
        const name = line.command orelse continue;
        var known = false;
        for (commands) |cmd| {
            if (std.mem.eql(u8, cmd.name, name)) {
                known = true;
                break;
            }
        }
        try std.testing.expect(known);
    }

    // Inline descriptions have room after the usage text.
    for (usage_lines) |line| {
        if (line.same_line) try std.testing.expect(@as(usize, line.column) > 2 + line.usage.len);
    }
}
