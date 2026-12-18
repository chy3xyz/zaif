//! FreeHand-style agent core for zaif: one bash tool, an editable transcript,
//! a per-turn meter line, and full session state on disk.
//!
//! This file is the public surface. The implementation lives under agent/:
//!
//!   ctx.zig        shared types: Agent, Ctx, TaskResult, RunOpts
//!   util.zig       owner-only directories, clock and hash helpers
//!   env.zig        the bash tool's filtered environment
//!   output.zig     stdout/stderr and the pane title
//!   transcript.zig transcript.json load/save and edit adoption
//!   result.zig     result.md, failure results and the files-changed report
//!   images.zig     prompt image discovery, resizing and stripping
//!   compact.zig    context trimming, compaction and the repeat guard signature
//!   lifecycle.zig  instruction-guard reports and the life log
//!   task.zig       runTask and the turn loop
//!   prompt.zig     composeSystemPrompt (persona and memory blocks)
//!   repl.zig       runRepl and its /commands
//!   run.zig        run: session setup and dispatch

const config = @import("config.zig");
const context = @import("context.zig");
const session = @import("session.zig");
const ctx = @import("agent/ctx.zig");
const runner = @import("agent/run.zig");

pub const Config = config.Config;

pub const Meta = session.Meta;
pub const Paths = session.Paths;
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

pub const TitleFn = ctx.TitleFn;
pub const RunOpts = ctx.RunOpts;
pub const run = runner.run;

// Tests live beside the code they cover. Zig collects the tests of a file only
// when a test block reaches it, so the modules below are named here: without
// this, prompt/session/interrupt tests never ran in CI.
test {
    _ = @import("util.zig");
    _ = @import("agent/ctx.zig");
    _ = @import("agent/util.zig");
    _ = @import("agent/env.zig");
    _ = @import("agent/output.zig");
    _ = @import("agent/transcript.zig");
    _ = @import("agent/result.zig");
    _ = @import("agent/images.zig");
    _ = @import("agent/compact.zig");
    _ = @import("agent/lifecycle.zig");
    _ = @import("agent/task.zig");
    _ = @import("agent/prompt.zig");
    _ = @import("agent/repl.zig");
    _ = @import("agent/run.zig");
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
