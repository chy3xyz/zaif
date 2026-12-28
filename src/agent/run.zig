//! Run the headless agent loop or the interactive REPL. Returns the exit code.

const std = @import("std");
const Io = std.Io;
const config = @import("../config.zig");
const facet = @import("../facet.zig");
const interrupt = @import("../interrupt.zig");
const mcp = @import("../mcp.zig");
const memory_mod = @import("../memory.zig");
const meter = @import("../meter.zig");
const prompt_text = @import("../prompt.zig");
const registry = @import("../registry.zig");
const sandbox = @import("../sandbox.zig");
const session = @import("../session.zig");
const types = @import("ctx.zig");
const env = @import("env.zig");
const images = @import("images.zig");
const lifecycle = @import("lifecycle.zig");
const output = @import("output.zig");
const prompt_mod = @import("prompt.zig");
const repl = @import("repl.zig");
const task = @import("task.zig");
const transcript = @import("transcript.zig");
const util = @import("util.zig");

const RunOpts = types.RunOpts;
const Agent = types.Agent;
const Ctx = types.Ctx;
const loadSessionConfig = config.loadSessionConfig;
const renderPrompt = prompt_text.renderPrompt;
const detectTools = prompt_text.detectTools;
const buildEscalationNote = prompt_text.buildEscalationNote;
const resolveProfile = prompt_text.resolveProfile;
const loadProjectInstructions = prompt_text.loadProjectInstructions;
const loadMeta = session.loadMeta;
const resolvePaths = session.resolvePaths;
const removeSession = session.removeSession;
const inheritEnviron = env.inheritEnviron;
const pushUserItemWithImages = images.pushUserItemWithImages;
const recordLifeLog = lifecycle.recordLifeLog;
const stderrPrint = output.stderrPrint;
const stdoutWriteAll = output.stdoutWriteAll;
const composeSystemPrompt = prompt_mod.composeSystemPrompt;
const runRepl = repl.runRepl;
const runTask = task.runTask;
const loadTranscript = transcript.loadTranscript;
const ensureDirAll = util.ensureDirAll;
const chmodOwnerOnly = util.chmodOwnerOnly;
const nowMs = util.nowMs;
const sha256Hex = util.sha256Hex;
const currentDirAlloc = util.currentDirAlloc;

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
    // Session-specific paths reach bash through the environment rather than
    // the system prompt, so the cached prefix stays identical across sessions.
    const env_memory_dir = try memory_mod.dirFor(alloc, paths.base, paths.dir, cfg);
    defer alloc.free(env_memory_dir);
    try environ.put("ZAIF_TRANSCRIPT", paths.transcript);
    try environ.put("ZAIF_MEMORY_DIR", env_memory_dir);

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
