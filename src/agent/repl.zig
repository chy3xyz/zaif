//! Interactive REPL over an existing session: `zaif` with no -p. Each line is a
//! new task in the same transcript; the model keeps all context.

const std = @import("std");
const Io = std.Io;
const attach = @import("../attach.zig");
const config = @import("../config.zig");
const context = @import("../context.zig");
const facet = @import("../facet.zig");
const interrupt = @import("../interrupt.zig");
const meter = @import("../meter.zig");
const prompt_text = @import("../prompt.zig");
const session = @import("../session.zig");
const types = @import("ctx.zig");
const compact = @import("compact.zig");
const images = @import("images.zig");
const lifecycle = @import("lifecycle.zig");
const output = @import("output.zig");
const prompt = @import("prompt.zig");
const task = @import("task.zig");
const transcript = @import("transcript.zig");
const util = @import("util.zig");

const Ctx = types.Ctx;
const detectTools = prompt_text.detectTools;
const resolveProfile = prompt_text.resolveProfile;
const contextWindow = compact.contextWindow;
const stdoutWriteAll = output.stdoutWriteAll;
const stderrPrint = output.stderrPrint;
const pushUserItemWithImages = images.pushUserItemWithImages;
const runTask = task.runTask;
const recordLifeLog = lifecycle.recordLifeLog;
const composeSystemPrompt = prompt.composeSystemPrompt;
const saveMeta = session.saveMeta;
const nowMs = util.nowMs;

/// Save the REPL's session config with the facet the session had stored.
/// --facet is a per-run override, so other commands that persist config
/// (/model, /budget, ...) must not make it stick; /facet updates
/// ctx.stored_facet along with ctx.cfg.facet.
pub fn saveReplConfig(ctx: *Ctx) !void {
    var cfg = ctx.cfg.*;
    cfg.facet = ctx.stored_facet;
    try config.saveConfig(ctx.alloc, ctx.io, ctx.paths.config, cfg);
}

/// Interactive REPL over an existing session: `zaif` with no -p. Each line
/// is a new task in the same transcript; the model keeps all context.
pub fn runRepl(ctx: *Ctx) !u8 {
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
