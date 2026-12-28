//! AI session configuration: the schema, the shared/session merge and the file
//! format. Kept apart from the agent loop so it can be unit tested.

const std = @import("std");
const Io = std.Io;

/// Every file zaif writes under the AI directory can end up holding whatever a
/// command printed (env, .env, tokens), so they are created owner-only instead
/// of following the umask. Directories use 0o700.
pub const file_permissions: std.Io.Dir.Permissions = .fromMode(0o600);

/// Environment variable name suffixes that look like secrets. The bash tool
/// strips these from its environment unless `bash_env_allow` names them;
/// `zaif capabilities` reports the same filter.
pub const secret_env_suffixes = [_][]const u8{ "_KEY", "_TOKEN", "_SECRET", "_PASSWORD", "_PASSWD", "_CREDENTIALS" };

pub fn isSecretEnvName(name: []const u8) bool {
    for (secret_env_suffixes) |suffix| {
        if (name.len >= suffix.len and std.ascii.eqlIgnoreCase(name[name.len - suffix.len ..], suffix)) return true;
    }
    return false;
}

/// Shell commands the user configures to run before and after each bash tool
/// call. Hooks are the user's own code and run with the user's authority;
/// see docs/capabilities.md. Empty events are a no-op.
pub const Hooks = struct {
    /// Run before the bash command. The first non-zero exit blocks the command
    /// and that hook's output becomes the tool result.
    pre_bash: []const []const u8 = &.{},
    /// Run after the bash command. Output is appended to the tool result.
    post_bash: []const []const u8 = &.{},
    /// Seconds a single hook may run before its process group is killed.
    timeout_s: u32 = 10,
};

/// One stdio MCP server from `mcp_servers`: `name` is how the prompt and
/// `zaif mcp call` refer to it; `command` plus `args` is spawned per request;
/// `env` entries ("KEY=value") are added to the inherited environment.
pub const McpServer = struct {
    name: []const u8 = "",
    command: []const u8 = "",
    args: []const []const u8 = &.{},
    env: []const []const u8 = &.{},
};

pub fn validMcpServerName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    if (name[0] == '.') return false;
    for (name) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '.', '_', '-' => {},
        else => return false,
    };
    return true;
}

