//! One task: the FreeHand multi-turn loop (model call -> tool execution ->
//! meter note -> save) until the model replies without calling any tool.

const std = @import("std");
const anthropic = @import("../anthropic.zig");
const bash_tool = @import("../bash_tool.zig");
const changes = @import("../changes.zig");
const config = @import("../config.zig");
const context = @import("../context.zig");
const guard = @import("../guard.zig");
const hooks = @import("../hooks.zig");
const interrupt = @import("../interrupt.zig");
const meter = @import("../meter.zig");
const provider = @import("../provider.zig");
const queue = @import("../queue.zig");
const registry = @import("../registry.zig");
const sandbox = @import("../sandbox.zig");
const session = @import("../session.zig");
const types = @import("ctx.zig");
const util = @import("util.zig");
const compact = @import("compact.zig");
const images = @import("images.zig");
const lifecycle = @import("lifecycle.zig");
const output = @import("output.zig");
const result = @import("result.zig");
const transcript = @import("transcript.zig");

const Ctx = types.Ctx;
const TaskResult = types.TaskResult;
const getStr = config.getStr;
const getInt = config.getInt;
const saveMeta = session.saveMeta;
const nowMs = util.nowMs;
const stderrPrint = output.stderrPrint;
const stdoutWriteAll = output.stdoutWriteAll;
const meterTitle = output.meterTitle;
const pushPaneTitle = output.pushPaneTitle;
const pushUserItem = transcript.pushUserItem;
const flushNotes = transcript.flushNotes;
const saveTranscript = transcript.saveTranscript;
const adoptEditedTranscript = transcript.adoptEditedTranscript;
const bodyHasImage = images.bodyHasImage;
const stripImages = images.stripImages;
const compactItems = compact.compactItems;
const shrinkForContextOverflow = compact.shrinkForContextOverflow;
const shouldCompact = compact.shouldCompact;
const stableOutput = compact.stableOutput;
const contextWindow = compact.contextWindow;
const writeResult = result.writeResult;
const writeFailureResult = result.writeFailureResult;
const reportGuardChanges = lifecycle.reportGuardChanges;
const finishGuardTask = lifecycle.finishGuardTask;

/// One task: the FreeHand multi-turn loop (model call -> tool execution ->
/// meter note -> save) until the model replies without calling any tool.
/// Prints the final reply and the meter line itself; returns the outcome.
pub fn runTask(ctx: *Ctx) !TaskResult {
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
                .prompt_caching = cfg.prompt_caching,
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

        // Meter line: telemetry goes to stderr, never into the transcript.
        {
            const elapsed_min = @as(f64, @floatFromInt(nowMs() - ag.run_t0)) / 60_000.0;
            var sbuf: [512]u8 = undefined;
            const line = meter.statusLine(&sbuf, ag.meta.turn, ag.meta.last_context_tokens, ag.meta.input_tokens, ag.meta.cached_tokens, ag.meta.output_tokens, ag.meta.cost_usd, ag.meta.cost_known, elapsed_min);
            stderrPrint("{s}\n", .{line});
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
