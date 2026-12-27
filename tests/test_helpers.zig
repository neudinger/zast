//! Self-tests for the parser-differential oracle in `helpers.zig` and `ast_compare.zig`.
//!
//! Covers `parseActual`, `expectFormattedSource`, canonical equivalence and mismatch
//! detection, unsupported/cyclic/invalid-node rejection, constructed-AST parity,
//! `writeCanonicalAst`, >4 KiB fallback, and allocation-failure cleanup.
//! Syntax, structure, and formatting only; generated snippets are not type-checked.
//! Run `zig build test` from `zast`.

const std = @import("std");
const zast = @import("zast");
const dsl = @import("dsl.zig");
const helpers = @import("helpers.zig");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;

fn findNodeTag(tree: *const Ast, tag: Ast.Node.Tag) usize {
    return std.mem.findScalar(Ast.Node.Tag, tree.nodes.items(.tag), tag).?;
}

fn expectCompareErr(alloc: Allocator, exp: []const u8, act: []const u8, err: anyerror) !void {
    try testing.expectError(err, helpers.compareNormalizedSource(alloc, exp, act));
}

fn expectVerifyErr(alloc: Allocator, tree: *const Ast, err: anyerror) !void {
    try testing.expectError(err, helpers.verifyConstructedAst(alloc, tree));
}

test "parseActual accepts valid Zig and rejects malformed syntax" {
    const alloc = testing.allocator;
    for ([_][]const u8{
        "",
        "pub const answer = 42;\n",
        \\pub fn eval(comptime Field: type, cur: *const [9]Field, out: *[9]Field) void {
        \\    out[0] = Field.sub(cur[0], Field.mul(cur[1], cur[1]));
        \\    inline for (0..8) |bit_index| out[bit_index + 1] = cur[bit_index + 1];
        \\}
        ,
    }) |src| {
        errdefer std.debug.print("valid parseActual case: {s}\n", .{src});
        var parsed = try helpers.parseActual(alloc, src);
        defer parsed.deinit(alloc);
        try testing.expectEqual(@as(usize, 0), parsed.tree.errors.len);
        try testing.expectEqual(@as(u8, 0), parsed.source[parsed.source.len]);
    }
    for ([_][]const u8{
        "pub const missing_semi = 42",
        "pub const empty_init = ;",
        "pub fn unclosed(value: u32) void { return value;",
        "pub const chained = alpha == beta == gamma;",
        "pub const unterminated = \"abc;",
        "pub const embedded_nul = 1;\x00",
        "pub const stray = @@@;",
    }) |bad_src| {
        errdefer std.debug.print("invalid parseActual case: {s}\n", .{bad_src});
        try testing.expectError(error.ParseFailed, helpers.parseActual(alloc, bad_src));
    }
}

test "expectFormattedSource handles renderer canonicalizations and error classification" {
    const alloc = testing.allocator;
    for ([_]struct { [:0]const u8, []const u8 }{
        .{ "pub const value=42;", "pub const value = 42;\n" },
        .{ "pub const @\"quoted\" = 1;", "pub const quoted = 1;\n" },
        .{
            "pub const cast = @constCast(@ptrCast(ptr));",
            "pub const cast = @ptrCast(@constCast(ptr));\n",
        },
    }) |case| try helpers.expectFormattedSource(alloc, case[0], case[1]);

    for ([_]struct { [:0]const u8, []const u8, anyerror }{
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
    }) |case| {
        try testing.expectError(case[2], helpers.expectFormattedSource(alloc, case[0], case[1]));
    }
}

test "normalized AST ignores formatting, comments, commas, and pointer qualifier order" {
    const alloc = testing.allocator;
    for ([_][2][]const u8{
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
    }) |pair| try helpers.compareNormalizedSource(alloc, pair[0], pair[1]);
}

test "normalized AST detects precedence, grouping, ordering, modifier, and capture diffs" {
    const alloc = testing.allocator;
    for ([_][2][]const u8{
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
    }) |pair| {
        errdefer std.debug.print("mismatch case: {s} vs {s}\n", .{ pair[0], pair[1] });
        try expectCompareErr(alloc, pair[0], pair[1], error.AstMismatch);
    }
}

