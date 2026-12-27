//! Host generator extracting executable doc tests from `docs/examples.md` and `src/*.zig`.
//!
//! Invoked by `build.zig` to back `zig build test-docs` (and compile-checked by
//! `zig build check`) without placing `test` blocks inside `src/`.

const std = @import("std");
const Allocator = std.mem.Allocator;

const read_limit: std.Io.Limit = .limited(4 * 1024 * 1024);

fn trimLine(line: []const u8) []const u8 {
    return std.mem.trim(u8, line, " \t\r");
}

fn nextFence(lines: []const []const u8, start: usize, lang: []const u8) ?[2]usize {
    for (lines[start..], start..) |line, idx| {
        const trimmed = trimLine(line);
        if (trimmed.len == 0) continue;
        if (!std.mem.startsWith(u8, trimmed, "```") or !std.mem.eql(u8, trimmed[3..], lang))
            return null;
        for (lines[idx + 1 ..], idx + 1..) |close_line, close| {
            if (std.mem.eql(u8, trimLine(close_line), "```")) return .{ idx + 1, close };
        }
        return null;
    }
    return null;
}

fn emitMarkdownPairs(alloc: Allocator, out: *std.Io.Writer, markdown: []const u8) !usize {
    var line_list: std.ArrayList([]const u8) = .empty;
    defer line_list.deinit(alloc);
    var iter = std.mem.splitScalar(u8, markdown, '\n');
    while (iter.next()) |line| try line_list.append(alloc, line);
    const lines = line_list.items;

    var heading: []const u8 = "snippet";
    var pair_count: usize = 0;
    var idx: usize = 0;
    while (idx < lines.len) : (idx += 1) {
        const trimmed = trimLine(lines[idx]);
        if (std.mem.startsWith(u8, trimmed, "## ") or std.mem.startsWith(u8, trimmed, "### ")) {
            heading = std.mem.trimStart(u8, trimmed, "# ");
            continue;
        }
        if (!std.mem.eql(u8, trimmed, "**zast**")) continue;
        const src = nextFence(lines, idx + 1, "zig") orelse continue;
        var lbl = src[1] + 1;
        while (lbl < lines.len and trimLine(lines[lbl]).len == 0) lbl += 1;
        if (lbl >= lines.len or !std.mem.eql(u8, trimLine(lines[lbl]), "**Rendered Zig**"))
            continue;
        const exp = nextFence(lines, lbl + 1, "zig") orelse continue;

        pair_count += 1;
        try out.print(
            "test \"docs/examples.md #{d}: {f}\" {{\n    const Runner = struct {{\n" ++
                "        const std = std_harness;\n        const zast = zast_harness;\n" ++
                "        fn run(allocator: std.mem.Allocator, " ++
                "context: *zast.AstContext) !void {{\n",
            .{ pair_count, std.zig.fmtString(heading) },
        );
        for (lines[src[0]..src[1]]) |src_line| try out.print("            {s}\n", .{src_line});
        try out.writeAll("        }\n    };\n    try expectRendered(Runner.run, \"");
        for (lines[exp[0]..exp[1]]) |exp_line|
            try out.print("{f}\\n", .{std.zig.fmtString(exp_line)});
        try out.writeAll("\");\n}\n\n");
        idx = exp[1];
    }
    return pair_count;
}

fn emitSourceDocTests(alloc: Allocator, out: *std.Io.Writer, src: []const u8, count: *usize) !void {
    var in_fence = false;
    var block: std.ArrayList(u8) = .empty;
    defer block.deinit(alloc);
    var iter = std.mem.splitScalar(u8, src, '\n');
    while (iter.next()) |line| {
        const stripped = std.mem.trimStart(u8, line, " \t");
        if (!std.mem.startsWith(u8, stripped, "///") and !std.mem.startsWith(u8, stripped, "//!")) {
            in_fence = false;
            block.clearRetainingCapacity();
            continue;
        }
        const raw = stripped[3..];
        const body = if (raw.len != 0 and raw[0] == ' ') raw[1..] else raw;
        const trimmed = trimLine(body);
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
                count.* += 1;
                try out.print(
                    "const doc_source_test_{d} = struct {{\n{s}}};\n" ++
                        "comptime {{\n    std_harness.testing.refAllDecls(" ++
                        "doc_source_test_{d});\n}}\n\n",
                    .{ count.*, block.items, count.* },
                );
            }
            block.clearRetainingCapacity();
            continue;
        }
        try block.appendSlice(alloc, body);
        try block.append(alloc, '\n');
    }
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    var args_iter = try std.process.Args.Iterator.initAllocator(init.minimal.args, alloc);
    defer args_iter.deinit();
    _ = args_iter.next();
    const markdown_path = args_iter.next() orelse return error.InvalidArguments;

    var output: std.Io.Writer.Allocating = .init(alloc);
    defer output.deinit();
    const out = &output.writer;
    try out.writeAll(
        \\const std_harness = @import("std");
        \\const zast_harness = @import("zast");
        \\const GenerateFn = *const fn (
        \\    std_harness.mem.Allocator, *zast_harness.AstContext,
        \\) anyerror!void;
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

    const cwd = std.Io.Dir.cwd();
    const markdown = try cwd.readFileAlloc(init.io, markdown_path, alloc, read_limit);
    defer alloc.free(markdown);
    if (try emitMarkdownPairs(alloc, out, markdown) < 14) return error.MissingMarkdownExamples;

    var src_count: usize = 0;
    while (args_iter.next()) |src_path| {
        const src = try cwd.readFileAlloc(init.io, src_path, alloc, read_limit);
        defer alloc.free(src);
        try emitSourceDocTests(alloc, out, src, &src_count);
    }
    if (src_count < 3) return error.MissingSourceDocTests;
    try std.Io.File.stdout().writeStreamingAll(init.io, output.written());
}
