//! Self-tests for the parser-differential oracle in `helpers.zig` and `ast_compare.zig`.
//!
//! Covers `parseActual`, `expectFormattedSource`, canonical equivalence and mismatch
//! detection, unsupported/cyclic/invalid-node rejection, constructed-AST parity,
//! `writeCanonicalAst`, >4 KiB fallback, and allocation-failure cleanup.
//! Syntax, structure, and formatting only; generated snippets are not type-checked.
//! Run `zig build test` from `zast`.

const std = @import("std");
const zast = @import("zast");
const helpers = @import("helpers.zig");
const Ast = std.zig.Ast;

fn emitDeclarationTree(
    allocator: std.mem.Allocator,
    declaration: zast.Declaration,
    name: []const u8,
) !helpers.ParsedAst {
    var context: zast.AstContext = .{};
    defer context.deinit(allocator);
    _ = try context.addNode(allocator, .root, 0, undefined);
    try context.emitDecl(allocator, declaration, name, .public);
    const tree = try context.finish(allocator);
    return .{ .tree = tree, .source = tree.source };
}

test "parseActual accepts valid Zig and rejects malformed syntax" {
    const allocator = std.testing.allocator;
    const valid_sources = [_][]const u8{
        "",
        "pub const answer = 42;\n",
        \\pub fn eval(comptime Field: type, cur: *const [9]Field, out: *[9]Field) void {
        \\    out[0] = Field.sub(cur[0], Field.mul(cur[1], cur[1]));
        \\    inline for (0..8) |bit_index| out[bit_index + 1] = cur[bit_index + 1];
        \\}
        ,
    };
    for (valid_sources) |source| {
        var parsed = try helpers.parseActual(allocator, source);
        defer parsed.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 0), parsed.tree.errors.len);
        try std.testing.expectEqual(@as(u8, 0), parsed.source[parsed.source.len]);
    }

    const invalid_sources = [_][]const u8{
        "pub const missing_semi = 42",
        "pub const empty_init = ;",
        "pub fn unclosed(value: u32) void { return value;",
        "pub const chained = alpha == beta == gamma;",
        "pub const unterminated = \"abc;",
        "pub const embedded_nul = 1;\x00",
        "pub const stray = @@@;",
    };
    for (invalid_sources) |invalid_source| {
        try std.testing.expectError(
            error.ParseFailed,
            helpers.parseActual(allocator, invalid_source),
        );
    }
}

test "expectFormattedSource handles renderer canonicalizations and error classification" {
    const allocator = std.testing.allocator;
    const passing = [_]struct { [:0]const u8, []const u8 }{
        .{ "pub const value=42;", "pub const value = 42;\n" },
        .{ "pub const @\"quoted\" = 1;", "pub const quoted = 1;\n" },
        .{
            "pub const cast = @constCast(@ptrCast(ptr));",
            "pub const cast = @ptrCast(@constCast(ptr));\n",
        },
    };
    for (passing) |case| try helpers.expectFormattedSource(allocator, case[0], case[1]);

    const failing = [_]struct { [:0]const u8, []const u8, anyerror }{
        .{ "pub const value = ;", "pub const value = 1;\n", error.ExpectedParseFailed },
        .{
            "pub inline fn func() callconv(.@\"inline\") void {}",
            "pub inline fn func() void {}\n",
            error.ExpectedParseFailed,
        },
        .{ "pub const value = 1;", "pub const value = ;", error.ParseFailed },
        .{
            "pub const expr = alpha - (beta - gamma);",
            "pub const expr = (alpha - beta) - gamma;\n",
            error.AstMismatch,
        },
    };
    for (failing) |case| {
        try std.testing.expectError(
            case[2],
            helpers.expectFormattedSource(allocator, case[0], case[1]),
        );
    }
}

