const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const ffmpeg_dep = b.dependency("ffmpeg", .{
        .target = target,
        .optimize = optimize,
    });
    // The fork ships bindings for its own FFmpeg 8.1.3; src/av follows the
    // 9.0.1 the Bazel build uses.
    const av_mod = ffmpeg_dep.module("av");

    // Each package only imports those below it: media, then converter, image, video;
    // audio sits beside image. conformance holds the samples and imports nothing.
    const conformance_mod = b.addModule("conformance", .{
        .root_source_file = b.path("src/conformance/root.zig"),
    });

    const media_mod = b.addModule("media", .{
        .root_source_file = b.path("src/media/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "av", .module = av_mod },
            .{ .name = "conformance", .module = conformance_mod },
        },
    });

    const converter_mod = b.addModule("converter", .{
        .root_source_file = b.path("src/converter/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "av", .module = av_mod },
            .{ .name = "media", .module = media_mod },
        },
    });

    const image_mod = b.addModule("image", .{
        .root_source_file = b.path("src/image/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "av", .module = av_mod },
            .{ .name = "media", .module = media_mod },
            .{ .name = "converter", .module = converter_mod },
            .{ .name = "conformance", .module = conformance_mod },
        },
    });

    const video_mod = b.addModule("video", .{
        .root_source_file = b.path("src/video/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "av", .module = av_mod },
            .{ .name = "media", .module = media_mod },
            .{ .name = "converter", .module = converter_mod },
            .{ .name = "image", .module = image_mod },
            .{ .name = "conformance", .module = conformance_mod },
        },
    });

    const audio_mod = b.addModule("audio", .{
        .root_source_file = b.path("src/audio/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "av", .module = av_mod },
            .{ .name = "media", .module = media_mod },
            .{ .name = "converter", .module = converter_mod },
            .{ .name = "conformance", .module = conformance_mod },
        },
    });

    const lib_mod = b.addModule("zmm", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "av", .module = av_mod },
            .{ .name = "media", .module = media_mod },
            .{ .name = "converter", .module = converter_mod },
            .{ .name = "image", .module = image_mod },
            .{ .name = "video", .module = video_mod },
            .{ .name = "audio", .module = audio_mod },
        },
    });

    const conformance_test_mod = b.createModule(.{
        .root_source_file = b.path("src/conformance/conformance.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "conformance", .module = conformance_mod },
            .{ .name = "av", .module = av_mod },
            .{ .name = "media", .module = media_mod },
            .{ .name = "converter", .module = converter_mod },
            .{ .name = "image", .module = image_mod },
            .{ .name = "video", .module = video_mod },
            .{ .name = "audio", .module = audio_mod },
        },
    });

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zmm", .module = lib_mod },
        },
    });

    const lib = b.addLibrary(.{
        .name = "zmm",
        .root_module = lib_mod,
    });

    b.installArtifact(lib);

    const exe = b.addExecutable(.{
        .name = "zmm",
        .root_module = exe_mod,
    });

    b.installArtifact(exe);

    const run_step = b.step("run", "Run the app");

    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);

    run_cmd.step.dependOn(b.getInstallStep());

    run_cmd.addPassthruArgs();

    const demo_step = b.step("demo", "Re-encode src/conformance/samples/earth.mp4 to zig-out/earth_h264.mp4");
    const demo_cmd = b.addRunArtifact(exe);
    demo_cmd.addFileArg(b.path("src/conformance/samples/earth.mp4"));
    // Rerun on every invocation, since the point is to watch it run.
    demo_cmd.has_side_effects = true;
    const demo_output = demo_cmd.addOutputFileArg("earth_h264.mp4");
    demo_step.dependOn(&b.addInstallFile(demo_output, "earth_h264.mp4").step);

    const test_step = b.step("test", "Run tests");
    const check_step = b.step("check", "Run checks");

    const tested_modules = [_]*std.Build.Module{ media_mod, converter_mod, image_mod, video_mod, audio_mod, conformance_test_mod, lib_mod, exe_mod };
    for (tested_modules) |tested_module| {
        const module_tests = b.addTest(.{
            .root_module = tested_module,
        });

        test_step.dependOn(&b.addRunArtifact(module_tests).step);
        check_step.dependOn(&module_tests.step);
    }

    const lib_check = b.addLibrary(.{
        .name = "zmm",
        .root_module = lib_mod,
    });

    const exe_check = b.addExecutable(.{
        .name = "zmm",
        .root_module = exe_mod,
    });

    check_step.dependOn(&lib_check.step);
    check_step.dependOn(&exe_check.step);
}
