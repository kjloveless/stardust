const std = @import("std");

pub fn build(b: *std.Build) void {
    const default_target: std.Target.Query = switch (b.graph.host.result.os.tag) {
        .windows => .{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu },
        .macos => .{ .cpu_arch = .aarch64, .os_tag = .macos, .os_version_min = .{ .semver = .{ .major = 14, .minor = 0, .patch = 0 } } },
        else => .{},
    };
    const target = b.standardTargetOptions(.{ .default_target = default_target });
    const optimize = b.standardOptimizeOption(.{});
    const jsc_dir = b.option([]const u8, "jsc-dir", "Directory containing the Windows JavaScriptCore DLL and runtime DLLs");
    const test_step = b.step("test", "Run the shared Zig engine tests");
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(tests).step);

    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const executable = b.addExecutable(.{ .name = "Stardust", .root_module = module });
    const smoke = b.step("smoke-jsc", "Verify the installed JavaScriptCore runtime, DOM callback and exception path");
    const smoke_browser = b.step("smoke-browser", "Verify fixture rendering and browser navigation");
    const check = b.step("check", "Compile the browser without installing it");
    check.dependOn(&executable.step);

    const platform = target.result;
    if (platform.os.tag == .macos and platform.cpu.arch == .aarch64) {
        const sdk_output = switch (b.runFallible(&.{ "xcrun", "--sdk", "macosx", "--show-sdk-path" }, .{})) {
            .success => |stdout| stdout,
            else => @panic("Install the Apple command-line tools to build Stardust."),
        };
        const sdk = std.mem.trim(u8, sdk_output, " \r\n\t");
        const objects = b.addSystemCommand(&.{
            "xcrun",                     "--sdk", "macosx",  "clang", "-fobjc-arc", "-fblocks", "-arch", "arm64",
            "-mmacosx-version-min=14.0", "-Wall", "-Wextra", "-c",
        });
        objects.addFileArg(b.path("src/macos.m"));
        objects.addFileInput(b.path("src/platform.h"));
        objects.addFileInput(b.path("src/script_platform.h"));
        objects.addArg("-o");
        module.addObjectFile(objects.addOutputFileArg("macos.o"));
        module.addSystemFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "System/Library/Frameworks" }) });
        module.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "usr/lib" }) });
        for ([_][]const u8{ "AppKit", "CoreGraphics", "CoreText", "Foundation", "ImageIO", "WebKit" }) |framework|
            module.linkFramework(framework, .{});
        module.linkSystemLibrary("objc", .{});
        const worker_module = b.createModule(.{
            .root_source_file = b.path("src/script_worker.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        const worker_objects = b.addSystemCommand(&.{
            "xcrun",                     "--sdk", "macosx",  "clang", "-fobjc-arc", "-fblocks", "-arch", "arm64",
            "-mmacosx-version-min=14.0", "-Wall", "-Wextra", "-c",
        });
        worker_objects.addFileArg(b.path("src/script_worker_macos.m"));
        worker_objects.addFileInput(b.path("src/script_platform.h"));
        worker_objects.addArg("-o");
        worker_module.addObjectFile(worker_objects.addOutputFileArg("script_worker.o"));
        worker_module.addSystemFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "System/Library/Frameworks" }) });
        worker_module.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "usr/lib" }) });
        worker_module.linkFramework("Security", .{});
        worker_module.linkFramework("CoreFoundation", .{});
        worker_module.linkSystemLibrary("objc", .{});
        const worker = b.addExecutable(.{ .name = "StardustScript", .root_module = worker_module });
        check.dependOn(&worker.step);
        const service = "Stardust.app/Contents/XPCServices/StardustScript.xpc";
        const worker_binary = b.addInstallFile(worker.getEmittedBin(), service ++ "/Contents/MacOS/StardustScript");
        const worker_metadata = b.addInstallFile(b.path("src/ScriptService.plist"), service ++ "/Contents/Info.plist");
        const sign_worker = b.addSystemCommand(&.{ "codesign", "--force", "--sign", "-", "--entitlements" });
        sign_worker.addFileArg(b.path("src/ScriptSandbox.plist"));
        sign_worker.addDirectoryArg2(b.graph.path(.install_prefix, service), .{});
        sign_worker.step.dependOn(&worker_binary.step);
        sign_worker.step.dependOn(&worker_metadata.step);
        sign_worker.has_side_effects = true;

        const binary = b.addInstallFile(executable.getEmittedBin(), "Stardust.app/Contents/MacOS/Stardust");
        const metadata = b.addInstallFile(b.path("src/Info.plist"), "Stardust.app/Contents/Info.plist");
        const sign = b.addSystemCommand(&.{ "codesign", "--force", "--sign", "-" });
        sign.addDirectoryArg2(b.graph.path(.install_prefix, "Stardust.app"), .{});
        sign.step.dependOn(&binary.step);
        sign.step.dependOn(&metadata.step);
        sign.step.dependOn(&sign_worker.step);
        sign.has_side_effects = true;
        b.getInstallStep().dependOn(&sign.step);
        attachSmoke(b, smoke, b.graph.path(.install_prefix, "Stardust.app/Contents/MacOS/Stardust"), "--smoke-jsc");
        attachSmoke(b, smoke_browser, b.graph.path(.install_prefix, "Stardust.app/Contents/MacOS/Stardust"), "--smoke-browser");
    } else if (platform.os.tag == .windows and platform.cpu.arch == .x86_64 and platform.abi == .gnu) {
        const translate = b.addTranslateC(.{ .root_source_file = b.path("src/win32_api.h"), .target = target, .optimize = optimize });
        module.addImport("win32", translate.createModule());
        module.addCSourceFile(.{ .file = b.path("src/windows_graphics.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra" } });
        module.addCSourceFile(.{ .file = b.path("src/script_host_windows.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra" } });
        for ([_][]const u8{ "user32", "gdi32", "winhttp", "d2d1", "dwrite", "windowscodecs", "ole32", "uuid", "shell32", "userenv", "advapi32" }) |library|
            module.linkSystemLibrary(library, .{});
        executable.subsystem = .windows;
        const worker_module = b.createModule(.{
            .root_source_file = b.path("src/script_worker.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        worker_module.addCSourceFile(.{ .file = b.path("src/script_worker_windows.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra" } });
        worker_module.linkSystemLibrary("advapi32", .{});
        const worker = b.addExecutable(.{ .name = "StardustScript", .root_module = worker_module });
        check.dependOn(&worker.step);
        const worker_folder = "Stardust-windows-x64/script-worker";
        b.getInstallStep().dependOn(&b.addInstallFile(worker.getEmittedBin(), worker_folder ++ "/StardustScript.exe").step);
        const destination = "Stardust-windows-x64/Stardust.exe";
        b.getInstallStep().dependOn(&b.addInstallFile(executable.getEmittedBin(), destination).step);
        if (jsc_dir) |directory| {
            const runtime = b.addInstallDirectory(.{
                .source_dir = .{ .cwd_relative = directory },
                .install_dir = .prefix,
                .install_subdir = worker_folder,
            });
            b.getInstallStep().dependOn(&runtime.step);
        }
        attachSmoke(b, smoke, b.graph.path(.install_prefix, destination), "--smoke-jsc");
        attachSmoke(b, smoke_browser, b.graph.path(.install_prefix, destination), "--smoke-browser");
    } else {
        @panic("Stardust targets aarch64-macos and x86_64-windows-gnu.");
    }
}

fn attachSmoke(b: *std.Build, step: *std.Build.Step, executable: std.Build.LazyPath, argument: []const u8) void {
    const run = b.addRunFile(executable);
    run.addArg(argument);
    run.step.dependOn(b.getInstallStep());
    step.dependOn(&run.step);
}
