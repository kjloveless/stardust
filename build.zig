const std = @import("std");
const Build = std.Build;
const Compile = Build.Step.Compile;

pub fn build(b: *Build) void {
    const default_target: std.Target.Query = switch (b.graph.host.result.os.tag) {
        .macos => .{
            .cpu_arch = .aarch64,
            .os_tag = .macos,
            .os_version_min = .{ .semver = .{ .major = 14, .minor = 0, .patch = 0 } },
        },
        .windows => .{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu },
        else => .{},
    };
    const target = b.standardTargetOptions(.{ .default_target = default_target });
    const optimize = b.standardOptimizeOption(.{});
    const runtime = b.option([]const u8, "jsc-dir", "Windows JavaScriptCore runtime directory");

    const options: Build.Module.CreateOptions = .{ .target = target, .optimize = optimize, .link_libc = true };
    const app = executable(b, options, "Stardust", "src/main.zig");
    const worker = executable(b, options, "StardustScript", "src/script_worker.zig");

    const platform = target.result;
    const installed = if (platform.os.tag == .macos and platform.cpu.arch == .aarch64)
        @import("build/macos.zig").install(b, app, worker)
    else if (platform.os.tag == .windows and platform.cpu.arch == .x86_64 and platform.abi == .gnu)
        @import("build/windows.zig").install(b, app, worker, runtime)
    else
        @panic("Stardust targets aarch64-macos and x86_64-windows-gnu.");

    const check = b.step("check", "Compile the browser and worker without installing");
    check.dependOn(&app.step);
    check.dependOn(&worker.step);

    const test_module = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    const tests = b.addTest(.{ .root_module = test_module });
    b.step("test", "Run the shared engine tests").dependOn(&b.addRunArtifact(tests).step);
    smoke(b, installed, "smoke-browser", "Verify rendering and navigation");
    smoke(b, installed, "smoke-jsc", "Verify the JavaScriptCore worker");
}

fn executable(b: *Build, options: Build.Module.CreateOptions, name: []const u8, source: []const u8) *Compile {
    var root = options;
    root.root_source_file = b.path(source);
    return b.addExecutable(.{ .name = name, .root_module = b.createModule(root) });
}

fn smoke(b: *Build, installed: Build.LazyPath, comptime name: []const u8, description: []const u8) void {
    const run = b.addRunFile(installed);
    run.addArg("--" ++ name);
    run.step.dependOn(b.getInstallStep());
    b.step(name, description).dependOn(&run.step);
}
