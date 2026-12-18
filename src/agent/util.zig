//! Agent-core helpers: the shared OS helpers live in src/util.zig and are
//! re-exported here so existing agent imports keep working. ensureDirAll
//! stays here because its callers are agent-only.

const std = @import("std");
const shared = @import("../util.zig");

pub const chmodOwnerOnly = shared.chmodOwnerOnly;
pub const nowMs = shared.nowMs;
pub const sha256Hex = shared.sha256Hex;
pub const currentDirAlloc = shared.currentDirAlloc;

/// Local copies of the two utils/home.zig helpers this module needs, so
/// src/ai stays a self-contained module (utils/home.zig belongs to the
/// `utils` module and cannot be imported from here in Zig 0.17).
pub fn ensureDirAll(alloc: std.mem.Allocator, path: []const u8) void {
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
