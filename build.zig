//! Build examples and docs; generate test source on the host for the selected target.
const std = @import("std");
const builtin = @import("builtin");
const manifest = @import("build.zig.zon");
const Build = std.Build;
const Module = Build.Module;

comptime {
    // Manual AST layouts require the exact compiler version, not just a minimum.
    const required_version = manifest.minimum_zig_version;
    if (!std.mem.eql(u8, builtin.zig_version_string, required_version)) {
        @compileError("zast requires Zig " ++ required_version ++
            "; run `zvm run " ++ required_version ++ " build test`.");
    }
}

fn module(builder: *Build, source: Build.LazyPath, options: Module.CreateOptions) *Module {
    var configuration = options;
    configuration.root_source_file = source;
    return builder.createModule(configuration);
}

fn generateHostSource(
    builder: *Build,
    name: []const u8,
    source: Build.LazyPath,
    host_options: Module.CreateOptions,
    basename: []const u8,
) Build.LazyPath {
    const executable = builder.addExecutable(.{
        .name = name,
        .root_module = module(builder, source, host_options),
    });
    return builder.addRunArtifact(executable).captureStdOut(.{ .basename = basename });
}

fn addTest(
    builder: *Build,
    source: Build.LazyPath,
    base_options: Module.CreateOptions,
    imports: []const Module.Import,
) *Build.Step.Compile {
    var test_options = base_options;
    test_options.imports = imports;
    return builder.addTest(.{ .root_module = module(builder, source, test_options) });
}

