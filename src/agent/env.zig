//! The bash tool environment: inherited variables with secret-looking names
//! dropped unless the config allows them.

const std = @import("std");
const config = @import("../config.zig");

/// Environment for the bash tool. Secret-looking variables are dropped unless
/// the config lists them in bash_env_allow, so a transcript-reading or
/// prompt-injected model cannot just run `env` and walk off with an API key.
pub fn inheritEnviron(alloc: std.mem.Allocator, session_dir: []const u8, allow: []const []const u8) !std.process.Environ.Map {
    var map: std.process.Environ.Map = .init(alloc);
    errdefer map.deinit();
    var i: usize = 0;
    while (std.c.environ[i]) |entry| : (i += 1) {
        const kv = std.mem.span(entry);
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        const name = kv[0..eq];
        if (isSecretName(name) and !listedIn(name, allow)) continue;
        try map.put(name, kv[eq + 1 ..]);
    }
    try map.put("ZAIF_AI_SESSION", session_dir);
    return map;
}

fn isSecretName(name: []const u8) bool {
    return config.isSecretEnvName(name);
}

fn listedIn(name: []const u8, allow: []const []const u8) bool {
    for (allow) |item| {
        if (std.mem.eql(u8, item, name)) return true;
    }
    return false;
}

test "secret env names are recognised" {
    try std.testing.expect(isSecretName("DEEPSEEK_KEY"));
    try std.testing.expect(isSecretName("ANTHROPIC_API_KEY"));
    try std.testing.expect(isSecretName("GH_TOKEN"));
    try std.testing.expect(isSecretName("aws_secret_access_key"));
    try std.testing.expect(!isSecretName("PATH"));
    try std.testing.expect(!isSecretName("HOME"));
}
