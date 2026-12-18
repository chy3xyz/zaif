//! Shared types of the agent core: the run options, the session state a run
//! keeps in memory, and the context a task or the REPL works with.

const std = @import("std");
const Io = std.Io;
const changes = @import("../changes.zig");
const config = @import("../config.zig");
const session = @import("../session.zig");

const Config = config.Config;
const Meta = session.Meta;
const Paths = session.Paths;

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

pub const Agent = struct {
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

pub const Ctx = struct {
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

pub const TaskResult = union(enum) {
    done,
    max_turns,
    failed,
};
