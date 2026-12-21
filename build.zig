const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const dvui_dep = b.dependency("dvui", .{ .target = target, .optimize = optimize, .backend = .sdl3 });

    const exe = b.addExecutable(.{
        .name = "sumaki",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    exe.root_module.addImport("dvui", dvui_dep.module("dvui_sdl3"));
    exe.root_module.addCSourceFile(.{ .file = b.path("src/c/dr_mp3.c"), .flags = &.{"-O2"} });
    exe.root_module.addIncludePath(b.path("src/c"));
    exe.root_module.link_libc = true;
    exe.root_module.addImport("assets", b.createModule(.{ .root_source_file = b.path("assets/assets.zig") }));
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    b.step("run", "Run Sumaki").dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);

    const video_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/video_tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    video_tests.root_module.addImport("dvui", dvui_dep.module("dvui_sdl3"));
    video_tests.root_module.addImport("assets", b.createModule(.{ .root_source_file = b.path("assets/assets.zig") }));
    video_tests.root_module.addIncludePath(b.path("src/c"));
    video_tests.root_module.addCSourceFile(.{ .file = b.path("src/c/dr_mp3.c"), .flags = &.{"-O2"} });
    inline for (.{ "CoreImage", "CoreGraphics", "Foundation", "AVFoundation", "CoreMedia", "CoreVideo", "AppKit", "AVKit", "ImageIO", "CoreText" }) |framework| {
        video_tests.root_module.linkFramework(framework, .{});
        exe.root_module.linkFramework(framework, .{});
    }
    test_step.dependOn(&b.addRunArtifact(video_tests).step);
}
