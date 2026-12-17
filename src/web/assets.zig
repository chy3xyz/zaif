//! The browser terminal page and its assets, embedded in the binary.
//!
//! The files are the ones the old prebuilt gateway shipped (MIT: the page is
//! the page came from zeg (MIT, Copyright (c) 2026 huahl); xterm.js is MIT,
//! Copyright (c) the xterm.js authors). They are
//! served by exact path match only: a request never maps to a filesystem
//! path, so path traversal is impossible by construction.

const std = @import("std");

pub const Asset = struct {
    /// Path as the browser asks for it (no leading slash).
    path: []const u8,
    bytes: []const u8,
    content_type: []const u8,
};

pub const index_html = @embedFile("assets/index.html");
pub const xterm_css = @embedFile("assets/xterm.css");
pub const xterm_mjs = @embedFile("assets/xterm.mjs");
pub const addon_fit_mjs = @embedFile("assets/addon-fit.mjs");

pub const all = [_]Asset{
    .{ .path = "index.html", .bytes = index_html, .content_type = "text/html; charset=utf-8" },
    .{ .path = "assets/xterm.css", .bytes = xterm_css, .content_type = "text/css; charset=utf-8" },
    .{ .path = "assets/xterm.mjs", .bytes = xterm_mjs, .content_type = "text/javascript; charset=utf-8" },
    .{ .path = "assets/addon-fit.mjs", .bytes = addon_fit_mjs, .content_type = "text/javascript; charset=utf-8" },
};

/// Look up an asset by its request path. The path must already have the
/// leading slash removed and must match one of the entries exactly.
pub fn find(path: []const u8) ?Asset {
    for (all) |a| {
        if (std.mem.eql(u8, a.path, path)) return a;
    }
    return null;
}

// ===========================================================================
// Tests
// ===========================================================================

test "zaif web assets find serves the page and the xterm files" {
    const page = find("index.html") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("text/html; charset=utf-8", page.content_type);
    try std.testing.expect(std.mem.indexOf(u8, page.bytes, "<!doctype html>") != null);

    const css = find("assets/xterm.css") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, css.bytes, ".xterm") != null);

    const mjs = find("assets/xterm.mjs") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, mjs.bytes, "export") != null);

    const fit = find("assets/addon-fit.mjs") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, fit.bytes, "fit") != null);
}

test "zaif web assets find rejects traversal and unknown paths" {
    try std.testing.expect(find("../index.html") == null);
    try std.testing.expect(find("assets/../../etc/passwd") == null);
    try std.testing.expect(find("/index.html") == null);
    try std.testing.expect(find("index.html.bak") == null);
    try std.testing.expect(find("") == null);
}

test "the browser terminal page has a phone key bar" {
    const page = find("index.html") orelse return error.TestUnexpectedResult;
    // A phone keyboard has no Esc, Tab, Ctrl or arrows: the page offers them
    // as buttons, shown only on coarse pointers and narrow screens, and sends
    // them through the same Ge path as typed keys (sticky modifiers, read-only).
    try std.testing.expect(std.mem.indexOf(u8, page.bytes, "id=\"keybar\"") != null);
    for ([_][]const u8{ "esc", "tab", "ctrl", "left", "up", "down", "right" }) |key| {
        const needle = try std.fmt.allocPrint(std.testing.allocator, "data-key=\"{s}\"", .{key});
        defer std.testing.allocator.free(needle);
        try std.testing.expect(std.mem.indexOf(u8, page.bytes, needle) != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, page.bytes, "@media (pointer: coarse)") != null);
    try std.testing.expect(std.mem.indexOf(u8, page.bytes, "u(\"keybar\")") != null);
    try std.testing.expect(std.mem.indexOf(u8, page.bytes, "Ge(seqs[name])") != null);
    // The page told the user to run `zeg web ...`; the gateway is zaif's.
    try std.testing.expect(std.mem.indexOf(u8, page.bytes, "zeg web") == null);
}