test "normalized AST ignores formatting, comments, commas, and pointer qualifier order" {
    const allocator = std.testing.allocator;
    const equivalent_pairs = [_][2][]const u8{
        .{ "", "// comment only\n" },
        .{ "pub const sum=alpha+beta;", "pub const sum =\n    // sum\n    alpha + beta;\n" },
        .{
            "pub const Box = struct { first: u32, second: u32 }; " ++
                "pub const Err = error{ Alpha, Beta }; " ++
                "pub const Calls = .{ func(arg), @as(u32, val), .{ 1, 2 }, .{ .first = 1 } };",
            "pub const Box = struct {\n    first: u32,\n    second: u32,\n}; " ++
                "pub const Err = error{\n    /// doc\n    Alpha,\n    Beta,\n}; " ++
                "pub const Calls = .{\n    func(arg,),\n    @as(u32, val,),\n" ++
                "    .{ 1, 2, },\n    .{ .first = 1, },\n};",
        },
        .{
            "pub const Pointer = *const align(4) volatile u8;",
            "pub const Pointer = *volatile align(4) const u8;",
        },
        .{
            "pub fn run(left: []u8, right: []u8, code: u8) u8 { " ++
                "for (left, right) |item, *slot| { _ = item; _ = slot; } " ++
                "return switch (code) { 0 => 1, else => 2 }; }",
            "pub fn run(left: []u8, right: []u8, code: u8) u8 { " ++
                "for (left, right,) |item, *slot,| { _ = item; _ = slot; } " ++
                "return switch (code) { 0 => 1, else => 2, }; }",
        },
        .{
            "pub fn generic(comptime Field: type, noalias inp: anytype) callconv(.c) !Field " ++
                "{ return inp; }",
            \\pub fn generic(
            \\    /// doc
            \\    comptime Field: type,
            \\    noalias inp: anytype,
            \\) callconv(.c) !Field {
            \\    return inp;
            \\}
            ,
        },
    };
    for (equivalent_pairs) |pair| {
        try helpers.compareNormalizedSource(allocator, pair[0], pair[1]);
    }
}

test "normalized AST detects precedence, grouping, ordering, modifier, and capture diffs" {
    const allocator = std.testing.allocator;
    const mismatch_pairs = [_][2][]const u8{
        .{ "pub const val = one - (two - tre);", "pub const val = (one - two) - tre;" },
        .{ "pub const val = one * (two + tre);", "pub const val = one * two + tre;" },
        .{ "pub const val = (one + two) << bit;", "pub const val = one + (two << bit);" },
        .{ "pub const val = one and (two or tre);", "pub const val = (one and two) or tre;" },
        .{ "pub const val = -arr[idx];", "pub const val = (-arr)[idx];" },
        .{ "pub const val = one + two;", "pub const val = (one + two);" },
        .{ "pub const val = one + two;", "pub const val = two + one;" },
        .{ "pub const Err = error{ One, Two };", "pub const Err = error{ Two, One };" },
        .{ "pub const val = .{ .alpha = 1 };", "pub const val = .{ .beta = 1 };" },
        .{ "pub const val = one + two;", "pub const val = one +% two;" },
        .{ "pub const val = ptr.*;", "pub const val = ptr.?;" },
        .{ "pub const val = slc[beg..];", "pub const val = slc[beg..end :0];" },
        .{ "pub const Ptr = *const u8;", "pub const Ptr = *const const u8;" },
        .{
            "pub fn run(opt: ?u8) void { if (opt) |val| _ = val; }",
            "pub fn run(opt: ?u8) void { if (opt) |*val| _ = val; }",
        },
        .{
            "pub fn run(items: []u8) void { for (items) |item| _ = item; }",
            "pub fn run(items: []u8) void { inline for (items) |item| _ = item; }",
        },
        .{
            "pub fn run(cond: bool) void { while (cond) {} }",
            "pub fn run(cond: bool) void { while (cond) : (step()) {} }",
        },
        .{
            "pub fn run(code: u8) u8 { return switch (code) { 0 => 1, else => 2 }; }",
            "pub fn run(code: u8) u8 { return switch (code) { inline 0 => 1, else => 2 }; }",
        },
        .{
            "pub fn run() u8 { return one_blk: { break :one_blk 1; }; }",
            "pub fn run() u8 { return two_blk: { break :two_blk 1; }; }",
        },
        .{
            "pub fn run(res: anyerror!u8) u8 { return res catch 0; }",
            "pub fn run(res: anyerror!u8) u8 { return res catch |err| handle(err); }",
        },
        .{ "pub fn run() void { defer clean(); }", "pub fn run() void { errdefer clean(); }" },
        .{ "pub fn run(val: anytype) void { _ = val; }", "pub fn run(val: u32) void { _ = val; }" },
        .{ "pub fn run() !u32 { return 1; }", "pub fn run() anyerror!u32 { return 1; }" },
        .{ "pub const Rec = struct { val: u8 };", "pub const Rec = packed struct { val: u8 };" },
    };
    for (mismatch_pairs) |pair| {
        try std.testing.expectError(
            error.AstMismatch,
            helpers.compareNormalizedSource(allocator, pair[0], pair[1]),
        );
    }
}

