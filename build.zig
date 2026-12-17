const std = @import("std");

pub fn build(builder: *std.Build) void {
    const target = builder.standardTargetOptions(.{});
    const optimize = builder.standardOptimizeOption(.{});

    // Built from source, so that nothing has to be installed. Unoptimized,
    // laying text out and drawing glyphs takes about twice as long.
    const library_optimize: std.lang.Optimize =
        if (optimize == .debug) .fast else optimize;
    const freetype = builder.dependency("freetype", .{
        .target = target,
        .optimize = library_optimize,
        // The bitmaps of color emoji are stored as PNG.
        .@"enable-libpng" = true,
    });
    const harfbuzz = builder.dependency("harfbuzz", .{
        .target = target,
        .optimize = library_optimize,
    });
    const unibreak_source = builder.dependency("libunibreak", .{}).path("src");
    const unibreak = builder.addLibrary(.{
        .name = "unibreak",
        .linkage = .static,
        .root_module = builder.createModule(.{
            .target = target,
            .optimize = library_optimize,
            .link_libc = true,
        }),
    });
    unibreak.root_module.addCSourceFiles(.{
        .root = unibreak_source,
        .files = &.{
            "unibreakbase.c",
            "unibreakdef.c",
            "linebreak.c",
            "linebreakdata.c",
            "linebreakdef.c",
            "eastasianwidthdef.c",
            "emojidef.c",
            "graphemebreak.c",
            "wordbreak.c",
        },
    });

    const translate_text = builder.addTranslateC(.{
        .root_source_file = builder.path("src/text.h"),
        .target = target,
        .optimize = optimize,
    });
    // The packages wrap the original sources, which hold the headers.
    const freetype_source = freetype.builder.dependency("freetype", .{});
    const harfbuzz_source = harfbuzz.builder.dependency("harfbuzz", .{});
    translate_text.addIncludePath(freetype_source.path("include"));
    translate_text.addIncludePath(harfbuzz_source.path("src"));
    translate_text.addIncludePath(unibreak_source);

    const vulkan_headers = builder.dependency("vulkan_headers", .{});
    const vulkan = builder.dependency("vulkan", .{
        .registry = vulkan_headers.path("registry/vk.xml"),
    });

    const module = builder.addModule("gfx", .{
        .root_source_file = builder.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{
                .name = "ft",
                .module = translate_text.createModule(),
            },
            .{
                .name = "vulkan",
                .module = vulkan.module("vulkan-zig"),
            },
        },
    });
    module.linkLibrary(harfbuzz.artifact("harfbuzz"));
    module.linkLibrary(freetype.artifact("freetype"));
    module.linkLibrary(unibreak);

    const sdf = @embedFile("src/shaders/sdf.wgsl");
    const shaders = builder.addWriteFiles();
    inline for (.{
        .{ "rect", sdf ++ @embedFile("src/shaders/rect.wgsl") },
        .{ "blur", @embedFile("src/shaders/blur.wgsl") },
        .{ "composite", sdf ++ @embedFile("src/shaders/composite.wgsl") },
        .{ "quad", @embedFile("src/shaders/quad.wgsl") },
    }) |shader| {
        const name, const source = shader;
        const naga = builder.addSystemCommand(&.{"naga"});
        naga.addFileArg(shaders.add(name ++ ".wgsl", source));
        const spirv = naga.addOutputFileArg(name ++ ".spv");
        module.addAnonymousImport(name ++ ".spv", .{
            .root_source_file = spirv,
        });
    }

    const unit_tests = builder.addTest(.{
        .root_module = module,
    });
    const run_unit_tests = builder.addRunArtifact(unit_tests);

    const test_step = builder.step("test", "Run unit tests");
    test_step.dependOn(&run_unit_tests.step);

    if (!builder.isRoot()) return;
    const zlinter = builder.lazyImport(@This(), "zlinter") orelse return;

    const lint_step = builder.step("lint", "Run linter");
    lint_step.dependOn(step: {
        var linter = zlinter.builder(builder, .{});
        linter.addPaths(.{
            .include_dirs = &.{builder.path("src")},
            .include_files = &.{
                builder.path("build.zig"),
                builder.path("build.zig.zon"),
            },
        });
        inline for (std.enums.values(zlinter.BuiltinLintRule)) |rule| {
            if (rule == .declaration_naming) {
                linter.addRule(.{ .builtin = rule }, .{
                    .decl_name_min_len = .off,
                });
            } else if (rule == .field_naming) {
                linter.addRule(.{ .builtin = rule }, .{
                    .error_field_min_len = .off,
                    .enum_field_min_len = .off,
                    .struct_field_min_len = .off,
                    .union_field_min_len = .off,
                });
            } else if (rule == .require_braces) {
                linter.addRule(.{ .builtin = rule }, .{
                    .if_statement = .off,
                    .for_statement = .off,
                    .catch_statement = .off,
                });
            } else if (rule == .require_doc_comment) {
                linter.addRule(.{ .builtin = rule }, .{
                    .public_severity = .off,
                });
            } else {
                linter.addRule(.{ .builtin = rule }, .{});
            }
        }

        break :step linter.build();
    });
}
