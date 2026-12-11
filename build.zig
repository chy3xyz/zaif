const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const agent_mod = b.createModule(.{
        .root_source_file = b.path("src/agent.zig"),
        .target = target,
        .optimize = optimize,
    });
    // The agent calls a few POSIX entry points (getcwd, write, mkdir) through
    // extern "c" declarations. macOS always links libSystem, but on Linux
    // libc has to be requested explicitly or those declarations fail to
    // compile ("dependency on libc must be explicitly specified").
    agent_mod.link_libc = true;

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    exe_mod.link_libc = true;

    const exe = b.addExecutable(.{
        .name = "zaif",
        .root_module = exe_mod,
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    const run_step = b.step("run", "Run zaif");
    run_step.dependOn(&run_cmd.step);

    const tests = b.addTest(.{
        .root_module = agent_mod,
    });
    const run_tests = b.addRunArtifact(tests);

    // The browser gateway (src/web) is a module of its own: it does not
    // depend on the agent core, so it is tested on its own too.
    const web_mod = b.createModule(.{
        .root_source_file = b.path("src/web/mod.zig"),
        .target = target,
        .optimize = optimize,
    });
    web_mod.link_libc = true;
    const web_tests = b.addTest(.{
        .root_module = web_mod,
    });
    const run_web_tests = b.addRunArtifact(web_tests);

    // The CLI (src/main.zig) parses the command line in a function the tests
    // can call, so it gets a test root of its own.
    const cli_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    cli_mod.link_libc = true;
    const cli_tests = b.addTest(.{
        .root_module = cli_mod,
    });
    const run_cli_tests = b.addRunArtifact(cli_tests);

    const test_step = b.step("test", "Run the unit tests");
    test_step.dependOn(&run_tests.step);
    test_step.dependOn(&run_web_tests.step);
    test_step.dependOn(&run_cli_tests.step);
}