pub const Config = struct {
    model: []const u8 = "gpt-6-astra",
    provider: []const u8 = "openai-chat",
    api_base: []const u8 = "https://api.openai.com/v1",
    api_key_env: []const u8 = "OPENAI_API_KEY",
    /// Sampling temperature, 0..2. Null omits the field so the provider's own
    /// default applies.
    temperature: ?f64 = null,
    /// Response token budget. Null omits it for OpenAI chat; Anthropic keeps
    /// its own default of 16000.
    max_tokens: ?u32 = null,
    /// Extra request headers as "Name: value" strings, for gateways or custom
    /// auth. Empty sends only the provider's defaults.
    extra_headers: []const []const u8 = &.{},
    /// Enable prompt caching on the Anthropic Messages API (cache_control:
    /// ephemeral on the system, tools and transcript prefix). Set false for
    /// gateways that reject cache_control. Ignored by OpenAI-chat providers.
    prompt_caching: bool = true,
    bash_timeout_s: u32 = 120,
    tool_output_max_chars: usize = 40_000,
    /// OS sandbox around the bash tool: "off" (the default, unchanged
    /// behaviour), "read-only" (no file writes) or "workspace" (writes only
    /// to the workdir, /tmp and the session's outputs dir); network is off
    /// unless sandbox_network is set. See docs/capabilities.md.
    sandbox: []const u8 = "off",
    /// Allow network access inside the sandbox (ignored when sandbox is off).
    sandbox_network: bool = false,
    max_turns: u32 = 1000,
    /// Stop before the next request once the session has spent this many USD
    /// (0 = no limit). An unpriced model reports cost_known = false and does
    /// not count towards it; see meter.zig.
    max_cost_usd: f64 = 0,
    request_max_retries: u32 = 4,
    /// Working directory the bash tool runs in (absolute).
    workdir: ?[]const u8 = null,
    /// Directory of `*.md` skills named in the system prompt; the model reads
    /// one with the bash tool when a task matches. Null = no skills.
    skills_dir: ?[]const u8 = null,
    /// A second skills directory, usually inside a repository. A file with the
    /// same name as one in skills_dir replaces it. Null = not loaded, because
    /// files in a repository enter the system prompt and the agent runs commands
    /// as the user: turn it on only for repositories you trust.
    project_skills_dir: ?[]const u8 = null,
    /// Extra commands to advertise to the model when they are on PATH.
    extra_tools: []const []const u8 = &.{},
    /// Stdio MCP servers the one bash tool can call through `zaif mcp call`.
    /// Empty = no MCP bridge and no prompt note.
    mcp_servers: []const McpServer = &.{},
    /// Seconds one MCP JSON-RPC request may wait for its answer before the
    /// server is killed (a broken server must not hang the run).
    mcp_timeout_s: u32 = 30,
    /// Tool priming: auto (tier by model name), off, minimal or full.
    tool_profile: []const u8 = "auto",
    /// Nudge the model towards the tools once two commands in this run failed.
    escalate: bool = true,
    /// Extra sentence appended to the system prompt (user supplied).
    instruction: []const u8 = "",
    /// Secret-looking environment names the bash tool may keep.
    bash_env_allow: []const []const u8 = &.{},
    /// Images above this many pixels are resized before attaching (0 = never).
    image_max_pixels: usize = 2_500_000,
    /// How many recent assistant turns stay intact when compaction triggers.
    compact_after_turns: u32 = 3,
    /// Compact once the last request used more than this share of the context
    /// window (0 = never). The absolute trigger below still applies.
    compact_at_window_fraction: f64 = 0,
    /// Compact only once the last request already used more than this many
    /// tokens (0 = never). A pressure valve, not a schedule.
    compact_over_tokens: usize = 0,
    /// The project's own instruction file, looked for from the workdir upwards
    /// (empty = never look).
    project_file: []const u8 = "AGENTS.md",
    /// How many chars of that file reach the system prompt (0 = all of it).
    project_max_chars: usize = 8000,
    /// Persona document: a markdown file of values, tone and standing
    /// instructions, read into the system prompt as its own block. Null = the
    /// session's own <session dir>/persona.md when that file exists. A
    /// relative path is resolved against the AI directory root.
    persona_file: ?[]const u8 = null,
    /// How many chars of the persona file reach the system prompt (0 = all).
    persona_max_chars: usize = 4000,
    /// A named persona facet: the text of <facets dir>/<name>.md replaces the
    /// session's persona.md (or persona_file) as the "## Persona" block, and
    /// the default memory store becomes <AI root>/memory, shared by every
    /// facet.
    facet: ?[]const u8 = null,
    /// Directory of facet files. Null = <AI root>/facets. A relative path is
    /// resolved against the AI directory root.
    facets_dir: ?[]const u8 = null,
    /// Directory of the agent's long-term memory: index.md plus note files.
    /// Null = <session dir>/memory. A relative path is resolved against the
    /// AI directory root (set it in the shared config to share one store
    /// across sessions).
    memory_dir: ?[]const u8 = null,
    /// How many chars of the memory index reach the system prompt (0 = all).
    memory_max_chars: usize = 4000,
    /// Write one JSON line per finished task to <AI root>/life.log: what was
    /// done, for which project, with which outcome. `zaif log` reads it.
    life_log: bool = true,
    /// How many tokens the model's window holds, for the headroom estimate
    /// (0 = guess from the model name, unknown models stay quiet).
    context_window: usize = 0,
    /// How long a queue provider request waits for a reply file, in seconds.
    queue_timeout_s: u32 = 900,
    /// USD per million tokens for a model the built-in price table does not
    /// know: [input, cached input, output]. Null keeps the built-in table.
    /// 0 stands for an input whose price is not known, so a free local model
    /// is [0, 0, 0].
    prices_usd_per_mtok: ?[3]f64 = null,
    /// Stop after this many identical tool results in a row (0 = never stop,
    /// which also turns the "nothing changed" note off).
    repeat_guard: u32 = 5,
    /// Say in result.md which files the task changed in the working directory.
    report_changes: bool = true,
    /// Remember which bash commands succeeded across runs in
    /// <AI root>/command-registry.json and name the ones that paid off in the
    /// system prompt. `zaif commands` reads the file.
    command_registry: bool = true,
    /// Snapshot the files that shape the agent's own instructions (persona or
    /// facet, AGENTS.md, skills, memory, config.json, autocli adapters) before
    /// a task and report on stderr if a bash call changes one: the instruction
    /// guard. It detects and records; it does not block.
    guard_instructions: bool = true,
    /// Shell commands run around every bash tool call (pre_bash / post_bash)
    /// with ZAIF_HOOK, ZAIF_COMMAND, ZAIF_WORKDIR and ZAIF_SESSION set. Empty
    /// by default, so a config without hooks is unchanged.
    hooks: Hooks = .{},
};

fn applyHooksObject(alloc: std.mem.Allocator, obj: std.json.ObjectMap, hooks: *Hooks) !void {
    if (obj.get("pre_bash")) |v| {
        if (v == .array) hooks.pre_bash = try dupeStringList(alloc, v.array);
    }
    if (obj.get("post_bash")) |v| {
        if (v == .array) hooks.post_bash = try dupeStringList(alloc, v.array);
    }
    if (getInt(obj, "timeout_s")) |n| {
        // A hook that hangs must not hang the loop: clamp to a sane window.
        if (n >= 1 and n <= 600) hooks.timeout_s = @intCast(n);
    }
    for (obj.keys()) |key| {
        if (!std.mem.eql(u8, key, "pre_bash") and
            !std.mem.eql(u8, key, "post_bash") and
            !std.mem.eql(u8, key, "timeout_s"))
        {
            std.debug.print("zaif: unknown hooks key \"{s}\"\n", .{key});
        }
    }
}

pub fn getStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

/// A JSON float as an integer, or null when it is not one a caller can use.
///
/// Tool arguments are written by the model, and @intFromFloat is undefined
/// behaviour (a panic in safe builds) for anything that does not fit: 1e300,
/// NaN or +/-inf from a garbled reply used to abort the process. Such values
/// read as "not given", so the caller's default applies.
pub fn floatToInt(f: f64) ?i64 {
    if (!std.math.isFinite(f)) return null;
    const t = @trunc(f);
    const min_f: f64 = @floatFromInt(std.math.minInt(i64));
    const max_f: f64 = @floatFromInt(std.math.maxInt(i64));
    // maxInt(i64) rounds up to 2^63 as f64, so the upper bound is exclusive.
    if (t < min_f or t >= max_f) return null;
    return @intFromFloat(t);
}

pub fn getInt(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |i| i,
        .float => |f| floatToInt(f),
        else => null,
    };
}

