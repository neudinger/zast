//! Build examples and docs; generate test source on the host for the selected target.
const std = @import("std");
const builtin = @import("builtin");
const manifest = @import("build.zig.zon");
const compile_fail = @import("tests/compile_fail.zig");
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

const doc_files = [_][]const u8{
    "AstContext.zig", "Block.zig",       "Builder.zig",             "ChildNodes.zig",
    "Container.zig",  "ControlFlow.zig", "Declaration.zig",         "Expression.zig",
    "Field.zig",      "FileBuilder.zig", "FunctionDeclaration.zig", "Identifier.zig",
    "Literal.zig",    "Validation.zig",  "errors.zig",              "root.zig",
};

const simple_example_slugs = [_][]const u8{
    "declarations",   "comments",                 "struct",                "enum",
    "union",          "function",                 "function-types",        "blocks",
    "rich-functions", "initializers",             "type-composition",      "calls",
    "compound-types", "checked-lifecycle",        "operators",             "access",
    "control-flow",   "generics",                 "function-modifiers",    "builder",
    "file-builder",   "identifiers-and-literals", "extended-control-flow", "switch-and-labels",
    "validation",     "doc-comments-and-tests",   "qualifiers-and-abi",
};

const ExampleOpts = struct {
    path: ?[]const u8 = null,
    exec_name: ?[]const u8 = null,
    description: ?[]const u8 = null,
    run_alias: ?[]const u8 = null,
};

const TestSteps = struct { compile: *Build.Step, run: *Build.Step };

fn module(builder: *Build, source: Build.LazyPath, options: Module.CreateOptions) *Module {
    var configuration = options;
    configuration.root_source_file = source;
    return builder.createModule(configuration);
}

fn addExample(
    builder: *Build,
    slug: []const u8,
    base_options: Module.CreateOptions,
    install_examples: *Build.Step,
    extra: ExampleOpts,
) *Module {
    const source = builder.path(extra.path orelse path_blk: {
        const stem = builder.allocator.dupe(u8, slug) catch @panic("OOM");
        std.mem.replaceScalar(u8, stem, '-', '_');
        break :path_blk builder.fmt("examples/{s}.zig", .{stem});
    });
    const example_mod = module(builder, source, base_options);
    const executable = builder.addExecutable(.{
        .name = extra.exec_name orelse builder.fmt("zast-{s}", .{slug}),
        .root_module = example_mod,
    });
    install_examples.dependOn(&builder.addInstallArtifact(executable, .{}).step);
    const run = builder.addRunArtifact(executable);
    const desc = extra.description orelse builder.fmt("Run the {s} example", .{slug});
    builder.step(builder.fmt("run-{s}", .{slug}), desc).dependOn(&run.step);
    if (extra.run_alias) |alias| {
        // Preserve the JSON playground's default executable install and `run` alias.
        builder.installArtifact(executable);
        builder.step(alias, "Run the JSON schema playground").dependOn(&run.step);
    }
    return example_mod;
}

fn hostRun(
    builder: *Build,
    slug: []const u8,
    rel_path: []const u8,
    host_options: Module.CreateOptions,
) *Build.Step.Run {
    return builder.addRunArtifact(builder.addExecutable(.{
        .name = builder.fmt("zast-{s}", .{slug}),
        .root_module = module(builder, builder.path(rel_path), host_options),
    }));
}

fn capture(run: *Build.Step.Run, basename: []const u8) Build.LazyPath {
    return run.captureStdOut(.{ .basename = basename });
}

fn addTest(
    builder: *Build,
    source: Build.LazyPath,
    base_options: Module.CreateOptions,
    extra_imports: []const struct { []const u8, *Module },
) TestSteps {
    const test_mod = module(builder, source, base_options);
    for (extra_imports) |entry| test_mod.addImport(entry[0], entry[1]);
    const compiled = builder.addTest(.{ .root_module = test_mod });
    return .{ .compile = &compiled.step, .run = &builder.addRunArtifact(compiled).step };
}

