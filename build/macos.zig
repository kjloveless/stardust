const std = @import("std");
const Build = std.Build;
const Compile = Build.Step.Compile;
const sources_dir = "src/platform/macos/";

pub fn install(b: *Build, app: *Compile, worker: *Compile) Build.LazyPath {
    const sdk = std.mem.trim(u8, b.run(&.{ "xcrun", "--sdk", "macosx", "--show-sdk-path" }), " \r\n\t");
    objc(b, app.root_module, sdk, &.{ "app", "graphics", "transport", "script_host" }, &.{
        "AppKit", "CoreGraphics", "CoreText", "Foundation", "ImageIO",
    });
    objc(b, worker.root_module, sdk, &.{"script_worker"}, &.{ "Security", "CoreFoundation" });

    // Sign the nested XPC service before sealing the app.
    const path = "Stardust.app";
    const xpc = path ++ "/Contents/XPCServices/StardustScript.xpc";
    const service = signBundle(b, worker, xpc, sources_dir ++ "ScriptService.plist", sources_dir ++ "ScriptSandbox.plist");
    const bundle = signBundle(b, app, path, sources_dir ++ "Info.plist", null);
    bundle.dependOn(service);
    b.getInstallStep().dependOn(bundle);
    return b.graph.path(.install_prefix, path ++ "/Contents/MacOS/Stardust");
}

fn objc(b: *Build, module: *Build.Module, sdk: []const u8, comptime sources: []const []const u8, frameworks: []const []const u8) void {
    inline for (sources) |source| {
        const clang = b.addSystemCommand(&.{ "xcrun", "--sdk", "macosx", "clang" });
        clang.addArgs(&.{ "-arch", "arm64", "-mmacosx-version-min=14.0" });
        clang.addArgs(&.{ "-fobjc-arc", "-fblocks", "-Wall", "-Wextra", "-c" });
        clang.addFileArg(b.path(sources_dir ++ source ++ ".m"));
        clang.addArgs(&.{ "-MMD", "-MF" });
        _ = clang.addDepFileOutputArg(source ++ ".d");
        clang.addArg("-o");
        module.addObjectFile(clang.addOutputFileArg(source ++ ".o"));
    }
    module.addSystemFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "System/Library/Frameworks" }) });
    module.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "usr/lib" }) });
    for (frameworks) |framework| module.linkFramework(framework, .{});
    module.linkSystemLibrary("objc", .{});
}

fn signBundle(b: *Build, exe: *Compile, path: []const u8, plist: []const u8, entitlements: ?[]const u8) *Build.Step {
    const sign = b.addSystemCommand(&.{ "codesign", "--force", "--sign", "-" });
    if (entitlements) |file| {
        sign.addArg("--entitlements");
        sign.addFileArg(b.path(file));
    }
    sign.addDirectoryArg2(b.graph.path(.install_prefix, path), .{});
    sign.has_side_effects = true;

    const binary = b.pathJoin(&.{ path, "Contents/MacOS", exe.name });
    const info = b.pathJoin(&.{ path, "Contents/Info.plist" });
    sign.step.dependOn(&b.addInstallFile(exe.getEmittedBin(), binary).step);
    sign.step.dependOn(&b.addInstallFile(b.path(plist), info).step);
    return &sign.step;
}