pub fn build(builder: *Build) void {
    const options: Module.CreateOptions = .{
        .root_source_file = builder.path("src/root.zig"),
        .target = builder.standardTargetOptions(.{}),
        .optimize = builder.standardOptimizeOption(.{}),
    };
    const zast = builder.addModule("zast", options);
    // Reflection belongs to the JSON examples, not the public library.
    const reflection_source = builder.path("examples/json_schema/reflection.zig");
    const reflection = module(builder, reflection_source, options);
    var example_options = options;
    example_options.imports = &.{.{ .name = "zast", .module = zast }};
    const flatbuf_source = builder.path("examples/flatbuf_json/main.zig");
    const flatbuf_json = module(builder, flatbuf_source, example_options);
    flatbuf_json.addImport("reflection", reflection);
    const flatbuf = builder.addExecutable(.{
        .name = "zast-flatbuf-json",
        .root_module = flatbuf_json,
    });
    builder.installArtifact(flatbuf);

    const documentation = builder.addLibrary(.{ .name = "zast", .root_module = zast });
    const docs = builder.addInstallDirectory(.{
        .source_dir = documentation.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });

    // Only the generators execute on the host; tests compile their stdout for the target.
    var host_options = options;
    host_options.target = builder.graph.host;
    const host_zast = builder.createModule(host_options);
    const host_reflection = module(builder, reflection_source, host_options);
    var host_flatbuf_options = host_options;
    host_flatbuf_options.imports = &.{
        .{ .name = "zast", .module = host_zast },
        .{ .name = "reflection", .module = host_reflection },
    };
    host_options.imports = &.{.{ .name = "zast", .module = host_zast }};
    const reading_source = generateHostSource(
        builder,
        "zast-flatbuf-json",
        flatbuf_source,
        host_flatbuf_options,
        "reading.zig",
    );
    const smoke_source = generateHostSource(
        builder,
        "zast-test-smoke",
        builder.path("tests/generate_smoke.zig"),
        host_options,
        "test_smoke.zig",
    );
    const evaluator_path = builder.path("examples/computational_evaluator.zig");
    const evaluator_source = generateHostSource(
        builder,
        "zast-computational-evaluator",
        evaluator_path,
        host_options,
        "computational_evaluator_generated.zig",
    );
    const stress_path = builder.path("tests/test_stress.zig");
    const bench_exe = builder.addExecutable(.{
        .name = "zast-bench",
        .root_module = module(builder, stress_path, host_options),
    });
    const emit_kernel = builder.addRunArtifact(bench_exe);
    emit_kernel.addArg("--emit-kernel");
    const stress_source = emit_kernel.captureStdOut(.{ .basename = "stress_kernel_generated.zig" });

    const doc_tests_source = doc_tests_blk: {
        const extractor_path = builder.path("tests/extract_doc_tests.zig");
        const extractor = builder.addExecutable(.{
            .name = "zast-extract-doc-tests",
            .root_module = module(builder, extractor_path, host_options),
        });
        const extract = builder.addRunArtifact(extractor);
        extract.addFileArg(builder.path("docs/examples.md"));
        inline for (.{
            "src/AstContext.zig",
            "src/Block.zig",
            "src/Builder.zig",
            "src/ChildNodes.zig",
            "src/Container.zig",
            "src/ControlFlow.zig",
            "src/Declaration.zig",
            "src/Diagnostics.zig",
            "src/Expression.zig",
            "src/Field.zig",
            "src/FunctionDeclaration.zig",
            "src/Identifier.zig",
            "src/Literal.zig",
            "src/Validation.zig",
            "src/errors.zig",
            "src/root.zig",
        }) |doc_path| extract.addFileArg(builder.path(doc_path));
        break :doc_tests_blk extract.captureStdOut(.{ .basename = "doc_examples_tests.zig" });
    };

    const evaluator_module = module(builder, evaluator_path, example_options);
    const generated_evaluator = module(builder, evaluator_source, options);
    const tests = addTest(builder, builder.path("tests/test_all.zig"), options, &.{
        .{ .name = "zast", .module = zast },
        .{ .name = "reflection", .module = reflection },
        .{ .name = "flatbuf_json", .module = flatbuf_json },
        .{ .name = "computational_evaluator", .module = evaluator_module },
        .{ .name = "generated_reading", .module = module(builder, reading_source, options) },
        .{ .name = "generated_smoke", .module = module(builder, smoke_source, options) },
        .{ .name = "generated_evaluator", .module = generated_evaluator },
    });
    const generated_tests = addTest(
        builder,
        builder.path("tests/test_generated_evaluator.zig"),
        options,
        &.{
            .{ .name = "zast", .module = zast },
            .{ .name = "computational_evaluator", .module = evaluator_module },
            .{ .name = "generated_evaluator", .module = generated_evaluator },
        },
    );
    const stress_tests = addTest(builder, stress_path, options, &.{
        .{ .name = "zast", .module = zast },
        .{ .name = "generated_stress", .module = module(builder, stress_source, options) },
    });
    const doc_tests = addTest(builder, doc_tests_source, options, &.{
        .{ .name = "zast", .module = zast },
    });

    inline for (.{
        .{ "declarations", "examples/declarations.zig" },
        .{ "comments", "examples/comments.zig" },
        .{ "struct", "examples/struct.zig" },
        .{ "enum", "examples/enum.zig" },
        .{ "union", "examples/union.zig" },
        .{ "function", "examples/function.zig" },
        .{ "function-types", "examples/function_types.zig" },
        .{ "blocks", "examples/blocks.zig" },
        .{ "rich-functions", "examples/rich_functions.zig" },
        .{ "calls", "examples/calls.zig" },
        .{ "initializers", "examples/initializers.zig" },
        .{ "type-composition", "examples/type_composition.zig" },
        .{ "compound-types", "examples/compound_types.zig" },
        .{ "checked-lifecycle", "examples/checked_lifecycle.zig" },
        .{ "operators", "examples/operators.zig" },
        .{ "access", "examples/access.zig" },
        .{ "control-flow", "examples/control_flow.zig" },
        .{ "generics", "examples/generics.zig" },
        .{ "identifiers-and-literals", "examples/identifiers_and_literals.zig" },
        .{ "builder", "examples/builder.zig" },
        .{ "validation", "examples/validation.zig" },
        .{ "extended-control-flow", "examples/extended_control_flow.zig" },
        .{ "switch-and-labels", "examples/switch_and_labels.zig" },
        .{ "function-modifiers", "examples/function_modifiers.zig" },
        .{ "doc-comments-and-tests", "examples/doc_comments_and_tests.zig" },
        .{ "qualifiers-and-abi", "examples/qualifiers_and_abi.zig" },
        .{ "computational-evaluator", "examples/computational_evaluator.zig" },
        .{ "json-schema", "examples/json_schema/main.zig" },
    }) |example| {
        const example_module = module(builder, builder.path(example[1]), example_options);
        const is_schema = comptime std.mem.eql(u8, example[0], "json-schema");
        if (is_schema) example_module.addImport("reflection", reflection);
        // Preserve the JSON playground's existing executable path.
        const executable = builder.addExecutable(.{
            .name = if (is_schema) "zast" else "zast-" ++ example[0],
            .root_module = example_module,
        });
        builder.installArtifact(executable);
        const run = builder.addRunArtifact(executable);
        const command = builder.step("run-" ++ example[0], "Run the " ++ example[0] ++ " example");
        command.dependOn(&run.step);
        if (is_schema) builder.step("run", "Run the JSON schema playground").dependOn(&run.step);
    }

    const bench_run = builder.addRunArtifact(bench_exe);
    bench_run.addPassthruArgs();
    const check_step = builder.step("check", "Compile the test suites without running them");
    for ([_]*Build.Step{ &tests.step, &stress_tests.step, &doc_tests.step }) |step| {
        check_step.dependOn(step);
    }
    inline for (.{
        .{ .docs, "Generate API documentation", &docs.step },
        .{
            .@"run-flatbuf-json",
            "Run the small FlatBuffers schema JSON example",
            &builder.addRunArtifact(flatbuf).step,
        },
        .{
            .@"test-docs",
            "Compile and run documentation examples from docs/examples.md and src/*.zig",
            &builder.addRunArtifact(doc_tests).step,
        },
        .{
            .@"test-generated",
            "Test the generated computational evaluator",
            &builder.addRunArtifact(generated_tests).step,
        },
        .{
            .@"test-stress",
            "Run the stress, determinism, and property test suite",
            &builder.addRunArtifact(stress_tests).step,
        },
        .{ .bench, "Run the code-generation benchmark suite", &bench_run.step },
        .{ .@"test", "Test the generator", &builder.addRunArtifact(tests).step },
    }) |command| builder.step(@tagName(command[0]), command[1]).dependOn(command[2]);
}