/// The numeric validation tables. Every scalar int or float field of Config
/// has a row here (bounds are inclusive), and the test at the end of this
/// file walks the struct at comptime to prove it: a new numeric field cannot
/// skip validation by being left out. Nested fields (hooks.timeout_s) are
/// clamped by their own parser in applyHooksObject.
const IntRule = struct { name: []const u8, min: i64, max: i64 };
const int_rules = [_]IntRule{
    .{ .name = "bash_timeout_s", .min = 1, .max = 86400 },
    .{ .name = "max_turns", .min = 1, .max = std.math.maxInt(i64) },
    .{ .name = "tool_output_max_chars", .min = 1, .max = std.math.maxInt(i64) },
    .{ .name = "max_tokens", .min = 1, .max = std.math.maxInt(i64) },
    .{ .name = "mcp_timeout_s", .min = 1, .max = 3600 },
    .{ .name = "request_max_retries", .min = 0, .max = std.math.maxInt(i64) },
    .{ .name = "image_max_pixels", .min = 0, .max = std.math.maxInt(i64) },
    .{ .name = "compact_after_turns", .min = 0, .max = std.math.maxInt(i64) },
    .{ .name = "compact_over_tokens", .min = 0, .max = std.math.maxInt(i64) },
    .{ .name = "project_max_chars", .min = 0, .max = std.math.maxInt(i64) },
    .{ .name = "persona_max_chars", .min = 0, .max = std.math.maxInt(i64) },
    .{ .name = "memory_max_chars", .min = 0, .max = std.math.maxInt(i64) },
    .{ .name = "context_window", .min = 0, .max = std.math.maxInt(i64) },
    .{ .name = "queue_timeout_s", .min = 0, .max = std.math.maxInt(i64) },
    .{ .name = "repeat_guard", .min = 0, .max = std.math.maxInt(i64) },
};

/// Float rows use optional bounds; every float is checked finite before this
/// table anyway. Temperature is the only one with a provider-defined range.
const FloatRule = struct { name: []const u8, min: ?f64 = null, max: ?f64 = null };
const float_ranges = [_]FloatRule{
    .{ .name = "temperature", .min = 0, .max = 2 },
    .{ .name = "max_cost_usd" },
    .{ .name = "compact_at_window_fraction" },
};

fn intRule(name: []const u8) ?IntRule {
    for (int_rules) |rule| {
        if (std.mem.eql(u8, name, rule.name)) return rule;
    }
    return null;
}

fn floatRule(name: []const u8) ?FloatRule {
    for (float_ranges) |rule| {
        if (std.mem.eql(u8, name, rule.name)) return rule;
    }
    return null;
}

fn intInRange(name: []const u8, n: i64) bool {
    if (n < 0) return false;
    const rule = intRule(name) orelse return true;
    return n >= rule.min and n <= rule.max;
}

/// NaN and infinities are never a usable setting, and temperature has a
/// provider-defined range.
fn floatInRange(name: []const u8, f: f64) bool {
    if (!std.math.isFinite(f)) return false;
    const rule = floatRule(name) orelse return true;
    if (rule.min) |min| {
        if (f < min) return false;
    }
    if (rule.max) |max| {
        if (f > max) return false;
    }
    return true;
}

/// Which validation table a Config field belongs in. Scalar int/float fields
/// (optionally wrapped) are the ones intInRange and floatInRange see.
const NumericKind = enum { none, int, float };

fn numericKind(comptime T: type) NumericKind {
    return switch (@typeInfo(T)) {
        .int => .int,
        .float => .float,
        .optional => |opt| switch (@typeInfo(opt.child)) {
            .int => .int,
            .float => .float,
            else => .none,
        },
        else => .none,
    };
}

fn fieldKindOf(comptime name: []const u8) NumericKind {
    const info = @typeInfo(Config).@"struct";
    inline for (info.field_names, info.field_types) |field_name, T| {
        if (comptime std.mem.eql(u8, field_name, name)) return numericKind(T);
    }
    return .none;
}

fn dupeStringList(alloc: std.mem.Allocator, arr: std.json.Array) ![]const []const u8 {
    var list: std.ArrayListUnmanaged([]const u8) = .empty;
    for (arr.items) |item| switch (item) {
        .string => |s| try list.append(alloc, try alloc.dupe(u8, s)),
        else => {},
    };
    return try list.toOwnedSlice(alloc);
}

fn dupeMcpServers(alloc: std.mem.Allocator, arr: std.json.Array) ![]const McpServer {
    var list: std.ArrayListUnmanaged(McpServer) = .empty;
    for (arr.items, 0..) |item, index| {
        if (item != .object) {
            std.debug.print("zaif: mcp_servers[{d}] is not an object; ignored\n", .{index});
            continue;
        }
        const obj = item.object;
        const name = getStr(obj, "name") orelse "";
        const command = getStr(obj, "command") orelse "";
        if (!validMcpServerName(name)) {
            std.debug.print("zaif: mcp_servers[{d}] needs a name of 1-64 letters, digits, '.', '_' or '-' (not starting with '.'); ignored\n", .{index});
            continue;
        }
        if (command.len == 0) {
            std.debug.print("zaif: mcp_servers[{d}] ({s}) has no command; ignored\n", .{ index, name });
            continue;
        }
        var duplicate = false;
        for (list.items) |existing| {
            if (std.mem.eql(u8, existing.name, name)) duplicate = true;
        }
        if (duplicate) {
            std.debug.print("zaif: mcp_servers[{d}] repeats the server name \"{s}\"; ignored\n", .{ index, name });
            continue;
        }
        var args: []const []const u8 = &.{};
        if (obj.get("args")) |v| {
            if (v == .array) args = try dupeStringList(alloc, v.array);
        }
        var env: []const []const u8 = &.{};
        if (obj.get("env")) |v| {
            if (v == .array) env = try dupeStringList(alloc, v.array);
        }
        try list.append(alloc, .{
            .name = try alloc.dupe(u8, name),
            .command = try alloc.dupe(u8, command),
            .args = args,
            .env = env,
        });
    }
    return try list.toOwnedSlice(alloc);
}

