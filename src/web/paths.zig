//! Where the browser gateway keeps its files.
//!
//! Everything lives under zaif's cache root, next to the sessions:
//!
//!   <cache>/zaif/web/gateway.state        address and pid of a running gateway
//!   <cache>/zaif/web/live-<port>.state    per-session count of attached browsers
//!   <cache>/zaif/web/tokens/<name>.json   one token per enabled session
//!
//! Tokens are secrets: the directory is created 0700 and the files 0600 (see
//! store.zig).

const std = @import("std");

/// The cache root zaif uses: ZAIF_CACHE_DIR, else $XDG_CACHE_HOME/zaif, else
/// ~/.cache/zaif. Same resolution as the session store.
pub fn cacheDir(alloc: std.mem.Allocator) ?[]u8 {
    if (std.c.getenv("ZAIF_CACHE_DIR")) |dir| {
        const s = std.mem.span(dir);
        if (s.len > 0) return alloc.dupe(u8, s) catch null;
    }
    if (std.c.getenv("XDG_CACHE_HOME")) |xdg| {
        const s = std.mem.span(xdg);
        if (s.len > 0) return std.fmt.allocPrint(alloc, "{s}/zaif", .{s}) catch null;
    }
    if (std.c.getenv("HOME")) |h| {
        const s = std.mem.span(h);
        if (s.len > 0) return std.fmt.allocPrint(alloc, "{s}/.cache/zaif", .{s}) catch null;
    }
    return null;
}

/// <cache>/zaif/web
pub fn webDir(alloc: std.mem.Allocator) ?[]u8 {
    const cache = cacheDir(alloc) orelse return null;
    defer alloc.free(cache);
    return std.fmt.allocPrint(alloc, "{s}/web", .{cache}) catch null;
}

/// <cache>/zaif/web/tokens
pub fn tokenDir(alloc: std.mem.Allocator) ?[]u8 {
    const web = webDir(alloc) orelse return null;
    defer alloc.free(web);
    return std.fmt.allocPrint(alloc, "{s}/tokens", .{web}) catch null;
}

// ===========================================================================
// Tests
// ===========================================================================

test "zaif web paths follow the cache root" {
    const alloc = std.testing.allocator;

    const Env = struct {
        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };
    _ = Env.setenv("ZAIF_CACHE_DIR", "/tmp/zaif-web-paths", 1);
    defer {
        _ = Env.unsetenv("ZAIF_CACHE_DIR");
    }

    const cache = cacheDir(alloc).?;
    defer alloc.free(cache);
    try std.testing.expectEqualStrings("/tmp/zaif-web-paths", cache);

    const web = webDir(alloc).?;
    defer alloc.free(web);
    try std.testing.expectEqualStrings("/tmp/zaif-web-paths/web", web);

    const tokens = tokenDir(alloc).?;
    defer alloc.free(tokens);
    try std.testing.expectEqualStrings("/tmp/zaif-web-paths/web/tokens", tokens);
}
