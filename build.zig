const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "spinip",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            // ReleaseFast still embeds DWARF by default, which alone turns a
            // ~1.5 MB binary into ~10 MB; the tarball ships code, not debug info.
            .strip = optimize != .debug,
        }),
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run spinip");
    run_step.dependOn(&run_cmd.step);

    const unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);

    // The library: the same code, with a C ABI on the front. Any host that
    // can dlopen it can drive a measurement — SQLite is one of them.
    const lib = b.addLibrary(.{
        .name = "spinip",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/abi.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .strip = optimize != .debug,
        }),
    });
    b.installArtifact(lib);

    // SQLite derives an extension's entry point from its file name:
    // "spinip.so" is loaded as "sqlite3_spinip_init". The library manager
    // would have called the same file "libspinip.so", so the file is
    // installed under the name the loader expects.
    const lib_name = switch (target.result.os.tag) {
        .windows => "spinip.dll",
        else => "spinip.so",
    };
    const renamed = b.addInstallFileWithDir(lib.getEmittedBin(), .{ .custom = "." }, lib_name);
    b.getInstallStep().dependOn(&renamed.step);

    // The SQLite structures are ABI: their offsets have to match what the
    // C compiler says. The Zig mirror prints its offsets, the C program
    // prints the host's, and tools/check_sqlite_abi.sh diffs the two.
    const abi_module = b.createModule(.{
        .root_source_file = b.path("src/sqlite_abi.zig"),
        .target = target,
        .optimize = optimize,
    });
    const layout_module = b.createModule(.{
        .root_source_file = b.path("tools/sqlite_abi_layout.zig"),
        .target = target,
        .optimize = optimize,
    });
    layout_module.addImport("sqlite_abi", abi_module);
    const layout = b.addExecutable(.{
        .name = "sqlite-abi-layout",
        .root_module = layout_module,
    });
    b.installArtifact(layout);
    const layout_step = b.step("sqlite-abi-layout", "Print the SQLite ABI layout from Zig");
    layout_step.dependOn(&b.addRunArtifact(layout).step);
}