/// Apply one config object over cfg. The loop walks the Config struct itself,
/// so adding a field needs no change here (or in toJson below).
pub fn applyConfigObject(alloc: std.mem.Allocator, obj: std.json.ObjectMap, cfg: *Config) !void {
    const info = @typeInfo(Config).@"struct";
    inline for (info.field_names, info.field_types) |name, T| {
        if (obj.get(name)) |value| {
            if (@typeInfo(T) == .@"struct") {
                if (std.mem.eql(u8, name, "hooks") and value == .object) {
                    try applyHooksObject(alloc, value.object, &cfg.hooks);
                }
            } else if (@typeInfo(T) == .pointer) {
                const child = @typeInfo(T).pointer.child;
                if (child == u8) {
                    if (value == .string) @field(cfg, name) = try alloc.dupe(u8, value.string);
                } else if (@typeInfo(child) == .pointer and @typeInfo(child).pointer.child == u8) {
                    if (value == .array) @field(cfg, name) = try dupeStringList(alloc, value.array);
                } else if (@typeInfo(child) == .@"struct") {
                    if (value == .array) @field(cfg, name) = try dupeMcpServers(alloc, value.array);
                }
            } else if (@typeInfo(T) == .optional) {
                const child = @typeInfo(T).optional.child;
                if (@typeInfo(child) == .pointer and @typeInfo(child).pointer.child == u8) {
                    if (value == .string) @field(cfg, name) = try alloc.dupe(u8, value.string);
                } else if (@typeInfo(child) == .array) {
                    // prices_usd_per_mtok: [input, cached input, output] USD per
                    // million tokens. Exactly three finite non-negative numbers.
                    const items = @typeInfo(child).array.len;
                    if (value == .array and value.array.items.len == items) {
                        var nums: [items]f64 = undefined;
                        var ok = true;
                        for (value.array.items, 0..) |item, i| {
                            const f: ?f64 = switch (item) {
                                .float => |v| v,
                                .integer => |v| @floatFromInt(v),
                                else => null,
                            };
                            if (f) |v| {
                                if (v < 0 or !std.math.isFinite(v)) ok = false;
                                nums[i] = v;
                            } else ok = false;
                        }
                        if (ok) @field(cfg, name) = nums;
                    }
                } else if (@typeInfo(child) == .int) {
                    if (value == .integer and intInRange(name, value.integer)) {
                        if (std.math.cast(child, value.integer)) |n| @field(cfg, name) = n;
                    }
                } else if (@typeInfo(child) == .float) {
                    const f: ?f64 = switch (value) {
                        .float => |v| v,
                        .integer => |v| @floatFromInt(v),
                        else => null,
                    };
                    if (f) |v| {
                        if (floatInRange(name, v)) @field(cfg, name) = v;
                    }
                }
            } else if (@typeInfo(T) == .int) {
                if (value == .integer and intInRange(name, value.integer)) {
                    // A hand-edited config.json can hold a number that fits
                    // i64 but not the field's u32; @intCast would trap.
                    if (std.math.cast(T, value.integer)) |n| @field(cfg, name) = n;
                }
            } else if (@typeInfo(T) == .float) {
                if (value == .float and floatInRange(name, value.float)) @field(cfg, name) = value.float;
                if (value == .integer) {
                    const f: f64 = @floatFromInt(value.integer);
                    if (floatInRange(name, f)) @field(cfg, name) = f;
                }
            } else if (@typeInfo(T) == .bool) {
                if (value == .bool) @field(cfg, name) = value.bool;
            }
        }
    }
    // Unknown keys are almost always typos; say so instead of silently ignoring them.
    for (obj.keys()) |key| {
        var known = false;
        inline for (info.field_names) |name| {
            if (std.mem.eql(u8, name, key)) known = true;
        }
        if (!known) std.debug.print("zaif: unknown config key \"{s}\"\n", .{key});
    }
}

/// Load session config.json over a base config. Strings are duped into
/// the arena allocator when present.
pub fn loadConfigOver(alloc: std.mem.Allocator, path: []const u8, io: Io, base: Config) !Config {
    var cfg: Config = base;
    const raw = Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1 << 20)) catch |err| {
        if (err != error.FileNotFound) std.debug.print("zaif: cannot read config {s}: {s}\n", .{ path, @errorName(err) });
        return cfg;
    };
    defer alloc.free(raw);
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, alloc, raw, .{}) catch {
        std.debug.print("zaif: {s} is not valid JSON; the fields in it are ignored\n", .{path});
        return cfg;
    };
    if (parsed != .object) return cfg;
    try applyConfigObject(alloc, parsed.object, &cfg);
    // A typo in an enum-like value silently changes behaviour; say it once per file.
    if (!std.mem.eql(u8, cfg.provider, "openai-chat") and
        !std.mem.eql(u8, cfg.provider, "openai") and
        !std.mem.eql(u8, cfg.provider, "anthropic") and
        !std.mem.eql(u8, cfg.provider, "queue"))
    {
        std.debug.print("zaif: unknown provider \"{s}\" in {s}; treating it as openai-chat\n", .{ cfg.provider, path });
    }
    if (!std.mem.eql(u8, cfg.tool_profile, "auto") and
        !std.mem.eql(u8, cfg.tool_profile, "off") and
        !std.mem.eql(u8, cfg.tool_profile, "minimal") and
        !std.mem.eql(u8, cfg.tool_profile, "full"))
    {
        std.debug.print("zaif: unknown tool_profile \"{s}\" in {s}; using auto\n", .{ cfg.tool_profile, path });
    }
    if (!std.mem.eql(u8, cfg.sandbox, "off") and
        !std.mem.eql(u8, cfg.sandbox, "read-only") and
        !std.mem.eql(u8, cfg.sandbox, "workspace"))
    {
        std.debug.print("zaif: unknown sandbox \"{s}\" in {s}; bash commands will be refused until it is fixed\n", .{ cfg.sandbox, path });
    }
    return cfg;
}

