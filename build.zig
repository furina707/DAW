const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // Default to ReleaseFast: the software UI rasterizer needs optimized loops to match display Hz.
    // Override with -Drelease=false for a debug build.
    const release = b.option(bool, "release", "optimize for end users") orelse true;
    const optimize: std.builtin.OptimizeMode = if (release) .ReleaseFast else .Debug;

    // Pure-Zig DAW executable (CPUI drives the UI)
    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = false,
    });
    for ([_][]const u8{ "user32", "gdi32", "shell32", "ole32", "mfplat", "mfreadwrite", "comdlg32", "dwmapi", "kernel32" }) |lib| {
        mod.linkSystemLibrary(lib, .{});
    }
    const exe = b.addExecutable(.{
        .name = "ToneStudio",
        .root_module = mod,
    });
    exe.subsystem = .windows;
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    const run_step = b.step("run", "Run ToneStudio DAW");
    run_step.dependOn(&run.step);

    // CPUI unit tests (pure Zig)
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/cpui/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = false,
    });
    for ([_][]const u8{ "user32", "gdi32", "kernel32" }) |lib| {
        test_mod.linkSystemLibrary(lib, .{});
    }
    const unit_tests = b.addTest(.{ .root_module = test_mod });
    const run_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run CPUI unit tests");
    test_step.dependOn(&run_tests.step);

    // Pure-Zig Ogg Vorbis decoder unit tests
    const vorbis_test_mod = b.createModule(.{
        .root_source_file = b.path("src/vorbis.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = false,
    });
    const vorbis_tests = b.addTest(.{ .root_module = vorbis_test_mod });
    const run_vorbis_tests = b.addRunArtifact(vorbis_tests);
    test_step.dependOn(&run_vorbis_tests.step);

    // Pure-Zig piano synthesizer unit tests
    const piano_test_mod = b.createModule(.{
        .root_source_file = b.path("src/piano.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = false,
    });
    for ([_][]const u8{ "user32", "ole32", "kernel32" }) |lib| {
        piano_test_mod.linkSystemLibrary(lib, .{});
    }
    const piano_tests = b.addTest(.{ .root_module = piano_test_mod });
    const run_piano_tests = b.addRunArtifact(piano_tests);
    test_step.dependOn(&run_piano_tests.step);

    // Mixer live mute/solo unit tests
    const mixer_test_mod = b.createModule(.{
        .root_source_file = b.path("src/mixer.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = false,
    });
    for ([_][]const u8{ "user32", "gdi32", "ole32", "mfplat", "mfreadwrite", "kernel32" }) |lib| {
        mixer_test_mod.linkSystemLibrary(lib, .{});
    }
    const mixer_tests = b.addTest(.{ .root_module = mixer_test_mod });
    const run_mixer_tests = b.addRunArtifact(mixer_tests);
    test_step.dependOn(&run_mixer_tests.step);

    // Audio decode/resample and replica transcription unit tests
    for ([_][]const u8{ "src/audio.zig", "src/replica_song.zig" }) |root| {
        const extra_mod = b.createModule(.{
            .root_source_file = b.path(root),
            .target = target,
            .optimize = optimize,
            .link_libc = false,
        });
        for ([_][]const u8{ "user32", "ole32", "mfplat", "mfreadwrite", "kernel32" }) |lib| {
            extra_mod.linkSystemLibrary(lib, .{});
        }
        const extra_tests = b.addTest(.{ .root_module = extra_mod });
        const run_extra = b.addRunArtifact(extra_tests);
        test_step.dependOn(&run_extra.step);
    }
}
