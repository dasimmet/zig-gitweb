const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const libgit2_dep = b.dependency("libgit2", .{
        .target = target,
        .optimize = optimize,
        .@"experimental-sha256" = true,
    });
    const libgit2_lib = libgit2_dep.artifact("git2");

    // libgit2's include/git2/oid.h does `#include "experimental.h"`, which
    // resolves to the bundled empty include/git2/experimental.h before the
    // generated ConfigHeader in translate-c. Define the macro explicitly so
    // the translated Zig bindings match the SHA-256 ABI compiled into libgit2.
    const git2_header = b.addWriteFiles().add("git2_include.h",
        \\#define GIT_EXPERIMENTAL_SHA256 1
        \\#include "git2.h"
        \\
    );
    const git2_translate = b.addTranslateC(.{
        .root_source_file = git2_header,
        .target = target,
        .optimize = optimize,
    });
    git2_translate.defineCMacro("GIT_EXPERIMENTAL_SHA256", "1");
    git2_translate.addIncludePath(libgit2_lib.getEmittedIncludeTree());
    const git2_mod = git2_translate.createModule();
    git2_mod.linkLibrary(libgit2_lib);

    // CGI executable
    const exe = b.addExecutable(.{
        .name = "gitweb.cgi",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "git2", .module = git2_mod },
            },
        }),
    });

    b.installArtifact(exe);

    // Standalone HTTP server executable (usable as `git web` when on PATH)
    const server_exe = b.addExecutable(.{
        .name = "git-web",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/server.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "git2", .module = git2_mod },
            },
        }),
    });

    b.installArtifact(server_exe);

    // Run CGI command
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const run_step = b.step("run", "Run the CGI app");
    run_step.dependOn(&run_cmd.step);

    // Run standalone HTTP server
    const serve_cmd = b.addRunArtifact(server_exe);
    serve_cmd.step.dependOn(b.getInstallStep());
    serve_cmd.addPassthruArgs();

    const serve_step = b.step("serve", "Run the standalone HTTP server");
    serve_step.dependOn(&serve_cmd.step);

    // Tests
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "git2", .module = git2_mod },
            },
        }),
    });

    const server_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/server.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "git2", .module = git2_mod },
            },
        }),
    });

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    test_step.dependOn(&b.addRunArtifact(server_tests).step);
}