/// Load one config file over the built-in defaults.
pub fn loadConfig(alloc: std.mem.Allocator, path: []const u8, io: Io) !Config {
    return loadConfigOver(alloc, path, io, .{});
}

/// Session config over the shared one: base dir config.json first, then the session's.
pub fn loadSessionConfig(alloc: std.mem.Allocator, base_dir: []const u8, path: []const u8, io: Io) !Config {
    const shared = try std.fmt.allocPrint(alloc, "{s}/config.json", .{base_dir});
    const cfg = try loadConfig(alloc, shared, io);
    return loadConfigOver(alloc, path, io, cfg);
}

/// Serialise a whole Config, again driven by the struct.
pub fn toJson(alloc: std.mem.Allocator, cfg: Config) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var om: std.json.ObjectMap = .{};
    const info = @typeInfo(Config).@"struct";
    inline for (info.field_names, info.field_types) |name, T| {
        const value = @field(cfg, name);
        if (@typeInfo(T) == .@"struct") {
            if (std.mem.eql(u8, name, "hooks")) {
                var hm: std.json.ObjectMap = .{};
                var pre = std.json.Array.init(a);
                for (value.pre_bash) |item| try pre.append(.{ .string = item });
                try hm.put(a, "pre_bash", .{ .array = pre });
                var post = std.json.Array.init(a);
                for (value.post_bash) |item| try post.append(.{ .string = item });
                try hm.put(a, "post_bash", .{ .array = post });
                try hm.put(a, "timeout_s", .{ .integer = @intCast(value.timeout_s) });
                try om.put(a, name, .{ .object = hm });
            }
        } else if (@typeInfo(T) == .pointer) {
            const child = @typeInfo(T).pointer.child;
            if (child == u8) {
                try om.put(a, name, .{ .string = value });
            } else if (@typeInfo(child) == .pointer and @typeInfo(child).pointer.child == u8) {
                var arr = std.json.Array.init(a);
                for (value) |item| try arr.append(.{ .string = item });
                try om.put(a, name, .{ .array = arr });
            } else if (@typeInfo(child) == .@"struct") {
                var arr = std.json.Array.init(a);
                for (value) |srv| {
                    var so: std.json.ObjectMap = .{};
                    try so.put(a, "name", .{ .string = srv.name });
                    try so.put(a, "command", .{ .string = srv.command });
                    var sa = std.json.Array.init(a);
                    for (srv.args) |x| try sa.append(.{ .string = x });
                    try so.put(a, "args", .{ .array = sa });
                    var se = std.json.Array.init(a);
                    for (srv.env) |x| try se.append(.{ .string = x });
                    try so.put(a, "env", .{ .array = se });
                    try arr.append(.{ .object = so });
                }
                try om.put(a, name, .{ .array = arr });
            }
        } else if (@typeInfo(T) == .optional) {
            const child = @typeInfo(T).optional.child;
            if (value == null) {
                // Null means unset; keep it null on disk rather than turning
                // an absent option into "" or 0.
                try om.put(a, name, .null);
            } else if (@typeInfo(child) == .array) {
                if (value) |nums| {
                    var arr = std.json.Array.init(a);
                    for (nums) |n| try arr.append(.{ .float = n });
                    try om.put(a, name, .{ .array = arr });
                }
            } else if (@typeInfo(child) == .int) {
                try om.put(a, name, .{ .integer = @intCast(value.?) });
            } else if (@typeInfo(child) == .float) {
                try om.put(a, name, .{ .float = value.? });
            } else if (@typeInfo(child) == .bool) {
                try om.put(a, name, .{ .bool = value.? });
            } else {
                try om.put(a, name, .{ .string = value.? });
            }
        } else if (@typeInfo(T) == .int) {
            try om.put(a, name, .{ .integer = @intCast(value) });
        } else if (@typeInfo(T) == .float) {
            try om.put(a, name, .{ .float = value });
        } else if (@typeInfo(T) == .bool) {
            try om.put(a, name, .{ .bool = value });
        }
    }
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    try std.json.Stringify.value(std.json.Value{ .object = om }, .{ .whitespace = .indent_1 }, &aw.writer);
    try aw.writer.writeAll("\n");
    return try aw.toOwnedSlice();
}

pub fn saveConfig(alloc: std.mem.Allocator, io: Io, path: []const u8, cfg: Config) !void {
    const text = try toJson(alloc, cfg);
    defer alloc.free(text);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text, .flags = .{ .permissions = file_permissions } });
}

