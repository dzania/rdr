const std = @import("std");

/// Homebrew's MuPDF ships no pkg-config file, so its paths are spelled out.
const mupdf_prefix = "/opt/homebrew/opt/mupdf";

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // Nix builds turn this off: Zig then finds Nix's MuPDF through
    // NIX_CFLAGS_COMPILE and NIX_LDFLAGS, without Homebrew headers mixed in.
    const homebrew = b.option(bool, "homebrew", "Use MuPDF from " ++ mupdf_prefix ++ " (default: true)") orelse true;

    const shim = b.addTranslateC(.{
        .root_source_file = b.path("src/shim.h"),
        .target = target,
        .optimize = optimize,
    });

    const sqlite = b.addTranslateC(.{
        .root_source_file = b.path("src/sqlite.h"),
        .target = target,
        .optimize = optimize,
    });

    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "shim", .module = shim.createModule() },
            .{ .name = "sqlite3", .module = sqlite.createModule() },
        },
    });
    if (homebrew) {
        module.addIncludePath(.{ .cwd_relative = mupdf_prefix ++ "/include" });
        module.addLibraryPath(.{ .cwd_relative = mupdf_prefix ++ "/lib" });
    }
    module.addCSourceFile(.{
        .file = b.path("src/shim.c"),
        .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" },
    });
    // Markdown is turned into HTML by md4c, vendored unchanged, so its own
    // warnings are not rdr's to fix.
    module.addIncludePath(b.path("vendor/md4c"));
    module.addCSourceFiles(.{
        .root = b.path("vendor/md4c"),
        .files = &.{ "md4c.c", "md4c-html.c", "entity.c" },
        .flags = &.{"-std=c99"},
    });
    // Homebrew's libmupdf-third.dylib is a symlink to libmupdf.dylib. Linking
    // both records one install name twice, and dyld then refuses to start the
    // binary ("duplicate linked dylib").
    module.linkSystemLibrary("mupdf", .{});
    // macOS ships SQLite in the SDK and Nix adds it through buildInputs.
    // pkg-config is skipped: it would find Homebrew's keg-only sqlite.pc,
    // whose paths can be left unsubstituted.
    module.linkSystemLibrary("sqlite3", .{ .use_pkg_config = .no });

    const exe = b.addExecutable(.{ .name = "rdr", .root_module = module });
    b.installArtifact(exe);

    const tests = b.addTest(.{ .root_module = module });
    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(tests).step);
}
