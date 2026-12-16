const std = @import("std");
const Build = std.Build;
const Compile = Build.Step.Compile;
const sources_dir = "src/platform/windows/";

pub fn install(b: *Build, app: *Compile, worker: *Compile, runtime: ?[]const u8) Build.LazyPath {
    const root = app.root_module;
    const win32 = b.addTranslateC(.{
        .root_source_file = b.path(sources_dir ++ "win32_api.h"),
        .target = root.resolved_target.?,
        .optimize = root.optimize.?,
    });
    root.addImport("win32", win32.createModule());
    app.subsystem = .windows;

    const flags = &.{ "-std=c11", "-Wall", "-Wextra" };
    root.addCSourceFiles(.{ .files = &.{ sources_dir ++ "graphics.c", sources_dir ++ "script_host.c" }, .flags = flags });
    worker.root_module.addCSourceFile(.{ .file = b.path(sources_dir ++ "script_worker.c"), .flags = flags });
    const libs = [_][]const u8{
        "user32", "gdi32", "winhttp", "d2d1",    "dwrite",   "windowscodecs",
        "ole32",  "uuid",  "shell32", "userenv", "advapi32",
    };
    for (libs) |lib| root.linkSystemLibrary(lib, .{});
    worker.root_module.linkSystemLibrary("advapi32", .{});

    const browser = "Stardust-windows-x64/Stardust.exe";
    const scripts = "Stardust-windows-x64/script-worker";
    b.getInstallStep().dependOn(&b.addInstallFile(app.getEmittedBin(), browser).step);
    b.getInstallStep().dependOn(&b.addInstallFile(worker.getEmittedBin(), scripts ++ "/StardustScript.exe").step);
    if (runtime) |dir| b.installDirectory(.{
        .source_dir = .{ .cwd_relative = dir },
        .install_dir = .prefix,
        .install_subdir = scripts,
    });
    return b.graph.path(.install_prefix, browser);
}