test "config object parsing fills the documented fields" {
    const raw =
        \\{"model":"m","provider":"anthropic","max_turns":7,"escalate":false,"tool_profile":"full","extra_tools":["zedit=hint"],"bash_env_allow":["GH_TOKEN"]}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{});
    var cfg: Config = .{};
    try applyConfigObject(a, parsed.object, &cfg);
    try std.testing.expectEqualStrings("m", cfg.model);
    try std.testing.expectEqualStrings("anthropic", cfg.provider);
    try std.testing.expectEqual(@as(u32, 7), cfg.max_turns);
    try std.testing.expectEqual(false, cfg.escalate);
    try std.testing.expectEqualStrings("full", cfg.tool_profile);
    try std.testing.expectEqual(@as(usize, 1), cfg.extra_tools.len);
    try std.testing.expectEqualStrings("GH_TOKEN", cfg.bash_env_allow[0]);
}

test "prices_usd_per_mtok takes a three-number price and rejects shapes it cannot use" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg: Config = .{};
    const good = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"prices_usd_per_mtok\":[0.5,0.05,1.5]}", .{});
    try applyConfigObject(a, good.object, &cfg);
    try std.testing.expectEqual([3]f64{ 0.5, 0.05, 1.5 }, cfg.prices_usd_per_mtok.?);
    // An integer is a valid price; negative and non-finite values are not.
    var cfg2: Config = .{};
    const bad = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"prices_usd_per_mtok\":[1,-1,2]}", .{});
    try applyConfigObject(a, bad.object, &cfg2);
    try std.testing.expect(cfg2.prices_usd_per_mtok == null);
    var cfg3: Config = .{};
    const short = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"prices_usd_per_mtok\":[1,2]}", .{});
    try applyConfigObject(a, short.object, &cfg3);
    try std.testing.expect(cfg3.prices_usd_per_mtok == null);
    // And it round-trips through the serialiser.
    cfg = .{ .prices_usd_per_mtok = .{ 1, 0.1, 2 } };
    const text = try toJson(a, cfg);
    try std.testing.expect(std.mem.indexOf(u8, text, "prices_usd_per_mtok") != null);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
    var back: Config = .{};
    try applyConfigObject(a, parsed.object, &back);
    try std.testing.expectEqual([3]f64{ 1, 0.1, 2 }, back.prices_usd_per_mtok.?);
}
test "a full config round-trips through the serialiser" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg: Config = .{
        .model = "m2",
        .api_base = "http://x/v1",
        .bash_timeout_s = 9,
        .tool_output_max_chars = 1234,
        .max_turns = 21,
        .workdir = "/tmp/w",
        .extra_tools = &.{ "zedit=hint", "rg" },
        .tool_profile = "minimal",
        .escalate = false,
        .instruction = "be brief",
        .bash_env_allow = &.{"GH_TOKEN"},
        .compact_after_turns = 8,
        .max_cost_usd = 0.75,
    };
    const text = try toJson(a, cfg);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
    var back: Config = .{};
    try applyConfigObject(a, parsed.object, &back);
    try std.testing.expectEqualStrings(cfg.model, back.model);
    try std.testing.expectEqualStrings(cfg.api_base, back.api_base);
    try std.testing.expectEqual(cfg.max_turns, back.max_turns);
    try std.testing.expectEqual(cfg.tool_output_max_chars, back.tool_output_max_chars);
    try std.testing.expectEqual(cfg.escalate, back.escalate);
    try std.testing.expectEqualStrings(cfg.instruction, back.instruction);
    try std.testing.expectEqualStrings(cfg.workdir.?, back.workdir.?);
    try std.testing.expectEqual(cfg.extra_tools.len, back.extra_tools.len);
    try std.testing.expectEqualStrings(cfg.extra_tools[1], back.extra_tools[1]);
    try std.testing.expectEqualStrings(cfg.bash_env_allow[0], back.bash_env_allow[0]);
    try std.testing.expectEqual(cfg.compact_after_turns, back.compact_after_turns);
    try std.testing.expectApproxEqAbs(cfg.max_cost_usd, back.max_cost_usd, 1e-9);
}

test "max_cost_usd takes a float or a whole number" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = "{\"max_cost_usd\":0.25}";
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{});
    var cfg: Config = .{};
    try applyConfigObject(a, parsed.object, &cfg);
    try std.testing.expectApproxEqAbs(@as(f64, 0.25), cfg.max_cost_usd, 1e-9);

    const raw_int = "{\"max_cost_usd\":2}";
    const parsed_int = try std.json.parseFromSliceLeaky(std.json.Value, a, raw_int, .{});
    var cfg_int: Config = .{};
    try applyConfigObject(a, parsed_int.object, &cfg_int);
    try std.testing.expectApproxEqAbs(@as(f64, 2), cfg_int.max_cost_usd, 1e-9);
}
test "a float that does not fit an integer reads as not given" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The model writes timeout_s; 1e300 used to go straight into
    // @intFromFloat and abort the process.
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"timeout_s\":1e300}", .{});
    try std.testing.expectEqual(@as(?i64, null), getInt(parsed.object, "timeout_s"));

    const fractional = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"timeout_s\":30.9}", .{});
    try std.testing.expectEqual(@as(?i64, 30), getInt(fractional.object, "timeout_s"));

    try std.testing.expectEqual(@as(?i64, null), floatToInt(std.math.inf(f64)));
    try std.testing.expectEqual(@as(?i64, null), floatToInt(-std.math.inf(f64)));
    try std.testing.expectEqual(@as(?i64, null), floatToInt(std.math.nan(f64)));
    try std.testing.expectEqual(@as(?i64, 7), floatToInt(7.9));
}