pub fn build(builder: *Build) void {
    const target = builder.standardTargetOptions(.{});
    const options: Module.CreateOptions = .{
        .root_source_file = builder.path("src/root.zig"),
        .target = target,
        .optimize = builder.standardOptimizeOption(.{}),
    };
    const zast = builder.addModule("zast", options);
    // Reflection belongs to the JSON examples, not the public library.
    const reflection_source = builder.path("examples/json_schema/reflection.zig");
    const reflection = module(builder, reflection_source, options);
    var zast_opts = options;
    zast_opts.imports = &.{.{ .name = "zast", .module = zast }};
    var json_opts = options;
    json_opts.imports = &.{ zast_opts.imports[0], .{ .name = "reflection", .module = reflection } };

    const docs = docs_blk: {
        const library = builder.addLibrary(.{ .name = "zast", .root_module = zast });
        const install = builder.addInstallDirectory(.{
            .source_dir = library.getEmittedDocs(),
            .install_dir = .prefix,
            .install_subdir = "docs",
        });
        break :docs_blk .{ .compile = &library.step, .install = &install.step };
    };

    const examples = examples_blk: {
        const install_desc = "Install all runnable example executables";
        const install_all = builder.step("install-examples", install_desc);
        for (simple_example_slugs) |slug| {
            _ = addExample(builder, slug, zast_opts, install_all, .{});
        }
        _ = addExample(builder, "json-schema", json_opts, install_all, .{
            .path = "examples/json_schema/main.zig",
            .exec_name = "zast",
            .run_alias = "run",
        });
        const eval = addExample(builder, "computational-evaluator", zast_opts, install_all, .{});
        break :examples_blk .{
            .evaluator = eval,
            .flatbuf = addExample(builder, "flatbuf-json", json_opts, install_all, .{
                .path = "examples/flatbuf_json/main.zig",
                .description = "Run the small FlatBuffers schema JSON example",
            }),
        };
    };

    // Only the generators execute on the host; tests compile their stdout for the target.
    const stress_path = builder.path("tests/test_stress.zig");
    const generators = generators_blk: {
        var host = options;
        host.target = builder.graph.host;
        const host_zast = builder.createModule(host);
        var flatbuf = host;
        flatbuf.imports = &.{
            .{ .name = "zast", .module = host_zast },
            .{ .name = "reflection", .module = module(builder, reflection_source, host) },
        };
        host.imports = &.{.{ .name = "zast", .module = host_zast }};

        const bench_exe = builder.addExecutable(.{
            .name = "zast-bench",
            .root_module = module(builder, stress_path, host),
        });
        const emit_kernel = builder.addRunArtifact(bench_exe);
        emit_kernel.addArg("--emit-kernel");
        const bench_run = builder.addRunArtifact(bench_exe);
        bench_run.addPassthruArgs();

        const extract = hostRun(builder, "extract-doc-tests", "tests/extract_doc_tests.zig", host);
        extract.addFileArg(builder.path("docs/examples.md"));
        for (doc_files) |name| extract.addFileArg(builder.path(builder.fmt("src/{s}", .{name})));
        const reading = hostRun(builder, "flatbuf-json", "examples/flatbuf_json/main.zig", flatbuf);
        const smoke = hostRun(builder, "test-smoke", "tests/generate_smoke.zig", host);
        const eval_src = "examples/computational_evaluator.zig";
        const evaluator = hostRun(builder, "computational-evaluator", eval_src, host);
        break :generators_blk .{
            .reading = capture(reading, "reading.zig"),
            .smoke = capture(smoke, "test_smoke.zig"),
            .evaluator = capture(evaluator, "computational_evaluator_generated.zig"),
            .stress = capture(emit_kernel, "stress_kernel_generated.zig"),
            .doc_tests = capture(extract, "doc_examples_tests.zig"),
            .host = [_]*Build.Step{
                &reading.step, &smoke.step, &evaluator.step, &emit_kernel.step, &extract.step,
            },
            .bench_run = &bench_run.step,
        };
    };

    const tests = tests_blk: {
        const gen_eval = module(builder, generators.evaluator, options);
        const eval_test = builder.path("tests/test_generated_evaluator.zig");
        const fail_files = builder.addWriteFiles();
        const fail_desc = "Verify compile-time rejection diagnostics";
        const fail_step = builder.step("test-compile-fail", fail_desc);
        for (compile_fail.cases) |case| {
            const source = fail_files.add(builder.fmt("{s}.zig", .{case.name}), case.source);
            const case_opts = if (case.target_query) |query| target_blk: {
                var custom = options;
                custom.target = builder.resolveTargetQuery(query);
                custom.imports = &.{.{ .name = "zast", .module = builder.createModule(custom) }};
                break :target_blk custom;
            } else zast_opts;
            const rejected = builder.addObject(.{
                .name = builder.fmt("compile-fail-{s}", .{case.name}),
                .root_module = module(builder, source, case_opts),
            });
            rejected.expect_errors = .{ .contains = case.expected };
            fail_step.dependOn(&rejected.step);
        }

        break :tests_blk .{
            .main = addTest(builder, builder.path("tests/test_all.zig"), zast_opts, &.{
                .{ "reflection", reflection },
                .{ "flatbuf_json", examples.flatbuf },
                .{ "computational_evaluator", examples.evaluator },
                .{ "generated_reading", module(builder, generators.reading, options) },
                .{ "generated_smoke", module(builder, generators.smoke, options) },
                .{ "generated_evaluator", gen_eval },
            }),
            .generated = addTest(builder, eval_test, zast_opts, &.{
                .{ "computational_evaluator", examples.evaluator },
                .{ "generated_evaluator", gen_eval },
            }),
            .stress = addTest(builder, stress_path, zast_opts, &.{
                .{ "generated_stress", module(builder, generators.stress, options) },
            }),
            .docs = addTest(builder, generators.doc_tests, zast_opts, &.{}),
            .compile_fail = fail_step,
        };
    };

    // Zig 0.17's test runner needs a hosted OS; freestanding checks library, compile-fail, & host.
    const check_steps: []const *Build.Step = if (target.result.os.tag == .freestanding)
        &.{
            docs.compile,       tests.compile_fail, generators.host[0], generators.host[1],
            generators.host[2], generators.host[3], generators.host[4],
        }
    else
        &.{
            docs.compile,         tests.main.compile, tests.generated.compile,
            tests.stress.compile, tests.docs.compile, tests.compile_fail,
        };

    inline for (.{
        .{
            .tag = .check,
            .description = "Compile the test suites without running them",
            .prerequisites = check_steps,
        },
        .{
            .tag = .docs,
            .description = "Generate API documentation",
            .prerequisites = [_]*Build.Step{docs.install},
        },
        .{
            .tag = .@"test-docs",
            .description = "Run extracted docs/examples.md and src/*.zig doc tests",
            .prerequisites = [_]*Build.Step{tests.docs.run},
        },
        .{
            .tag = .@"test-generated",
            .description = "Test the generated computational evaluator",
            .prerequisites = [_]*Build.Step{tests.generated.run},
        },
        .{
            .tag = .@"test-stress",
            .description = "Run the stress, determinism, and property test suite",
            .prerequisites = [_]*Build.Step{tests.stress.run},
        },
        .{
            .tag = .bench,
            .description = "Run the code-generation benchmark suite",
            .prerequisites = [_]*Build.Step{generators.bench_run},
        },
        .{
            .tag = .@"test",
            .description = "Test the generator",
            .prerequisites = [_]*Build.Step{ tests.main.run, tests.compile_fail },
        },
    }) |command| {
        const command_step = builder.step(@tagName(command.tag), command.description);
        for (command.prerequisites) |prerequisite| command_step.dependOn(prerequisite);
    }
}