test "expectConstructedAst validates parity and normalizes inline vs out-of-line layouts" {
    const alloc = testing.allocator;
    const shift_decl: zast.Declaration = .{
        .value = dsl.bin(.shl, dsl.one, zast.Expression.int(3)),
    };
    try helpers.expectRenderedNamed(shift_decl, "mask", .public, "pub const mask = 1 << 3;");

    // Manual out-of-line `.fn_proto_multi` and `.block_semicolon` match parsed inline tags.
    var ctx = try zast.AstContext.init(alloc);
    defer ctx.deinit(alloc);
    const out = ctx.emitter(alloc);
    const fn_tok = try out.token(.keyword_fn, null);
    for ([_]struct { std.zig.Token.Tag, ?[]const u8 }{
        .{ .identifier, "identity" }, .{ .l_paren, null },
        .{ .identifier, "value" },    .{ .colon, null },
    }) |spec| _ = try out.token(spec[0], spec[1]);
    const param_ty = try ctx.emitChild(alloc, .node, dsl.u32_ty);
    try out.syntax(.r_paren);
    const ret_ty = try ctx.emitChild(alloc, .node, dsl.u32_ty);
    const p_beg = @backingInt(try out.addExtra(&.{@backingInt(param_ty)}));
    const proto = try out.addNode(.fn_proto_multi, fn_tok, .{
        .extra_and_opt_node = .{ try out.addExtra(&.{ p_beg, p_beg + 1 }), ret_ty.toOptional() },
    });
    const lbrace = try out.token(.l_brace, null);
    const ret_tok = try out.token(.keyword_return, null);
    const ret_val = try ctx.emitChild(alloc, .node, zast.Expression.ident("value"));
    const ret_node = try out.addNode(.@"return", ret_tok, .{ .opt_node = ret_val.toOptional() });
    try out.syntaxList(&.{ .semicolon, .r_brace });
    const s_beg = @backingInt(try out.addExtra(&.{@backingInt(ret_node)}));
    const body = try out.addNode(.block_semicolon, lbrace, .{
        .extra_range = .{ .start = @fromBackingInt(s_beg), .end = @fromBackingInt(s_beg + 1) },
    });
    const fn_node = try out.addNode(.fn_decl, fn_tok, .{ .node_and_node = .{ proto, body } });
    try out.addDeclaration(fn_node);

    var owned = try ctx.finishOwned(alloc);
    defer owned.deinit(alloc);
    const want = "fn identity(value: u32) u32 { return value; }";
    try helpers.expectConstructedAst(alloc, &owned.tree, want);
}

test "verifyConstructedAst catches corrupted tokens, starts, child links, and block tags" {
    const alloc = testing.allocator;
    for ([_]struct { []const u8, []const u8, anyerror }{
        .{ "alpha + beta", "broken", error.TokenTagMismatch },
        .{ " padded", "value", error.TokenStartMismatch },
    }) |case| {
        const decl: zast.Declaration = .{ .value = .{ .identifier = case[0] } };
        var owned = try helpers.emitUncheckedOwned(alloc, decl, case[1], .public);
        defer owned.deinit(alloc);
        try expectVerifyErr(alloc, &owned.tree, case[2]);
    }

    var parsed_shift = try helpers.parseActual(alloc, "pub const shifted = alpha << beta;");
    defer parsed_shift.deinit(alloc);
    const shl_idx = findNodeTag(&parsed_shift.tree, .shl);
    const lhs, const rhs = parsed_shift.tree.nodes.items(.data)[shl_idx].node_and_node;
    parsed_shift.tree.nodes.items(.data)[shl_idx] = .{ .node_and_node = .{ rhs, lhs } };
    try expectVerifyErr(alloc, &parsed_shift.tree, error.AstMismatch);

    var parsed_blk = try helpers.parseActual(alloc, "pub fn wrongBlock() u32 { return 1; }");
    defer parsed_blk.deinit(alloc);
    const blk_idx = findNodeTag(&parsed_blk.tree, .block_two_semicolon);
    parsed_blk.tree.nodes.items(.tag)[blk_idx] = .block_two;
    try expectVerifyErr(alloc, &parsed_blk.tree, error.AstMismatch);
}