test "an integer outside the field range is ignored instead of trapping" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 5e9 fits i64 but not repeat_guard u32; the cast used to trap on a
    // hand-edited config.json.
    const raw = "{\"repeat_guard\":5000000000,\"max_turns\":5}";
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{});
    var cfg: Config = .{};
    try applyConfigObject(a, parsed.object, &cfg);
    try std.testing.expectEqual(@as(u32, 5), cfg.repeat_guard);
    try std.testing.expectEqual(@as(u32, 5), cfg.max_turns);
}

test "provider options parse, are validated and round-trip" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const raw =
        \\{"temperature":0.25,"max_tokens":2048,"extra_headers":["X-Trace: abc","Authorization: Bearer t"]}
    ;
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{});
    var cfg: Config = .{};
    try applyConfigObject(a, parsed.object, &cfg);
    try std.testing.expectApproxEqAbs(@as(f64, 0.25), cfg.temperature.?, 1e-9);
    try std.testing.expectEqual(@as(u32, 2048), cfg.max_tokens.?);
    try std.testing.expectEqual(@as(usize, 2), cfg.extra_headers.len);
    try std.testing.expectEqualStrings("X-Trace: abc", cfg.extra_headers[0]);
    try std.testing.expectEqualStrings("Authorization: Bearer t", cfg.extra_headers[1]);

    // A whole-number temperature is still a float; outside 0..2 it is dropped.
    const whole = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"temperature\":1}", .{});
    var cfg_whole: Config = .{};
    try applyConfigObject(a, whole.object, &cfg_whole);
    try std.testing.expectEqual(@as(f64, 1), cfg_whole.temperature.?);

    const bad = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"temperature\":3,\"max_tokens\":0}", .{});
    var cfg_bad: Config = .{};
    try applyConfigObject(a, bad.object, &cfg_bad);
    try std.testing.expect(cfg_bad.temperature == null);
    try std.testing.expect(cfg_bad.max_tokens == null);

    const negative = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"temperature\":-0.1}", .{});
    var cfg_negative: Config = .{};
    try applyConfigObject(a, negative.object, &cfg_negative);
    try std.testing.expect(cfg_negative.temperature == null);

    // A hand-edited max_tokens beyond u32 is ignored instead of trapping.
    const huge = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"max_tokens\":5000000000}", .{});
    var cfg_huge: Config = .{};
    try applyConfigObject(a, huge.object, &cfg_huge);
    try std.testing.expect(cfg_huge.max_tokens == null);

    // All of them survive serialisation and a second parse.
    const text = try toJson(a, cfg);
    const doc = try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
    try std.testing.expect(doc.object.get("temperature") != null);
    var back: Config = .{};
    try applyConfigObject(a, doc.object, &back);
    try std.testing.expectApproxEqAbs(@as(f64, 0.25), back.temperature.?, 1e-9);
    try std.testing.expectEqual(@as(u32, 2048), back.max_tokens.?);
    try std.testing.expectEqual(@as(usize, 2), back.extra_headers.len);
    try std.testing.expectEqualStrings("Authorization: Bearer t", back.extra_headers[1]);

    // Unset optional fields are written as JSON null, not as an empty string.
    const defaults_text = try toJson(a, .{});
    const defaults_doc = try std.json.parseFromSliceLeaky(std.json.Value, a, defaults_text, .{});
    try std.testing.expect(defaults_doc.object.get("temperature").? == .null);
    try std.testing.expect(defaults_doc.object.get("max_tokens").? == .null);
    try std.testing.expect(defaults_doc.object.get("workdir").? == .null);
}

test "hooks config parses the pre_bash/post_bash arrays and timeout, and round-trips" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Hooks are off by default: empty events, a normal timeout waiting to be used.
    var cfg: Config = .{};
    try std.testing.expectEqual(@as(usize, 0), cfg.hooks.pre_bash.len);
    try std.testing.expectEqual(@as(usize, 0), cfg.hooks.post_bash.len);
    try std.testing.expectEqual(@as(u32, 10), cfg.hooks.timeout_s);

    const raw =
        \\{"hooks":{"pre_bash":["echo check","exit 1"],"post_bash":["printf done"],"timeout_s":7}}
    ;
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{});
    try applyConfigObject(a, parsed.object, &cfg);
    try std.testing.expectEqual(@as(usize, 2), cfg.hooks.pre_bash.len);
    try std.testing.expectEqualStrings("echo check", cfg.hooks.pre_bash[0]);
    try std.testing.expectEqualStrings("exit 1", cfg.hooks.pre_bash[1]);
    try std.testing.expectEqual(@as(usize, 1), cfg.hooks.post_bash.len);
    try std.testing.expectEqualStrings("printf done", cfg.hooks.post_bash[0]);
    try std.testing.expectEqual(@as(u32, 7), cfg.hooks.timeout_s);

    // The nested object survives serialisation and a second parse.
    const text = try toJson(a, cfg);
    const doc = try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
    var back: Config = .{};
    try applyConfigObject(a, doc.object, &back);
    try std.testing.expectEqual(@as(usize, 2), back.hooks.pre_bash.len);
    try std.testing.expectEqualStrings("exit 1", back.hooks.pre_bash[1]);
    try std.testing.expectEqualStrings("printf done", back.hooks.post_bash[0]);
    try std.testing.expectEqual(@as(u32, 7), back.hooks.timeout_s);
}

