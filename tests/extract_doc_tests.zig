//! Host generator extracting executable doc tests from `docs/examples.md` and `src/*.zig`.
//!
//! Invoked by `build.zig` to back `zig build test-docs` (and compile-checked by
//! `zig build check`) without placing `test` blocks inside `src/`.

const std = @import("std");
const Allocator = std.mem.Allocator;

const read_limit: std.Io.Limit = .limited(4 * 1024 * 1024);

fn emitZigString(writer: *std.Io.Writer, bytes: []const u8) !void {
    try writer.print("\"{f}\"", .{std.zig.fmtString(bytes)});
}

fn nextFence(lines: []const []const u8, start: usize, lang: []const u8) ?struct {
    open: usize,
    close: usize,
} {
    var index = start;
    while (index < lines.len) : (index += 1) {
        const trimmed = std.mem.trim(u8, lines[index], " \t\r");
        if (trimmed.len == 0) continue;
        if (!std.mem.startsWith(u8, trimmed, "```")) return null;
        if (!std.mem.eql(u8, trimmed[3..], lang)) return null;
        var close = index + 1;
        while (close < lines.len) : (close += 1) {
            if (std.mem.eql(u8, std.mem.trim(u8, lines[close], " \t\r"), "```")) {
                return .{ .open = index + 1, .close = close };
            }
        }
        return null;
    }
    return null;
}

fn emitMarkdownPairs(
    allocator: Allocator,
    writer: *std.Io.Writer,
    markdown: []const u8,
) !usize {
    var line_list: std.ArrayList([]const u8) = .empty;
    defer line_list.deinit(allocator);
    var line_iter = std.mem.splitScalar(u8, markdown, '\n');
    while (line_iter.next()) |line| try line_list.append(allocator, line);
    const lines = line_list.items;

    var heading: []const u8 = "snippet";
    var pair_count: usize = 0;
    var line_index: usize = 0;
    while (line_index < lines.len) : (line_index += 1) {
        const trimmed = std.mem.trim(u8, lines[line_index], " \t\r");
        if (std.mem.startsWith(u8, trimmed, "## ")) {
            heading = trimmed[3..];
            continue;
        }
        if (std.mem.startsWith(u8, trimmed, "### ")) {
            heading = trimmed[4..];
            continue;
        }
        if (!std.mem.eql(u8, trimmed, "**zast**")) continue;

        const src_fence = nextFence(lines, line_index + 1, "zig") orelse continue;
        var label_index = src_fence.close + 1;
        while (label_index < lines.len and
            std.mem.trim(u8, lines[label_index], " \t\r").len == 0) : (label_index += 1)
        {}
        if (label_index >= lines.len or
            !std.mem.eql(u8, std.mem.trim(u8, lines[label_index], " \t\r"), "**Rendered Zig**"))
        {
            continue;
        }
        const exp_fence = nextFence(lines, label_index + 1, "zig") orelse continue;

        pair_count += 1;
        try writer.print("test \"docs/examples.md #{d}: {f}\" {{\n", .{
            pair_count,
            std.zig.fmtString(heading),
        });
        try writer.writeAll(
            "    const Runner = struct {\n" ++
                "        const std = std_harness;\n" ++
                "        const zast = zast_harness;\n" ++
                "        fn run(allocator: std.mem.Allocator, context: *zast.AstContext) !void {\n",
        );
        for (lines[src_fence.open..src_fence.close]) |src_line| {
            try writer.print("            {s}\n", .{src_line});
        }
        try writer.writeAll("        }\n    };\n    try expectRendered(Runner.run, ");

        var expected_buf: std.ArrayList(u8) = .empty;
        defer expected_buf.deinit(allocator);
        for (lines[exp_fence.open..exp_fence.close]) |exp_line| {
            try expected_buf.appendSlice(allocator, exp_line);
            try expected_buf.append(allocator, '\n');
        }
        try emitZigString(writer, expected_buf.items);
        try writer.writeAll(");\n}\n\n");
        line_index = exp_fence.close;
    }
    return pair_count;
}

fn emitSourceDocTests(
    allocator: Allocator,
    writer: *std.Io.Writer,
    source: []const u8,
    counter: *usize,
) !void {
    var in_fence = false;
    var block: std.ArrayList(u8) = .empty;
    defer block.deinit(allocator);

    var line_iter = std.mem.splitScalar(u8, source, '\n');
    while (line_iter.next()) |line| {
        const stripped = std.mem.trimStart(u8, line, " \t");
        if (!std.mem.startsWith(u8, stripped, "///") and
            !std.mem.startsWith(u8, stripped, "//!"))
        {
            in_fence = false;
            block.clearRetainingCapacity();
            continue;
        }
        var body = stripped[3..];
        if (body.len != 0 and body[0] == ' ') body = body[1..];
        const trimmed = std.mem.trim(u8, body, " \t\r");
        if (!in_fence) {
            if (std.mem.eql(u8, trimmed, "```zig")) {
                in_fence = true;
                block.clearRetainingCapacity();
            }
            continue;
        }
        if (std.mem.eql(u8, trimmed, "```")) {
            in_fence = false;
            if (std.mem.find(u8, block.items, "test \"") != null) {
                counter.* += 1;
                try writer.print("const doc_source_test_{d} = struct {{\n", .{counter.*});
                try writer.writeAll(block.items);
                try writer.print(
                    "}};\ncomptime {{\n" ++
                        "    std_harness.testing.refAllDecls(doc_source_test_{d});\n}}\n\n",
                    .{counter.*},
                );
            }
            block.clearRetainingCapacity();
            continue;
        }
        try block.appendSlice(allocator, body);
        try block.append(allocator, '\n');
    }
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    var args_iter = try std.process.Args.Iterator.initAllocator(init.minimal.args, allocator);
    defer args_iter.deinit();
    _ = args_iter.next();

    const markdown_path = args_iter.next() orelse return error.InvalidArguments;

    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const writer = &output.writer;
    try writer.writeAll(
        \\const std_harness = @import("std");
        \\const zast_harness = @import("zast");
        \\
        \\const GenerateFn = *const fn (
        \\    std_harness.mem.Allocator,
        \\    *zast_harness.AstContext,
        \\) anyerror!void;
        \\
        \\fn expectRendered(generate_fn: GenerateFn, expected: []const u8) !void {
        \\    const allocator = std_harness.testing.allocator;
        \\    var context = try zast_harness.AstContext.init(allocator);
        \\    defer context.deinit(allocator);
        \\    try generate_fn(allocator, &context);
        \\    var owned = try context.finishOwned(allocator);
        \\    defer owned.deinit(allocator);
        \\    const rendered = try owned.renderAlloc(allocator);
        \\    defer allocator.free(rendered);
        \\    try std_harness.testing.expectEqualStrings(expected, rendered);
        \\}
        \\
        \\
    );

    const markdown = try std.Io.Dir.cwd().readFileAlloc(
        init.io,
        markdown_path,
        allocator,
        read_limit,
    );
    defer allocator.free(markdown);
    const pair_count = try emitMarkdownPairs(allocator, writer, markdown);
    if (pair_count < 14) return error.MissingMarkdownExamples;

    var src_test_count: usize = 0;
    while (args_iter.next()) |source_path| {
        const source = try std.Io.Dir.cwd().readFileAlloc(
            init.io,
            source_path,
            allocator,
            read_limit,
        );
        defer allocator.free(source);
        try emitSourceDocTests(allocator, writer, source, &src_test_count);
    }
    if (src_test_count < 3) return error.MissingSourceDocTests;

    try std.Io.File.stdout().writeStreamingAll(init.io, output.written());
}