test "expectConstructedAst validates parity and normalizes inline vs out-of-line layouts" {
    const allocator = std.testing.allocator;
    const left_expr: zast.Expression = .{ .integer_literal = "1" };
    const right_expr: zast.Expression = .{ .integer_literal = "3" };
    var shift_tree = try emitDeclarationTree(
        allocator,
        .{ .value = .{ .binary = .{ .operator = .shl, .left = &left_expr, .right = &right_expr } } },
        "mask",
    );
    defer shift_tree.deinit(allocator);
    try helpers.expectConstructedAst(allocator, &shift_tree.tree, "pub const mask = 1 << 3;");

    // Manual out-of-line `.fn_proto_multi` and `.block_semicolon` match parsed inline tags.
    var context: zast.AstContext = .{};
    defer context.deinit(allocator);
    _ = try context.addNode(allocator, .root, 0, undefined);

    const fn_token = try context.token(allocator, .keyword_fn, null);
    for ([_]struct { std.zig.Token.Tag, ?[]const u8 }{
        .{ .identifier, "identity" }, .{ .l_paren, null },
        .{ .identifier, "value" },    .{ .colon, null },
    }) |token_spec| _ = try context.token(allocator, token_spec[0], token_spec[1]);
    const param_type = try context.identifierExpression(allocator, "u32");
    _ = try context.token(allocator, .r_paren, null);
    const return_type = try context.identifierExpression(allocator, "u32");
    const param_start = @backingInt(try context.addExtra(allocator, &.{@backingInt(param_type)}));
    const proto = try context.addNode(allocator, .fn_proto_multi, fn_token, .{
        .extra_and_opt_node = .{
            try context.addExtra(allocator, &.{ param_start, param_start + 1 }),
            return_type.toOptional(),
        },
    });
    const lbrace = try context.token(allocator, .l_brace, null);
    const return_token = try context.token(allocator, .keyword_return, null);
    const return_node = try context.addNode(allocator, .@"return", return_token, .{
        .opt_node = (try context.identifierExpression(allocator, "value")).toOptional(),
    });
    _ = try context.token(allocator, .semicolon, null);
    _ = try context.token(allocator, .r_brace, null);
    const stmt_start = @backingInt(try context.addExtra(allocator, &.{@backingInt(return_node)}));
    const body = try context.addNode(allocator, .block_semicolon, lbrace, .{
        .extra_range = .{
            .start = @fromBackingInt(stmt_start),
            .end = @fromBackingInt(stmt_start + 1),
        },
    });
    const fn_decl = try context.addNode(allocator, .fn_decl, fn_token, .{
        .node_and_node = .{ proto, body },
    });
    try context.declarations.append(allocator, @backingInt(fn_decl));

    const tree = try context.finish(allocator);
    var finished: helpers.ParsedAst = .{ .tree = tree, .source = tree.source };
    defer finished.deinit(allocator);
    try helpers.expectConstructedAst(
        allocator,
        &finished.tree,
        "fn identity(value: u32) u32 { return value; }",
    );
}

test "verifyConstructedAst catches corrupted tokens, starts, child links, and block tags" {
    const allocator = std.testing.allocator;
    const token_cases = [_]struct { []const u8, []const u8, anyerror }{
        .{ "alpha + beta", "broken", error.TokenTagMismatch },
        .{ " padded", "value", error.TokenStartMismatch },
    };
    for (token_cases) |case| {
        var finished = try emitDeclarationTree(
            allocator,
            .{ .value = .{ .identifier = case[0] } },
            case[1],
        );
        defer finished.deinit(allocator);
        try std.testing.expectError(
            case[2],
            helpers.verifyConstructedAst(allocator, &finished.tree),
        );
    }

    var parsed_shift = try helpers.parseActual(allocator, "pub const shifted = alpha << beta;");
    defer parsed_shift.deinit(allocator);
    const shl_index = std.mem.findScalar(Ast.Node.Tag, parsed_shift.tree.nodes.items(.tag), .shl).?;
    const left_node, const right_node =
        parsed_shift.tree.nodes.items(.data)[shl_index].node_and_node;
    parsed_shift.tree.nodes.items(.data)[shl_index] = .{
        .node_and_node = .{ right_node, left_node },
    };
    try std.testing.expectError(
        error.AstMismatch,
        helpers.verifyConstructedAst(allocator, &parsed_shift.tree),
    );

    var parsed_block = try helpers.parseActual(allocator, "pub fn wrongBlock() u32 { return 1; }");
    defer parsed_block.deinit(allocator);
    const block_index = std.mem.findScalar(
        Ast.Node.Tag,
        parsed_block.tree.nodes.items(.tag),
        .block_two_semicolon,
    ).?;
    parsed_block.tree.nodes.items(.tag)[block_index] = .block_two;
    try std.testing.expectError(
        error.AstMismatch,
        helpers.verifyConstructedAst(allocator, &parsed_block.tree),
    );
}