test "hooks config ignores wrong shapes and clamps the timeout" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A string where an array belongs leaves that event empty; non-string
    // items are dropped rather than failing the whole config.
    const raw =
        \\{"hooks":{"pre_bash":"echo not an array","post_bash":[1,"ok"],"timeout_s":0}}
    ;
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{});
    var cfg: Config = .{};
    try applyConfigObject(a, parsed.object, &cfg);
    try std.testing.expectEqual(@as(usize, 0), cfg.hooks.pre_bash.len);
    try std.testing.expectEqual(@as(usize, 1), cfg.hooks.post_bash.len);
    try std.testing.expectEqualStrings("ok", cfg.hooks.post_bash[0]);
    try std.testing.expectEqual(@as(u32, 10), cfg.hooks.timeout_s);

    // A timeout that does not fit the field, or a hooks value that is not an
    // object, is ignored instead of trapping.
    const huge = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"hooks\":{\"timeout_s\":5000000000}}", .{});
    var cfg_huge: Config = .{};
    try applyConfigObject(a, huge.object, &cfg_huge);
    try std.testing.expectEqual(@as(u32, 10), cfg_huge.hooks.timeout_s);

    const not_obj = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"hooks\":[\"echo hi\"]}", .{});
    var cfg_shape: Config = .{};
    try applyConfigObject(a, not_obj.object, &cfg_shape);
    try std.testing.expectEqual(@as(usize, 0), cfg_shape.hooks.pre_bash.len);
}

test "sandbox config defaults off and round-trips through the serialiser" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const defaults: Config = .{};
    try std.testing.expectEqualStrings("off", defaults.sandbox);
    try std.testing.expect(!defaults.sandbox_network);

    const raw = "{\"sandbox\":\"workspace\",\"sandbox_network\":true}";
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{});
    var cfg: Config = .{};
    try applyConfigObject(a, parsed.object, &cfg);
    try std.testing.expectEqualStrings("workspace", cfg.sandbox);
    try std.testing.expect(cfg.sandbox_network);

    const text = try toJson(a, cfg);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"sandbox\": \"workspace\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"sandbox_network\": true") != null);
    const back_doc = try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
    var back: Config = .{};
    try applyConfigObject(a, back_doc.object, &back);
    try std.testing.expectEqualStrings("workspace", back.sandbox);
    try std.testing.expect(back.sandbox_network);
}

test "mcp_servers parses server objects and round-trips" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw =
        \\{"mcp_servers":[{"name":"fs","command":"npx","args":["server","/tmp"],"env":["KEY=value"]}],"mcp_timeout_s":12}
    ;
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{});
    var cfg: Config = .{};
    try applyConfigObject(a, parsed.object, &cfg);
    try std.testing.expectEqual(@as(usize, 1), cfg.mcp_servers.len);
    const fs = cfg.mcp_servers[0];
    try std.testing.expectEqualStrings("fs", fs.name);
    try std.testing.expectEqualStrings("npx", fs.command);
    try std.testing.expectEqual(@as(usize, 2), fs.args.len);
    try std.testing.expectEqualStrings("server", fs.args[0]);
    try std.testing.expectEqualStrings("/tmp", fs.args[1]);
    try std.testing.expectEqualStrings("KEY=value", fs.env[0]);
    try std.testing.expectEqual(@as(u32, 12), cfg.mcp_timeout_s);

    const text = try toJson(a, cfg);
    const doc = try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
    const servers = doc.object.get("mcp_servers").?.array;
    try std.testing.expectEqual(@as(usize, 1), servers.items.len);
    try std.testing.expectEqualStrings("fs", servers.items[0].object.get("name").?.string);
    var back: Config = .{};
    try applyConfigObject(a, doc.object, &back);
    try std.testing.expectEqual(@as(usize, 1), back.mcp_servers.len);
    try std.testing.expectEqualStrings("npx", back.mcp_servers[0].command);
    try std.testing.expectEqualStrings("KEY=value", back.mcp_servers[0].env[0]);
    try std.testing.expectEqual(@as(u32, 12), back.mcp_timeout_s);
}

test "an mcp server without a valid name, command or duplicate is ignored" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw =
        \\{"mcp_servers":[{"name":"ok","command":"run"},{"name":"bad name","command":"x"},{"name":"nocmd"},{"name":"ok","command":"again"},"nope"]}
    ;
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{});
    var cfg: Config = .{};
    try applyConfigObject(a, parsed.object, &cfg);
    try std.testing.expectEqual(@as(usize, 1), cfg.mcp_servers.len);
    try std.testing.expectEqualStrings("ok", cfg.mcp_servers[0].name);
    try std.testing.expectEqualStrings("run", cfg.mcp_servers[0].command);
    try std.testing.expectEqual(@as(usize, 0), cfg.mcp_servers[0].args.len);
    try std.testing.expect(!validMcpServerName("../x"));
    try std.testing.expect(!validMcpServerName(".hidden"));
    try std.testing.expect(validMcpServerName("fs_2.b"));
}

// Coverage guard: Config is walked at comptime, so adding a numeric field
// without a validation row fails this test instead of silently accepting any
// value. The reverse check catches rows that no longer name a field.
test "every numeric config field has a validation rule" {
    const info = @typeInfo(Config).@"struct";
    inline for (info.field_names, info.field_types) |name, T| {
        switch (numericKind(T)) {
            .int => try std.testing.expect(intRule(name) != null),
            .float => try std.testing.expect(floatRule(name) != null),
            .none => {},
        }
    }
    inline for (int_rules) |rule| {
        try std.testing.expectEqual(NumericKind.int, fieldKindOf(rule.name));
    }
    inline for (float_ranges) |rule| {
        try std.testing.expectEqual(NumericKind.float, fieldKindOf(rule.name));
    }
}