test "compareNormalizedAst rejects unsupported constructs, invalid indices, and cycles" {
    const alloc = testing.allocator;
    for ([_][]const u8{
        "pub fn run() void { asm (\"nop\"); }",
        "pub const Frame = anyframe->u32;",
        "pub const Bits = *align(4:0:8) u8;",
    }) |src| try expectCompareErr(alloc, src, src, error.UnsupportedNodeTag);
    var zon_tree = try Ast.parse(alloc, ".{ .name = .zast }", .{ .mode = .zon });
    defer zon_tree.deinit(alloc);
    const zon_res = helpers.compareNormalizedAst(alloc, &zon_tree, &zon_tree);
    try testing.expectError(error.UnsupportedNodeTag, zon_res);

    var parsed = try helpers.parseActual(alloc, "pub const loop = (1);");
    defer parsed.deinit(alloc);
    const grp_idx = findNodeTag(&parsed.tree, .grouped_expression);
    const rparen = parsed.tree.nodes.items(.data)[grp_idx].node_and_token[1];
    for ([_]struct { u32, anyerror }{
        .{ @intCast(grp_idx), error.DepthLimitExceeded },
        .{ 9999, error.AstMismatch },
    }) |case| {
        parsed.tree.nodes.items(.data)[grp_idx] = .{
            .node_and_token = .{ @fromBackingInt(case[0]), rparen },
        };
        const res = helpers.compareNormalizedAst(alloc, &parsed.tree, &parsed.tree);
        try testing.expectError(case[1], res);
    }
}

fn wideSumSource(comptime tail: []const u8) []const u8 {
    return comptime wide_sum_blk: {
        var result: []const u8 = "pub const wide = ";
        for (0..180) |_| result = result ++ "alpha + ";
        break :wide_sum_blk result ++ tail ++ ";";
    };
}

test "helpers doc example renders, verifies, dumps AST, and handles oversized trees" {
    const alloc = testing.allocator;
    const answer: zast.Declaration = .{ .value = zast.Expression.int(42) };
    const rendered = try helpers.renderNamedDescription(alloc, answer, "answer", .public);
    defer alloc.free(rendered);
    try helpers.expectFormattedSource(alloc, "pub const answer=42;", rendered);
    try helpers.expectAstGenClean(alloc, "pub const answer = 42;\n");

    var parsed = try helpers.parseActual(alloc, rendered);
    defer parsed.deinit(alloc);
    var canonical: std.Io.Writer.Allocating = .init(alloc);
    defer canonical.deinit();
    try helpers.writeCanonicalAst(&parsed.tree, &canonical.writer);
    try testing.expect(std.mem.find(u8, canonical.written(), "(number_literal \"42\")") != null);

    const large = wideSumSource("beta");
    try helpers.compareNormalizedSource(alloc, large, large);
    try expectCompareErr(alloc, large, wideSumSource("gamma"), error.AstMismatch);
}

fn oracleAllocationScenario(alloc: Allocator) !void {
    var parsed = try helpers.parseActual(alloc, "pub const expr = alpha - (beta - gamma);\n");
    parsed.deinit(alloc);
    if (helpers.parseActual(alloc, "pub const broken = ;")) |unexpected| {
        var owned = unexpected;
        owned.deinit(alloc);
        return error.TestExpectedError;
    } else |err| if (err != error.ParseFailed) return err;

    helpers.compareNormalizedSource(
        alloc,
        "pub const expr = alpha - (beta - gamma);",
        "pub const expr = (alpha - beta) - gamma;",
    ) catch |err| if (err != error.AstMismatch) return err;
    const wide = wideSumSource("beta");
    try helpers.compareNormalizedSource(alloc, wide, wide);

    const decl: zast.Declaration = .{ .value = zast.Expression.int(42) };
    var owned = try helpers.emitUncheckedOwned(alloc, decl, "answer", .public);
    defer owned.deinit(alloc);
    try helpers.expectConstructedAst(alloc, &owned.tree, "pub const @\"answer\" = 42;");
}

test "oracle helpers clean up temporary parser and renderer buffers on every allocation failure" {
    try helpers.checkAllocationFailures(oracleAllocationScenario, .{});
}