test "compareNormalizedAst rejects unsupported constructs, invalid indices, and cycles" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{
        "pub fn run() void { asm (\"nop\"); }",
        "pub const Frame = anyframe->u32;",
        "pub const Bits = *align(4:0:8) u8;",
    }) |source| {
        try std.testing.expectError(
            error.UnsupportedNodeTag,
            helpers.compareNormalizedSource(allocator, source, source),
        );
    }
    var zon_tree = try Ast.parse(allocator, ".{ .name = .zast }", .{ .mode = .zon });
    defer zon_tree.deinit(allocator);
    try std.testing.expectError(
        error.UnsupportedNodeTag,
        helpers.compareNormalizedAst(allocator, &zon_tree, &zon_tree),
    );

    var parsed = try helpers.parseActual(allocator, "pub const loop = (1);");
    defer parsed.deinit(allocator);
    const group_index = std.mem.findScalar(
        Ast.Node.Tag,
        parsed.tree.nodes.items(.tag),
        .grouped_expression,
    ).?;
    const rparen = parsed.tree.nodes.items(.data)[group_index].node_and_token[1];

    parsed.tree.nodes.items(.data)[group_index] = .{
        .node_and_token = .{ @fromBackingInt(@as(u32, @intCast(group_index))), rparen },
    };
    try std.testing.expectError(
        error.DepthLimitExceeded,
        helpers.compareNormalizedAst(allocator, &parsed.tree, &parsed.tree),
    );

    parsed.tree.nodes.items(.data)[group_index] = .{
        .node_and_token = .{ @fromBackingInt(@as(u32, 9999)), rparen },
    };
    try std.testing.expectError(
        error.AstMismatch,
        helpers.compareNormalizedAst(allocator, &parsed.tree, &parsed.tree),
    );
}

fn wideSumSource(comptime tail: []const u8) []const u8 {
    return comptime wide_sum_blk: {
        var result: []const u8 = "pub const wide = ";
        for (0..180) |_| result = result ++ "alpha + ";
        break :wide_sum_blk result ++ tail ++ ";";
    };
}

test "helpers doc example renders, verifies, dumps AST, and handles oversized trees" {
    const allocator = std.testing.allocator;
    const answer: zast.Declaration = .{ .value = .{ .integer_literal = "42" } };
    const rendered = try helpers.renderNamedDescription(allocator, answer, "answer", .public);
    defer allocator.free(rendered);
    try helpers.expectFormattedSource(allocator, "pub const answer=42;", rendered);

    var parsed = try helpers.parseActual(allocator, rendered);
    defer parsed.deinit(allocator);
    var canonical: std.Io.Writer.Allocating = .init(allocator);
    defer canonical.deinit();
    try helpers.writeCanonicalAst(&parsed.tree, &canonical.writer);
    try std.testing.expect(
        std.mem.find(u8, canonical.written(), "(number_literal \"42\")") != null,
    );

    const large_expected = wideSumSource("beta");
    try helpers.compareNormalizedSource(allocator, large_expected, large_expected);
    try std.testing.expectError(
        error.AstMismatch,
        helpers.compareNormalizedSource(allocator, large_expected, wideSumSource("gamma")),
    );
}

fn oracleAllocationScenario(backing_allocator: std.mem.Allocator) !void {
    // Disable in-place resize so every allocation site can fail deterministically.
    var failing = std.testing.FailingAllocator.init(backing_allocator, .{ .resize_fail_index = 0 });
    const allocator = failing.allocator();

    var parsed = try helpers.parseActual(allocator, "pub const expr = alpha - (beta - gamma);\n");
    parsed.deinit(allocator);
    if (helpers.parseActual(allocator, "pub const broken = ;")) |unexpected| {
        var owned = unexpected;
        owned.deinit(allocator);
        return error.TestExpectedError;
    } else |failure| if (failure != error.ParseFailed) return failure;

    helpers.compareNormalizedSource(
        allocator,
        "pub const expr = alpha - (beta - gamma);",
        "pub const expr = (alpha - beta) - gamma;",
    ) catch |failure| if (failure != error.AstMismatch) return failure;
    const wide = wideSumSource("beta");
    try helpers.compareNormalizedSource(allocator, wide, wide);

    var finished = try emitDeclarationTree(
        allocator,
        .{ .value = .{ .integer_literal = "42" } },
        "answer",
    );
    defer finished.deinit(allocator);
    try helpers.verifyConstructedAst(allocator, &finished.tree);
    const rendered = try finished.tree.renderAlloc(allocator);
    defer allocator.free(rendered);
    try helpers.expectFormattedSource(allocator, "pub const @\"answer\" = 42;", rendered);
}

test "oracle helpers clean up temporary parser and renderer buffers on every allocation failure" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        oracleAllocationScenario,
        .{},
    );
}
