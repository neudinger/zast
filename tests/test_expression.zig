//! Consolidated expression tests covering types, literals, calls, initializers,
//! postfix access, binary/unary operators, precedence, `TypeExpr` slots, compiled
//! runtime smoke checks, and deterministic allocation-failure cleanup.
//!
//! ## Coverage
//!
//! - Optional, array, pointer/slice (all qualifier combinations + `addrspace`),
//!   error-set, and error-union syntax, AST links, and `extra_data` layouts.
//! - Multiline string literals, `error.Name` values, `unreachable`, and
//!   validation / raw-emission rejection of malformed lines and identifiers.
//! - Ordinary and builtin calls across inline and out-of-line AST boundaries.
//! - Enum literals and unified named/positional initializers across all inline
//!   and trailing-comma forms compared directly against `std.zig.Ast.parse`.
//! - Postfix indexing, slicing (including nested bounds and dot-leading upper
//!   bounds), dereference, optional unwrap, and lvalue assignments.
//! - Comptime-exhaustive binary (28) and unary (6) operator tables, precedence
//!   monotonicity, 64-bit `@sizeOf(Expression) == 40`, and all four `TypeExpr`
//!   annotation paths.
//! - Compiled `generated_smoke` runtime semantics and allocation-failure cleanup.
//!
//! ## Running
//!
//! Run `zig build test` from `zast` via `test_all.zig`. Syntax tests isolate
//! grammar and grouping with intentionally unresolved identifiers; `generated_smoke`
//! verifies compiled runtime semantics separately.

const std = @import("std");
const zast = @import("zast");
const generated_smoke = @import("generated_smoke");
const dsl = @import("dsl.zig");
const helpers = @import("helpers.zig");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const Token = std.zig.Token;
const AstContext = zast.AstContext;
const OwnedAst = AstContext.OwnedAst;
const Block = zast.Block;
const Decl = zast.Declaration;
const Expr = zast.Expression;
const BinaryOperator = Expr.BinaryOperator;
const UnaryOperator = Expr.UnaryOperator;

const bin = dsl.bin;
const unr = dsl.unr;
const field = dsl.field;
const index = dsl.index;
const slice = dsl.slice;
const deref = dsl.deref;
const unwrap = dsl.unwrap;
const grouped = dsl.grouped;
const optType = dsl.optType;
const singlePtr = dsl.singlePtr;
const arrType = dsl.arrType;
const errUnion = dsl.errUnion;
const callExpr = dsl.callExpr;

const lhs = dsl.ident("lhs");
const mid = dsl.ident("mid");
const rhs = dsl.ident("rhs");
const end_id = dsl.ident("end");
const val = dsl.ident("val");
const base_id = dsl.ident("items");
const idx_id = dsl.ident("index");
const beg_id = dsl.ident("start");
const sent_id = dsl.ident("sentinel");
const ptr_id = dsl.ident("ptr");
const maybe_id = dsl.ident("maybe");
const left_id = dsl.ident("left");
const right_id = dsl.ident("right");
const val_id = dsl.ident("value");
const data_id = dsl.ident("data");
const zero = dsl.zero;
const one = dsl.one;
const two = dsl.two;
const four = dsl.four;
const eight = dsl.eight;
const u8_ty = dsl.u8_ty;
const u32_ty = dsl.u32_ty;
const optional_u32 = optType(u32_ty);
const const_bytes = dsl.sliceType(u8_ty, true, null);
const try_get_type = unr(.@"try", callExpr(dsl.ident("getType"), &.{}));
const trace_cell = index(index(dsl.ident("trace"), dsl.ident("row")), dsl.ident("col"));

const binary_cases = [_]struct {
    BinaryOperator,
    []const u8,
    Token.Tag,
    Ast.Node.Tag,
    Expr.Precedence,
}{
    .{ .bool_or, "or", .keyword_or, .bool_or, .bool_or },
    .{ .bool_and, "and", .keyword_and, .bool_and, .bool_and },
    .{ .equal_equal, "==", .equal_equal, .equal_equal, .comparison },
    .{ .bang_equal, "!=", .bang_equal, .bang_equal, .comparison },
    .{ .less_than, "<", .angle_bracket_left, .less_than, .comparison },
    .{ .less_or_equal, "<=", .angle_bracket_left_equal, .less_or_equal, .comparison },
    .{ .greater_than, ">", .angle_bracket_right, .greater_than, .comparison },
    .{ .greater_or_equal, ">=", .angle_bracket_right_equal, .greater_or_equal, .comparison },
    .{ .bit_and, "&", .ampersand, .bit_and, .bitwise },
    .{ .bit_xor, "^", .caret, .bit_xor, .bitwise },
    .{ .bit_or, "|", .pipe, .bit_or, .bitwise },
    .{ .shl, "<<", .angle_bracket_angle_bracket_left, .shl, .shift },
    .{ .shl_sat, "<<|", .angle_bracket_angle_bracket_left_pipe, .shl_sat, .shift },
    .{ .shr, ">>", .angle_bracket_angle_bracket_right, .shr, .shift },
    .{ .add, "+", .plus, .add, .addition },
    .{ .sub, "-", .minus, .sub, .addition },
    .{ .add_wrap, "+%", .plus_percent, .add_wrap, .addition },
    .{ .sub_wrap, "-%", .minus_percent, .sub_wrap, .addition },
    .{ .add_sat, "+|", .plus_pipe, .add_sat, .addition },
    .{ .sub_sat, "-|", .minus_pipe, .sub_sat, .addition },
    .{ .array_cat, "++", .plus_plus, .array_cat, .addition },
    .{ .mul, "*", .asterisk, .mul, .multiplication },
    .{ .div, "/", .slash, .div, .multiplication },
    .{ .mod, "%", .percent, .mod, .multiplication },
    .{ .mul_wrap, "*%", .asterisk_percent, .mul_wrap, .multiplication },
    .{ .mul_sat, "*|", .asterisk_pipe, .mul_sat, .multiplication },
    .{ .merge_error_sets, "||", .pipe_pipe, .merge_error_sets, .multiplication },
    .{ .@"orelse", "orelse", .keyword_orelse, .@"orelse", .bitwise },
};

const unary_cases = [_]struct { UnaryOperator, []const u8, Token.Tag, Ast.Node.Tag }{
    .{ .negation, "-", .minus, .negation },
    .{ .negation_wrap, "-%", .minus_percent, .negation_wrap },
    .{ .bool_not, "!", .bang, .bool_not },
    .{ .bit_not, "~", .tilde, .bit_not },
    .{ .address_of, "&", .ampersand, .address_of },
    .{ .@"try", "try", .keyword_try, .@"try" },
};

fn assertExhaustiveEnumTable(comptime EnumType: type, comptime entries: anytype) void {
    var seen: std.EnumSet(EnumType) = .{};
    for (entries) |entry| {
        if (seen.contains(entry[0])) @compileError("duplicate tag: " ++ @tagName(entry[0]));
        seen.insert(entry[0]);
    }
    if (seen.count() != std.meta.tags(EnumType).len) @compileError(@typeName(EnumType));
}

fn emitValue(alloc: Allocator, expr: Expr) !OwnedAst {
    return helpers.emitOwnedDeclaration(alloc, Decl{ .value = expr }, "Generated", .public);
}

fn expectGroupedNode(tree: *const Ast, grouped_node: Ast.Node.Index, inner: Ast.Node.Tag) !void {
    try testing.expectEqual(.grouped_expression, tree.nodeTag(grouped_node));
    try testing.expectEqual(Token.Tag.l_paren, tree.tokenTag(tree.nodeMainToken(grouped_node)));
    const inner_node, const closing_token = tree.nodeData(grouped_node).node_and_token;
    try testing.expectEqual(Token.Tag.r_paren, tree.tokenTag(closing_token));
    try testing.expectEqual(inner, tree.nodeTag(inner_node));
}

fn expectTypeNode(tree: *const Ast, node: Ast.Node.Index, tag: Ast.Node.Tag, wrapped: bool) !void {
    if (wrapped) return expectGroupedNode(tree, node, tag);
    try testing.expectEqual(tag, tree.nodeTag(node));
}

fn expectGenerated(alloc: Allocator, tree: *const Ast, expr_src: []const u8) !void {
    const src = try std.fmt.allocPrintSentinel(alloc, "pub const Generated = {s};", .{expr_src}, 0);
    defer alloc.free(src);
    try helpers.expectConstructedAst(alloc, tree, src);
}

fn expectRenderedFields(fields: []const zast.Field, expected_source: [:0]const u8) !void {
    const alloc = testing.allocator;
    const members = try alloc.alloc(zast.Container.Member, fields.len);
    defer alloc.free(members);
    for (fields, members) |item, *slot| slot.* = .{ .field = item };
    const union_decl = dsl.unionOf(.inferred, members);
    try helpers.expectRendered(&union_decl, expected_source);
}

fn emitAndCheckExpr(
    alloc: Allocator,
    expr: Expr,
    expected_tag: Ast.Node.Tag,
    expected_token: Token.Tag,
    expected_slice: ?[]const u8,
    expected_extra_words: usize,
    expected_expr: []const u8,
) !OwnedAst {
    var context = try AstContext.init(alloc);
    defer context.deinit(alloc);
    try context.emitChecked(alloc, Decl{ .value = expr }, "Generated", .public);
    try testing.expectEqual(expected_extra_words, context.extra_data.items.len);
    var owned = try context.finishOwned(alloc);
    errdefer owned.deinit(alloc);

    const node = helpers.rootInitNode(&owned.tree);
    try testing.expectEqual(expected_tag, owned.tree.nodeTag(node));
    const main_token = owned.tree.nodeMainToken(node);
    try testing.expectEqual(expected_token, owned.tree.tokenTag(main_token));
    if (expected_slice) |text| {
        try testing.expectEqualStrings(text, owned.tree.tokenSlice(main_token));
    }
    try expectGenerated(alloc, &owned.tree, expected_expr);
    return owned;
}

test "optional type links its question-mark token to the child type node" {
    const alloc = testing.allocator;
    var ctx = try AstContext.init(alloc);
    defer ctx.deinit(alloc);
    const opt_idx = @backingInt(try ctx.emitChild(alloc, .node, optional_u32));
    const tags = ctx.nodes.items(.tag);
    try testing.expectEqual(.optional_type, tags[opt_idx]);
    const main_tok = ctx.nodes.items(.main_token)[opt_idx];
    try testing.expectEqual(.question_mark, ctx.tokens.items(.tag)[main_tok]);
    try testing.expectEqual(.identifier, tags[@backingInt(ctx.nodes.items(.data)[opt_idx].node)]);
}

test "optional types compose with identifiers, qualified types, grouping, and other optionals" {
    const qualified = comptime field(dsl.ident("schema"), "Reading");
    const fields = comptime [_]zast.Field{
        .{ .name = "number", .type_expression = optional_u32 },
        .{ .name = "reading", .type_expression = optType(qualified) },
        .{ .name = "nested", .type_expression = optType(optional_u32) },
        .{ .name = "grouped", .type_expression = optType(grouped(u32_ty)) },
    };
    try expectRenderedFields(
        &fields,
        "pub const Generated = union(enum) { " ++
            "number: ?u32, reading: ?schema.Reading, nested: ??u32, grouped: ?(u32), };",
    );
}

test "single-item pointer types link their asterisk token to the child type node" {
    const alloc = testing.allocator;
    for ([_]bool{ false, true }) |is_const| {
        var ctx = try AstContext.init(alloc);
        defer ctx.deinit(alloc);
        const spec: Expr.PointerType = .{ .child_type = dsl.ref(u32_ty), .is_const = is_const };
        const ptr_idx = @backingInt(try ctx.emitChild(alloc, .node, Expr{ .pointer_type = &spec }));
        const tags = ctx.nodes.items(.tag);
        const tok_tags = ctx.tokens.items(.tag);
        try testing.expectEqual(.ptr_type_aligned, tags[ptr_idx]);
        const ptr_tok = ctx.nodes.items(.main_token)[ptr_idx];
        try testing.expectEqual(.asterisk, tok_tags[ptr_tok]);
        if (is_const) try testing.expectEqual(.keyword_const, tok_tags[ptr_tok + 1]);
        const align_node, const child_node = ctx.nodes.items(.data)[ptr_idx].opt_node_and_node;
        try testing.expectEqual(.none, align_node);
        try testing.expectEqual(.identifier, tags[@backingInt(child_node)]);
    }
}

test "single-item pointer types compose with const qualifiers, optionals, and other types" {
    const mut_ptr = comptime singlePtr(u32_ty, false);
    const const_ptr = comptime singlePtr(u32_ty, true);
    const qualified = comptime field(dsl.ident("schema"), "Reading");
    const fields = comptime [_]zast.Field{
        .{ .name = "mutable", .type_expression = mut_ptr },
        .{ .name = "immutable", .type_expression = const_ptr },
        .{ .name = "optional_pointer", .type_expression = optType(mut_ptr) },
        .{ .name = "optional_const_pointer", .type_expression = optType(const_ptr) },
        .{ .name = "pointer_to_optional", .type_expression = singlePtr(optional_u32, false) },
        .{ .name = "nested", .type_expression = singlePtr(mut_ptr, false) },
        .{ .name = "nested_const", .type_expression = singlePtr(const_ptr, false) },
        .{ .name = "const_nested", .type_expression = singlePtr(mut_ptr, true) },
        .{ .name = "qualified", .type_expression = singlePtr(qualified, true) },
        .{ .name = "grouped", .type_expression = singlePtr(grouped(u32_ty), false) },
    };
    try expectRenderedFields(
        &fields,
        "pub const Generated = union(enum) { mutable: *u32, immutable: *const u32, " ++
            "optional_pointer: ?*u32, optional_const_pointer: ?*const u32, " ++
            "pointer_to_optional: *?u32, nested: **u32, nested_const: **const u32, " ++
            "const_nested: *const *u32, qualified: *const schema.Reading, grouped: *(u32), };",
    );
}

test "address-of links the ampersand token to the referenced field expression" {
    const alloc = testing.allocator;
    var ctx = try AstContext.init(alloc);
    defer ctx.deinit(alloc);
    const addr_expr = comptime unr(.address_of, field(dsl.ident("reading"), "count"));
    const addr_idx = @backingInt(try ctx.emitChild(alloc, .node, addr_expr));
    const tags = ctx.nodes.items(.tag);
    try testing.expectEqual(.address_of, tags[addr_idx]);
    const tok = ctx.nodes.items(.main_token)[addr_idx];
    try testing.expectEqual(.ampersand, ctx.tokens.items(.tag)[tok]);
    const child = ctx.nodes.items(.data)[addr_idx].node;
    try testing.expectEqual(.field_access, tags[@backingInt(child)]);
}

test "arrays support lengths, sentinels, nested types, and computed lengths" {
    const terminated = comptime arrType(four, u8_ty, zero);
    try helpers.expectExprCases(testing.allocator, &.{
        .{ arrType(four, u8_ty, null), "[4]u8" },
        .{ terminated, "[4:0]u8" },
        .{ arrType(zero, u8_ty, null), "[0]u8" },
        .{ arrType(bin(.shl, one, four), terminated, null), "[1 << 4][4:0]u8" },
        .{ singlePtr(terminated, true), "*const [4:0]u8" },
    });
}

test "pointer and slice forms support every const volatile allowzero combination" {
    // This matrix checks syntax and rendering. Zig rejects explicit allowzero
    // on C pointers during semantic analysis because they already allow zero.
    const alloc = testing.allocator;
    const kinds = comptime [_]struct { []const u8, Expr.PointerType.Kind }{
        .{ "*", .single },
        .{ "[*]", .{ .many = null } },
        .{ "[*:0]", .{ .many = dsl.ref(zero) } },
        .{ "[*c]", .c },
        .{ "[]", .{ .slice = null } },
        .{ "[:0]", .{ .slice = dsl.ref(zero) } },
    };
    for (kinds) |kind_entry| {
        const prefix, const kind = kind_entry;
        for (0..8) |flags| {
            for ([_]bool{ false, true }) |has_align| {
                const is_const = flags & 1 != 0;
                const is_vol = flags & 2 != 0;
                const is_az = flags & 4 != 0;
                const ptr_spec: Expr.PointerType = .{
                    .kind = kind,
                    .child_type = dsl.ref(u8_ty),
                    .is_const = is_const,
                    .is_volatile = is_vol,
                    .is_allowzero = is_az,
                    .alignment = if (has_align) dsl.ref(eight) else null,
                };
                const decl: Decl = .{ .value = .{ .pointer_type = &ptr_spec } };
                const expected = try std.fmt.allocPrintSentinel(
                    alloc,
                    "pub const Generated = {s}{s}{s}{s}{s}u8;",
                    .{
                        prefix,
                        if (has_align) "align(8) " else "",
                        if (is_const) "const " else "",
                        if (is_vol) "volatile " else "",
                        if (is_az) "allowzero " else "",
                    },
                    0,
                );
                defer alloc.free(expected);
                if (kind == .c and is_az) {
                    const err = error.UnsupportedPointerQualifier;
                    try helpers.expectCheckedRejected(decl, "Generated", err);
                    var owned = try helpers.emitUncheckedOwned(alloc, decl, "Generated", .public);
                    defer owned.deinit(alloc);
                    try helpers.expectConstructedAst(alloc, &owned.tree, expected);
                } else try helpers.expectRendered(decl, expected);
            }
        }
    }
}

test "pointer_type addrspace emits ptr_type with exact AST parity" {
    const alloc = testing.allocator;
    const spacePtr = struct {
        inline fn make(
            comptime kind: Expr.PointerType.Kind,
            comptime alignment: ?*const Expr,
            comptime is_const: bool,
        ) Expr {
            return comptime dsl.ptrType(.{
                .kind = kind,
                .child_type = dsl.ref(u8_ty),
                .alignment = alignment,
                .@"addrspace" = dsl.ref(dsl.enumLit("generic")),
                .is_const = is_const,
            });
        }
    }.make;
    const cases = comptime [_]struct { Expr, []const u8, [:0]const u8 }{
        .{
            spacePtr(.single, null, false),
            "SingleSpace",
            "pub const SingleSpace = *addrspace(.generic) u8;",
        },
        .{
            spacePtr(.{ .many = null }, dsl.ref(four), true),
            "ManyAlignedSpace",
            "pub const ManyAlignedSpace = [*]align(4) addrspace(.generic) const u8;",
        },
        .{
            spacePtr(.{ .slice = dsl.ref(zero) }, null, true),
            "SliceSentSpace",
            "pub const SliceSentSpace = [:0]addrspace(.generic) const u8;",
        },
        .{
            spacePtr(.c, null, false),
            "CPtrSpace",
            "pub const CPtrSpace = [*c]addrspace(.generic) u8;",
        },
    };
    for (cases) |entry| {
        errdefer std.debug.print("Pointer addrspace case: {s}\n", .{entry[1]});
        const decl: Decl = .{ .value = entry[0] };
        var owned = try helpers.emitOwnedDeclaration(alloc, decl, entry[1], .public);
        defer owned.deinit(alloc);
        try testing.expectEqual(.ptr_type, owned.tree.nodeTag(helpers.rootInitNode(&owned.tree)));
        try helpers.expectConstructedAst(alloc, &owned.tree, entry[2]);
    }
}

test "array nodes preserve length sentinel and nested child links" {
    const alloc = testing.allocator;
    var ctx = try AstContext.init(alloc);
    defer ctx.deinit(alloc);

    const outer_array = comptime arrType(four, arrType(four, u8_ty, null), zero);
    const outer_idx = @backingInt(try ctx.emitChild(alloc, .node, outer_array));
    const tags = ctx.nodes.items(.tag);
    const main_toks = ctx.nodes.items(.main_token);
    const starts = ctx.tokens.items(.start);
    const src = ctx.source.items;
    try testing.expectEqual(.array_type_sentinel, tags[outer_idx]);
    try testing.expectEqual(.l_bracket, ctx.tokens.items(.tag)[main_toks[outer_idx]]);

    const len_node, const extra_idx = ctx.nodes.items(.data)[outer_idx].node_and_extra;
    try testing.expectEqual(.number_literal, tags[@backingInt(len_node)]);
    const sent_idx = ctx.extra_data.items[@backingInt(extra_idx)];
    const inner_idx = ctx.extra_data.items[@backingInt(extra_idx) + 1];
    try testing.expectEqual(.number_literal, tags[sent_idx]);
    try testing.expect(len_node != @as(Ast.Node.Index, @fromBackingInt(sent_idx)));
    try testing.expectEqualStrings("4", src[starts[main_toks[@backingInt(len_node)]]..][0..1]);
    try testing.expectEqualStrings("0", src[starts[main_toks[sent_idx]]..][0..1]);

    try testing.expectEqual(.array_type, tags[inner_idx]);
    const inner_len, const child_ty = ctx.nodes.items(.data)[inner_idx].node_and_node;
    try testing.expectEqual(.number_literal, tags[@backingInt(inner_len)]);
    try testing.expectEqual(.identifier, tags[@backingInt(child_ty)]);
}

test "pointer layouts preserve independent sentinel alignment and element links" {
    const alloc = testing.allocator;
    for ([_]bool{ false, true }) |has_sent| {
        for ([_]bool{ false, true }) |has_align| {
            var ctx = try AstContext.init(alloc);
            defer ctx.deinit(alloc);
            const ptr_spec: Expr.PointerType = .{
                .kind = .{ .many = if (has_sent) dsl.ref(zero) else null },
                .child_type = dsl.ref(u8_ty),
                .alignment = if (has_align) dsl.ref(eight) else null,
            };
            const ptr_expr: Expr = .{ .pointer_type = &ptr_spec };
            const ptr_idx = @backingInt(try ctx.emitChild(alloc, .node, ptr_expr));
            const tags = ctx.nodes.items(.tag);
            const main_toks = ctx.nodes.items(.main_token);
            const extra = ctx.extra_data.items;
            const want_tag: Ast.Node.Tag = if (has_sent and has_align)
                .ptr_type
            else if (has_sent)
                .ptr_type_sentinel
            else
                .ptr_type_aligned;
            try testing.expectEqual(want_tag, tags[ptr_idx]);
            try testing.expectEqual(.l_bracket, ctx.tokens.items(.tag)[main_toks[ptr_idx]]);
            if (has_sent and has_align) {
                const extra_idx, const child_node = ctx.nodes.items(.data)[ptr_idx].extra_and_node;
                const base = @backingInt(extra_idx);
                const sent_node: Ast.Node.OptionalIndex = @fromBackingInt(extra[base]);
                const align_node: Ast.Node.OptionalIndex = @fromBackingInt(extra[base + 1]);
                const space_node: Ast.Node.OptionalIndex = @fromBackingInt(extra[base + 2]);
                try testing.expect(sent_node != align_node);
                const sent_idx = @backingInt(sent_node.unwrap().?);
                const align_idx = @backingInt(align_node.unwrap().?);
                try testing.expectEqual(.number_literal, tags[sent_idx]);
                try testing.expectEqual(.number_literal, tags[align_idx]);
                const starts = ctx.tokens.items(.start);
                const src = ctx.source.items;
                try testing.expectEqualStrings("0", src[starts[main_toks[sent_idx]]..][0..1]);
                try testing.expectEqualStrings("8", src[starts[main_toks[align_idx]]..][0..1]);
                try testing.expectEqual(.none, space_node);
                try testing.expectEqual(.identifier, tags[@backingInt(child_node)]);
            } else {
                const data = ctx.nodes.items(.data)[ptr_idx].opt_node_and_node;
                const opt_node, const child_node = data;
                try testing.expectEqual(has_sent or has_align, opt_node != .none);
                if (opt_node.unwrap()) |present| {
                    try testing.expectEqual(.number_literal, tags[@backingInt(present)]);
                }
                try testing.expectEqual(.identifier, tags[@backingInt(child_node)]);
                try testing.expectEqual(@as(usize, 0), extra.len);
            }
        }
    }
}

test "error sets support empty sets and complete escaped identifier spellings" {
    try helpers.expectExprCases(testing.allocator, &.{
        .{ .{ .error_set_type = &.{} }, "error{}" },
        .{
            .{ .error_set_type = &.{ "InvalidData", "Truncated", "@\"error\"", "@\"not-found\"" } },
            "error{ InvalidData, Truncated, @\"error\", @\"not-found\" }",
        },
    });
}

test "error unions preserve prefix payload and left operand grouping" {
    const read_error = comptime dsl.ident("ReadError");
    const inline_errors: Expr = .{ .error_set_type = &.{ "InvalidData", "Truncated" } };
    const result_type = comptime errUnion(read_error, const_bytes);
    // These cases check syntax and precedence, including deliberately unresolved
    // or semantically invalid types; Zig's compiler remains the semantic checker.
    try helpers.expectExprCases(testing.allocator, &.{
        .{ result_type, "ReadError![]const u8" },
        .{
            errUnion(inline_errors, optType(const_bytes)),
            "error{ InvalidData, Truncated }!?[]const u8",
        },
        .{ errUnion(.{ .error_set_type = &.{} }, u8_ty), "error{}!u8" },
        .{ optType(result_type), "?ReadError![]const u8" },
        .{ errUnion(read_error, result_type), "ReadError!ReadError![]const u8" },
        .{ errUnion(result_type, u8_ty), "(ReadError![]const u8)!u8" },
        .{ errUnion(optType(read_error), bin(.shl, u8_ty, four)), "(?ReadError)!(u8 << 4)" },
        .{ field(result_type, "Member"), "(ReadError![]const u8).Member" },
    });
}

test "error set braces and error union operands are linked without member nodes" {
    const alloc = testing.allocator;
    var ctx = try AstContext.init(alloc);
    defer ctx.deinit(alloc);

    const inline_errors: Expr = .{ .error_set_type = &.{ "InvalidData", "Truncated" } };
    const union_expr = comptime errUnion(inline_errors, u8_ty);
    const res_idx = @backingInt(try ctx.emitChild(alloc, .node, union_expr));
    const tags = ctx.nodes.items(.tag);
    const tok_tags = ctx.tokens.items(.tag);
    const main_toks = ctx.nodes.items(.main_token);
    try testing.expectEqual(.error_union, tags[res_idx]);
    try testing.expectEqual(.bang, tok_tags[main_toks[res_idx]]);
    const err_node, const payload_node = ctx.nodes.items(.data)[res_idx].node_and_node;
    try testing.expectEqual(.identifier, tags[@backingInt(payload_node)]);
    const err_idx = @backingInt(err_node);
    try testing.expectEqual(.error_set_decl, tags[err_idx]);
    try testing.expectEqual(.keyword_error, tok_tags[main_toks[err_idx]]);
    const open_tok, const close_tok = ctx.nodes.items(.data)[err_idx].token_and_token;
    try testing.expectEqual(.l_brace, tok_tags[open_tok]);
    try testing.expectEqual(.r_brace, tok_tags[close_tok]);
    try testing.expectEqual(.identifier, tok_tags[open_tok + 1]);
    try testing.expectEqual(.comma, tok_tags[open_tok + 2]);
    try testing.expectEqual(.identifier, tok_tags[open_tok + 3]);
    try testing.expectEqual(@as(usize, 4), ctx.nodes.len);
    try testing.expectEqual(@as(usize, 0), ctx.extra_data.items.len);
}

test "multiline strings, error values, and unreachable emit with exact parity" {
    const alloc = testing.allocator;
    try helpers.expectRenderedNamed(
        Decl{ .value = .{ .multiline_string_literal = &.{"hello world"} } },
        "greeting",
        .public,
        "pub const greeting =\n    \\\\hello world\n;",
    );

    const lines = [_][]const u8{
        "first line",
        "",
        "has \"quotes\" and \\backslash",
        "last line",
    };
    var owned = try helpers.emitOwnedDeclaration(
        alloc,
        Decl{ .value = .{ .multiline_string_literal = &lines } },
        "banner",
        .public,
    );
    defer owned.deinit(alloc);
    try testing.expect(std.mem.find(u8, owned.source, "\\\\ \n") == null);
    try helpers.expectConstructedAst(alloc, &owned.tree,
        \\pub const banner =
        \\    \\first line
        \\    \\
        \\    \\has "quotes" and \backslash
        \\    \\last line
        \\;
    );

    const named_cases = [_]struct { []const u8, Expr, [:0]const u8 }{
        .{ "oom_err", .{ .error_value = "OutOfMemory" }, "pub const oom_err = error.OutOfMemory;" },
        .{
            "custom_err",
            .{ .error_value = "@\"custom-err\"" },
            "pub const custom_err = error.@\"custom-err\";",
        },
        .{ "never_val", .unreachable_literal, "pub const never_val = unreachable;" },
    };
    for (named_cases) |entry| {
        try helpers.expectRenderedNamed(Decl{ .value = entry[1] }, entry[0], .public, entry[2]);
    }
}

test "ordinary and builtin calls render standard library calls and type expressions" {
    const std_id = comptime dsl.ident("std");
    const self_ty = comptime dsl.builtinCall("@This", &.{});
    const field_ty = comptime dsl.builtinCall("@FieldType", &.{ self_ty, dsl.strLit("\"value\"") });
    const enum_arr = comptime callExpr(field(std_id, "EnumArray"), &.{ dsl.ident("Tag"), u32_ty });
    try helpers.expectExprCases(testing.allocator, &.{
        .{
            callExpr(field(field(std_id, "math"), "rotl"), &.{ u8_ty, dsl.intLit("21"), one }),
            "std.math.rotl(u8, 21, 1)",
        },
        .{ enum_arr, "std.EnumArray(Tag, u32)" },
        .{ dsl.builtinCall("@import", &.{dsl.strLit("\"std\"")}), "@import(\"std\")" },
        .{ self_ty, "@This()" },
        .{ field_ty, "@FieldType(@This(), \"value\")" },
        .{ optType(field_ty), "?@FieldType(@This(), \"value\")" },
    });
}

test "call layouts preserve tokens and ordered arguments across inline boundaries" {
    const alloc = testing.allocator;
    const callee = comptime dsl.ident("convert");
    const arguments = comptime [_]Expr{
        dsl.ident("first"),
        dsl.ident("second"),
        dsl.ident("third"),
        dsl.ident("fourth"),
    };
    // Arbitrary argument counts test AST syntax, not builtin arity/type checking.
    for ([_]bool{ false, true }) |is_builtin| {
        for (0..arguments.len + 1) |arg_count| {
            var ctx = try AstContext.init(alloc);
            defer ctx.deinit(alloc);
            const slice_args = arguments[0..arg_count];
            const invocation: Expr = if (is_builtin)
                .{ .builtin_call = .{ .name = "@TypeOf", .arguments = slice_args } }
            else
                .{ .call = .{ .callee = dsl.ref(callee), .arguments = slice_args } };
            try ctx.emitChecked(alloc, Decl{ .value = invocation }, "Generated", .public);
            const uses_extra = arg_count > @as(usize, if (is_builtin) 2 else 1);
            const extra_words: usize = if (uses_extra)
                arg_count + @as(usize, if (is_builtin) 0 else 2)
            else
                0;
            try testing.expectEqual(extra_words, ctx.extra_data.items.len);
            var owned = try ctx.finishOwned(alloc);
            defer owned.deinit(alloc);
            const tree = &owned.tree;
            const call_node = helpers.rootInitNode(tree);
            const want_tag: Ast.Node.Tag = if (is_builtin)
                (if (uses_extra) .builtin_call else .builtin_call_two)
            else
                (if (uses_extra) .call else .call_one);
            try testing.expectEqual(want_tag, tree.nodeTag(call_node));
            const main_tok = tree.nodeMainToken(call_node);
            const want_tok: Token.Tag = if (is_builtin) .builtin else .l_paren;
            try testing.expectEqual(want_tok, tree.tokenTag(main_tok));
            try testing.expectEqualStrings(
                if (is_builtin) "@TypeOf" else "(",
                tree.tokenSlice(main_tok),
            );
            var builtin_buf: [2]Ast.Node.Index = undefined;
            var call_buf: [1]Ast.Node.Index = undefined;
            const arg_nodes = if (is_builtin)
                tree.builtinCallParams(&builtin_buf, call_node).?
            else args_blk: {
                const full = tree.fullCall(&call_buf, call_node).?;
                try testing.expectEqual(.identifier, tree.nodeTag(full.ast.fn_expr));
                try helpers.expectIdent(tree, full.ast.fn_expr, "convert");
                break :args_blk full.ast.params;
            };
            try testing.expectEqual(arg_count, arg_nodes.len);
            for (arg_nodes, slice_args) |arg_node, argument| {
                try testing.expectEqual(.identifier, tree.nodeTag(arg_node));
                try helpers.expectIdent(tree, arg_node, argument.identifier);
            }
            try helpers.expectConstructedAst(alloc, tree, owned.source);
        }
    }
}

test "calls preserve callee precedence and compose with suffix and prefix expressions" {
    const read_fn = comptime dsl.ident("read");
    const bytes_args = comptime [_]Expr{dsl.ident("bytes")};
    const empty_call = comptime callExpr(read_fn, &.{});
    const read_call = comptime callExpr(read_fn, &bytes_args);
    const std_import = comptime dsl.builtinCall("@import", &.{dsl.strLit("\"std\"")});
    // Some callees are deliberately unresolved: these assertions check grouping.
    try helpers.expectExprCases(testing.allocator, &.{
        .{ empty_call, "read()" },
        .{ read_call, "read(bytes)" },
        .{ callExpr(empty_call, &bytes_args), "read()(bytes)" },
        .{ callExpr(field(empty_call, "decode"), &bytes_args), "read().decode(bytes)" },
        .{ callExpr(bin(.shl, read_fn, one), &bytes_args), "(read << 1)(bytes)" },
        .{ unr(.negation, read_call), "-read(bytes)" },
        .{ field(read_call, "value"), "read(bytes).value" },
        .{ field(std_import, "math"), "@import(\"std\").math" },
    });
}

test "enum literals use a period followed by an identifier main token" {
    const alloc = testing.allocator;
    for ([_][]const u8{ "unknown", "string", "@\"error\"" }) |name| {
        var owned = try emitValue(alloc, .{ .enum_literal = name });
        defer owned.deinit(alloc);
        const tree = &owned.tree;
        const lit_node = helpers.rootInitNode(tree);
        const main_tok = tree.nodeMainToken(lit_node);
        try testing.expectEqual(.enum_literal, tree.nodeTag(lit_node));
        try testing.expectEqual(.identifier, tree.tokenTag(main_tok));
        try testing.expectEqual(.period, tree.tokenTag(main_tok - 1));
        try testing.expectEqual(main_tok - 1, tree.firstToken(lit_node));
        try testing.expectEqual(main_tok, tree.lastToken(lit_node));
        try testing.expectEqualStrings(name, tree.tokenSlice(main_tok));
        const expected = try std.fmt.allocPrint(alloc, ".{s}", .{name});
        defer alloc.free(expected);
        try expectGenerated(alloc, tree, expected);
    }
}

test "initializers render descriptors, empty values, positional elements and explicit types" {
    const options_ty = comptime dsl.ident("Options");
    const fields = comptime [_]Expr.InitializerField{
        .{ .name = "required", .value = dsl.ident("true") },
        .{ .name = "kind", .value = dsl.enumLit("string") },
        .{ .name = "@\"error\"", .value = dsl.enumLit("unknown") },
    };
    const elements = comptime [_]Expr{ one, two };
    try helpers.expectExprCases(testing.allocator, &.{
        .{ dsl.structInit(null, &.{}, false), ".{}" },
        .{ dsl.arrayInit(null, &.{}, false), ".{}" },
        .{ dsl.structInit(null, fields[0..1], false), ".{ .required = true }" },
        .{
            dsl.structInit(null, &fields, true),
            ".{ .required = true, .kind = .string, .@\"error\" = .unknown, }",
        },
        .{
            dsl.structInit(dsl.ref(options_ty), fields[0..1], false),
            "Options{ .required = true }",
        },
        .{ dsl.arrayInit(null, &elements, false), ".{ 1, 2 }" },
        .{ dsl.arrayInit(dsl.ref(arrType(two, u8_ty, null)), &elements, false), "[2]u8{ 1, 2 }" },
        .{
            callExpr(dsl.ident("Schema"), &.{
                dsl.builtinCall("@This", &.{}),
                dsl.structInit(null, &fields, false),
            }),
            "Schema(@This(), .{ .required = true, .kind = .string, .@\"error\" = .unknown })",
        },
    });
}

test "initializer layouts match parsed ASTs at every inline boundary and trailing comma form" {
    const alloc = testing.allocator;
    const type_expr = comptime dsl.ident("Values");
    const elements = comptime [_]Expr{
        dsl.intLit("10"),
        dsl.intLit("20"),
        dsl.intLit("30"),
        dsl.intLit("40"),
    };
    const fields = comptime [_]Expr.InitializerField{
        .{ .name = "first", .value = elements[0] },
        .{ .name = "second", .value = elements[1] },
        .{ .name = "third", .value = elements[2] },
        .{ .name = "fourth", .value = elements[3] },
    };
    // Values is deliberately unresolved: this matrix checks all parser layouts.
    for ([_]bool{ false, true }) |named| {
        for ([_]bool{ false, true }) |explicit_type| {
            for ([_]bool{ false, true }) |trailing_comma| {
                for (0..elements.len + 1) |entry_count| {
                    var ctx = try AstContext.init(alloc);
                    defer ctx.deinit(alloc);
                    const init_desc: Expr.Initializer = .{
                        .type_expression = if (explicit_type) &type_expr else null,
                        .entries = if (named)
                            .{ .fields = fields[0..entry_count] }
                        else
                            .{ .elements = elements[0..entry_count] },
                        .trailing_comma = trailing_comma,
                    };
                    const init_decl: Decl = .{ .value = .{ .initializer = &init_desc } };
                    try ctx.emitChecked(alloc, init_decl, "Generated", .public);
                    const uses_extra = entry_count > @as(usize, if (explicit_type) 1 else 2);
                    const extra_words: usize = if (uses_extra)
                        entry_count + @as(usize, if (explicit_type) 2 else 0)
                    else
                        0;
                    try testing.expectEqual(extra_words, ctx.extra_data.items.len);
                    var owned = try ctx.finishOwned(alloc);
                    defer owned.deinit(alloc);
                    const tree = &owned.tree;
                    var parsed = try Ast.parse(alloc, owned.source, .{ .mode = .zig });
                    defer parsed.deinit(alloc);
                    try testing.expectEqual(@as(usize, 0), parsed.errors.len);
                    try testing.expectEqualSlices(
                        Token.Tag,
                        parsed.tokens.items(.tag),
                        tree.tokens.items(.tag),
                    );
                    const init_node = helpers.rootInitNode(tree);
                    const parsed_node = helpers.rootInitNode(&parsed);
                    try testing.expectEqual(parsed.nodeTag(parsed_node), tree.nodeTag(init_node));
                    try testing.expectEqual(
                        parsed.firstToken(parsed_node),
                        tree.firstToken(init_node),
                    );
                    try testing.expectEqual(
                        parsed.lastToken(parsed_node),
                        tree.lastToken(init_node),
                    );
                    const open_tok = tree.nodeMainToken(init_node);
                    try testing.expectEqual(.l_brace, tree.tokenTag(open_tok));
                    try testing.expectEqual(
                        trailing_comma and entry_count != 0,
                        tree.tokenTag(tree.lastToken(init_node) - 1) == .comma,
                    );
                    var entry_buf: [2]Ast.Node.Index = undefined;
                    const is_struct = named or entry_count == 0;
                    const child_nodes, const type_node = if (is_struct) entries_blk: {
                        const full = tree.fullStructInit(&entry_buf, init_node).?.ast;
                        break :entries_blk .{ full.fields, full.type_expr };
                    } else entries_blk: {
                        const full = tree.fullArrayInit(&entry_buf, init_node).?.ast;
                        break :entries_blk .{ full.elements, full.type_expr };
                    };
                    try testing.expectEqual(explicit_type, type_node != .none);
                    if (type_node.unwrap()) |child_ty| {
                        try helpers.expectIdent(tree, child_ty, "Values");
                    } else try testing.expectEqual(.period, tree.tokenTag(open_tok - 1));
                    try testing.expectEqual(entry_count, child_nodes.len);
                    for (child_nodes, 0..) |child_node, child_idx| {
                        try testing.expectEqual(.number_literal, tree.nodeTag(child_node));
                        const want_lit = elements[child_idx].integer_literal;
                        try helpers.expectIdent(tree, child_node, want_lit);
                        if (named) {
                            const first_tok = tree.firstToken(child_node);
                            try testing.expectEqual(.period, tree.tokenTag(first_tok - 3));
                            try testing.expectEqualStrings(
                                fields[child_idx].name,
                                tree.tokenSlice(first_tok - 2),
                            );
                            try testing.expectEqual(.equal, tree.tokenTag(first_tok - 1));
                        }
                    }
                    try helpers.expectConstructedAst(alloc, tree, owned.source);
                }
            }
        }
    }
}

test "initializers compose with type expressions, operators, calls and member access" {
    const options_ty = comptime dsl.ident("Options");
    const empty_opts = comptime dsl.structInit(dsl.ref(options_ty), &.{}, false);
    const req_field = comptime [_]Expr.InitializerField{
        .{ .name = "required", .value = dsl.ident("true") },
    };
    const inferred = comptime dsl.structInit(null, &req_field, false);
    // Some operands are intentionally ill-typed; this checks grammar and grouping.
    try helpers.expectExprCases(testing.allocator, &.{
        .{ field(empty_opts, "required"), "(Options{}).required" },
        .{ field(inferred, "required"), ".{ .required = true }.required" },
        .{ unr(.address_of, empty_opts), "&(Options{})" },
        .{ optType(empty_opts), "?(Options{})" },
        .{ callExpr(empty_opts, &.{}), "(Options{})()" },
        .{ dsl.structInit(dsl.ref(callExpr(options_ty, &.{})), &.{}, false), "Options(){}" },
        .{ dsl.structInit(dsl.ref(bin(.shl, options_ty, one)), &.{}, false), "(Options << 1){}" },
    });
}

test "access, slice, deref, and unwrap emit exact Zig 0.17.0 tokens, tags, and extra_data" {
    const alloc = testing.allocator;

    // 1. `.index` -> `.array_access`, `.l_bracket`, `.node_and_node`, 0 extra words.
    var idx_owned = try emitAndCheckExpr(
        alloc,
        comptime index(base_id, idx_id),
        .array_access,
        .l_bracket,
        null,
        0,
        "items[index]",
    );
    defer idx_owned.deinit(alloc);
    const idx_tree = &idx_owned.tree;
    const idx_pair = idx_tree.nodeData(helpers.rootInitNode(idx_tree)).node_and_node;
    try helpers.expectIdent(idx_tree, idx_pair[0], "items");
    try helpers.expectIdent(idx_tree, idx_pair[1], "index");

    // 2. All 4 slice combinations -> `.slice_open`, `.slice`, closed/open `.slice_sentinel`.
    const SliceRow = struct { Expr, Ast.Node.Tag, usize, ?[]const u8, ?[]const u8, []const u8 };
    const slice_cases = comptime [_]SliceRow{
        .{ slice(base_id, beg_id, null, null), .slice_open, 0, null, null, "items[start..]" },
        .{ slice(base_id, beg_id, end_id, null), .slice, 2, "end", null, "items[start..end]" },
        .{
            slice(base_id, beg_id, end_id, sent_id),
            .slice_sentinel,
            3,
            "end",
            "sentinel",
            "items[start..end :sentinel]",
        },
        .{
            slice(base_id, beg_id, null, sent_id),
            .slice_sentinel,
            3,
            null,
            "sentinel",
            "items[start.. :sentinel]",
        },
    };
    for (slice_cases) |case| {
        var owned = try emitAndCheckExpr(
            alloc,
            case[0],
            case[1],
            .l_bracket,
            null,
            case[2],
            case[5],
        );
        defer owned.deinit(alloc);
        const info = owned.tree.fullSlice(helpers.rootInitNode(&owned.tree)).?;
        try helpers.expectIdent(&owned.tree, info.ast.sliced, "items");
        try helpers.expectIdent(&owned.tree, info.ast.start, "start");
        try helpers.expectOptIdent(&owned.tree, info.ast.end, case[3]);
        try helpers.expectOptIdent(&owned.tree, info.ast.sentinel, case[4]);
    }

    // 3. `.deref` -> single `.period_asterisk` token, `.node` payload, 0 extra words.
    var deref_owned = try emitAndCheckExpr(
        alloc,
        comptime deref(ptr_id),
        .deref,
        .period_asterisk,
        ".*",
        0,
        "ptr.*",
    );
    defer deref_owned.deinit(alloc);
    const dtree = &deref_owned.tree;
    try helpers.expectIdent(dtree, dtree.nodeData(helpers.rootInitNode(dtree)).node, "ptr");

    // 4. `.unwrap_optional` -> `.period` main token + `.question_mark` in `.node_and_token`.
    var unwrap_owned = try emitAndCheckExpr(
        alloc,
        comptime unwrap(maybe_id),
        .unwrap_optional,
        .period,
        null,
        0,
        "maybe.?",
    );
    defer unwrap_owned.deinit(alloc);
    const utree = &unwrap_owned.tree;
    const unw_pair = utree.nodeData(helpers.rootInitNode(utree)).node_and_token;
    try testing.expectEqual(Token.Tag.question_mark, utree.tokenTag(unw_pair[1]));
    try helpers.expectIdent(utree, unw_pair[0], "maybe");
}

test "nested slices inside slice bounds preserve extra_data indices" {
    const outer = comptime slice(
        dsl.ident("buffer"),
        index(slice(dsl.ident("starts"), zero, one, null), zero),
        index(slice(dsl.ident("ends"), one, two, null), zero),
        index(slice(dsl.ident("sentinels"), zero, one, null), zero),
    );
    try helpers.expectExpr(
        testing.allocator,
        outer,
        "buffer[starts[0..1][0]..ends[1..2][0] :sentinels[0..1][0]]",
    );
}

test "dot-leading slice upper bounds group cleanly for ordinary and sentinel slices" {
    const limit_entry = comptime [_]Expr.InitializerField{.{ .name = "limit", .value = two }};
    const limit_struct = comptime dsl.structInit(null, &limit_entry, false);
    const limit_field = comptime field(limit_struct, "limit");
    const tuple_init = comptime dsl.arrayInit(null, &.{ one, two }, false);
    const tuple_idx = comptime index(tuple_init, zero);
    const enum_bound = comptime dsl.enumLit("limit");
    const sat_bin = comptime bin(.add_sat, limit_field, one);
    const ptr_deref = comptime deref(field(tuple_idx, "ptr"));
    const enum_len = comptime callExpr(field(enum_bound, "len"), &.{});

    try helpers.expectExprCases(testing.allocator, &.{
        .{ slice(data_id, zero, enum_bound, null), "data[0..(.limit)]" },
        .{ slice(data_id, zero, limit_struct, null), "data[0..(.{ .limit = 2 })]" },
        .{ slice(data_id, zero, limit_field, null), "data[0..(.{ .limit = 2 }.limit)]" },
        .{ slice(data_id, zero, tuple_init, null), "data[0..(.{ 1, 2 })]" },
        .{ slice(data_id, zero, tuple_idx, null), "data[0..(.{ 1, 2 }[0])]" },
        .{ slice(data_id, zero, ptr_deref, null), "data[0..(.{ 1, 2 }[0].ptr.*)]" },
        .{ slice(data_id, zero, enum_len, null), "data[0..(.limit.len())]" },
        .{ slice(data_id, zero, sat_bin, null), "data[0..(.{ .limit = 2 }.limit +| 1)]" },
        .{
            slice(data_id, zero, bin(.add, limit_field, one), null),
            "data[0..(.{ .limit = 2 }.limit + 1)]",
        },
        .{ slice(data_id, zero, bin(.shl, tuple_idx, one), null), "data[0..(.{ 1, 2 }[0] << 1)]" },
        .{ slice(data_id, zero, grouped(limit_field), null), "data[0..(.{ .limit = 2 }.limit)]" },
        // Sentinel slices (`..end :sentinel`) and non-dot upper bound.
        .{ slice(data_id, zero, enum_bound, zero), "data[0..(.limit) :0]" },
        .{ slice(data_id, zero, limit_field, zero), "data[0..(.{ .limit = 2 }.limit) :0]" },
        .{ slice(data_id, zero, tuple_idx, zero), "data[0..(.{ 1, 2 }[0]) :0]" },
        .{ slice(data_id, zero, sat_bin, zero), "data[0..(.{ .limit = 2 }.limit +| 1) :0]" },
        .{ slice(data_id, zero, end_id, zero), "data[0..end :0]" },
    });
}

test "postfix access precedence, chaining, grouping, and type composition preserve ASTs" {
    const sum = comptime bin(.add, left_id, right_id);
    const get_slice = comptime callExpr(dsl.ident("getSlice"), &.{val_id});
    const try_opt = comptime unr(.@"try", callExpr(dsl.ident("getOpt"), &.{}));
    const opts_init = comptime dsl.structInit(dsl.ref(dsl.ident("Options")), &.{}, false);
    const err_item = comptime errUnion(dsl.ident("ErrorSet"), dsl.ident("Item"));
    const off_plus = comptime bin(.add, dsl.ident("offset"), one);
    const types_zero = comptime index(dsl.ident("types"), zero);

    for (comptime [_]Expr{
        field(base_id, "len"),
        index(base_id, zero),
        slice(base_id, beg_id, end_id, null),
        deref(ptr_id),
        unwrap(maybe_id),
    }) |sample| try testing.expectEqual(Expr.Precedence.suffix, sample.precedence());

    try helpers.expectExprCases(testing.allocator, &.{
        .{ trace_cell, "trace[row][col]" },
        .{ index(dsl.ident("current"), off_plus), "current[offset + 1]" },
        .{
            unwrap(deref(field(index(get_slice, off_plus), "field"))),
            "getSlice(value)[offset + 1].field.*.?",
        },
        .{ index(deref(ptr_id), zero), "ptr.*[0]" },
        .{ slice(deref(ptr_id), beg_id, end_id, null), "ptr.*[start..end]" },
        .{ deref(unwrap(maybe_id)), "maybe.?.*" },
        .{ index(field(unwrap(maybe_id), "field"), zero), "maybe.?.field[0]" },
        .{ index(sum, idx_id), "(left + right)[index]" },
        .{ slice(sum, beg_id, end_id, null), "(left + right)[start..end]" },
        .{ deref(sum), "(left + right).*" },
        .{ unwrap(sum), "(left + right).?" },
        .{ deref(unr(.address_of, val_id)), "(&value).*" },
        .{ index(unr(.negation, val_id), zero), "(-value)[0]" },
        .{ unwrap(try_opt), "(try getOpt()).?" },
        .{ index(opts_init, zero), "(Options{})[0]" },
        .{ deref(opts_init), "(Options{}).*" },
        .{ deref(optType(dsl.ident("Item"))), "(?Item).*" },
        .{ unwrap(err_item), "(ErrorSet!Item).?" },
        .{ unr(.negation, index(base_id, idx_id)), "-items[index]" },
        .{ unr(.address_of, index(base_id, idx_id)), "&items[index]" },
        .{ unr(.bool_not, index(dsl.ident("flags"), idx_id)), "!flags[index]" },
        .{ bin(.add, index(base_id, zero), index(base_id, one)), "items[0] + items[1]" },
        .{
            slice(dsl.ident("buffer"), off_plus, bin(.sub, dsl.ident("limit"), one), null),
            "buffer[offset + 1 .. limit - 1]",
        },
        .{ errUnion(index(dsl.ident("errors"), zero), u32_ty), "errors[0]!u32" },
        .{ optType(types_zero), "?types[0]" },
        .{ dsl.structInit(dsl.ref(types_zero), &.{}, false), "types[0]{}" },
        .{ index(grouped(base_id), idx_id), "(items)[index]" },
        .{ index(base_id, grouped(idx_id)), "items[(index)]" },
    });

    // Suffix access inside `TypeExpr` slots emits without spurious parens.
    const alias_fn: zast.FunctionDeclaration = comptime .{
        .parameters = &.{dsl.param(null, types_zero)},
        .return_type = index(dsl.ident("types"), one),
    };
    try helpers.expectRenderedNamed(
        Decl{ .value = Expr.fromType(&alias_fn) },
        "Alias",
        .public,
        "pub const Alias = fn (types[0]) types[1];",
    );
}

test "lvalue assignments accept indexing, nested indexing, dereference, and unwrap targets" {
    const data_slice = comptime slice(data_id, zero, two, null);
    const update_fn: zast.FunctionDeclaration = .{ .body = .{ .statements = &.{
        dsl.setStmt(index(dsl.ident("constraints"), zero), val_id),
        dsl.setStmt(trace_cell, bin(.add, left_id, right_id)),
        dsl.setStmt(deref(ptr_id), val_id),
        dsl.setStmt(field(index(base_id, idx_id), "field"), val_id),
        dsl.setStmt(deref(unwrap(maybe_id)), val_id),
        dsl.setStmt(index(field(unwrap(maybe_id), "field"), zero), val_id),
        dsl.setStmt(index(data_slice, zero), val_id),
        dsl.setStmt(deref(data_slice), val_id),
    } } };
    try helpers.expectRenderedNamed(
        update_fn,
        "update",
        .public,
        "pub fn update() void { constraints[0] = value; trace[row][col] = left + right; " ++
            "ptr.* = value; items[index].field = value; maybe.?.* = value; " ++
            "maybe.?.field[0] = value; data[0..2][0] = value; data[0..2].* = value; }",
    );
}

test "generated smoke module compiles and executes reads, slices, and writes" {
    const smoke = generated_smoke;
    const sample = [_]u64{ 10, 20, 30, 40 };
    try testing.expectEqual(@as(u64, 30), smoke.readIndexed(&sample, 1));
    try testing.expectEqual(@as(u64, 40), smoke.callThenIndex(&sample, 2));

    var mutable = [_]u64{ 1, 2, 3 };
    smoke.writeIndexed(&mutable, 1, 99);
    try testing.expectEqualSlices(u64, &.{ 1, 99, 3 }, &mutable);

    var trace = [_][2]u64{ .{ 11, 12 }, .{ 21, 22 } };
    var output = [_]u64{0};
    smoke.copyNested(&trace, 1, 0, &output);
    try testing.expectEqual(@as(u64, 21), output[0]);

    try testing.expectEqualSlices(u64, &.{ 20, 30 }, smoke.sliceClosed(&sample, 1, 3));
    try testing.expectEqualSlices(u64, &.{ 30, 40 }, smoke.sliceOpen(&sample, 2));

    const closed_sent = smoke.sliceSentinelClosed("hello\x00world", 0, 5);
    try testing.expectEqualStrings("hello", closed_sent);
    try testing.expectEqual(@as(u8, 0), closed_sent[closed_sent.len]);
    const open_sent = smoke.sliceSentinelOpen("hello", 2);
    try testing.expectEqualStrings("llo", open_sent);
    try testing.expectEqual(@as(u8, 0), open_sent[open_sent.len]);

    var slot: u64 = 7;
    try testing.expectEqual(@as(u64, 7), smoke.swapDeref(&slot, 42));
    try testing.expectEqual(@as(u64, 42), slot);

    try testing.expectEqual(@as(u64, 55), smoke.unwrapValue(55));
    smoke.writeOptionalPtr(&slot, 123);
    try testing.expectEqual(@as(u64, 123), slot);
}

test "binary operator table covers every Zig 0.17.0 operator and AST layout" {
    comptime {
        std.debug.assert(std.meta.tags(BinaryOperator).len == 28);
        assertExhaustiveEnumTable(BinaryOperator, binary_cases);
    }

    const alloc = testing.allocator;
    const left_val = comptime dsl.ident("left_value");
    const right_val = comptime dsl.ident("right_value");

    for (binary_cases) |case| {
        const oper, const sym, const tok_tag, const node_tag, const want_prec = case;
        errdefer std.debug.print("Binary operator: {s}\n", .{@tagName(oper)});
        try testing.expectEqual(want_prec, oper.precedence());

        const expr: Expr = .{
            .binary = .{ .operator = oper, .left = &left_val, .right = &right_val },
        };
        try testing.expectEqual(want_prec, expr.precedence());

        const expected = try std.fmt.allocPrint(alloc, "left_value {s} right_value", .{sym});
        defer alloc.free(expected);
        var owned = try emitAndCheckExpr(alloc, expr, node_tag, tok_tag, sym, 0, expected);
        defer owned.deinit(alloc);
        const tree = &owned.tree;

        const lhs_node, const rhs_node = tree.nodeData(helpers.rootInitNode(tree)).node_and_node;
        try testing.expect(lhs_node != rhs_node);
        try testing.expectEqual(.identifier, tree.nodeTag(lhs_node));
        try testing.expectEqual(.identifier, tree.nodeTag(rhs_node));
        try helpers.expectIdent(tree, lhs_node, "left_value");
        try helpers.expectIdent(tree, rhs_node, "right_value");

        if (oper == .mod) {
            const rendered = try owned.renderAlloc(alloc);
            defer alloc.free(rendered);
            try testing.expectEqualStrings(
                "pub const Generated = left_value % right_value;\n",
                rendered,
            );
            try testing.expect(std.mem.find(u8, rendered, "@mod") == null);
            try testing.expect(std.mem.find(u8, rendered, "@rem") == null);
        }
    }
}

test "unary operator table covers every Zig 0.17.0 operator and AST layout" {
    comptime {
        std.debug.assert(std.meta.tags(UnaryOperator).len == 6);
        assertExhaustiveEnumTable(UnaryOperator, unary_cases);
    }

    const alloc = testing.allocator;
    const operand = comptime dsl.ident("operand");

    for (unary_cases) |case| {
        const oper, const sym, const tok_tag, const node_tag = case;
        errdefer std.debug.print("Unary operator: {s}\n", .{@tagName(oper)});
        const expr: Expr = .{ .unary = .{ .operator = oper, .operand = &operand } };
        try testing.expectEqual(Expr.Precedence.prefix, expr.precedence());

        const sep = if (oper == .@"try") " " else "";
        const expected = try std.fmt.allocPrint(alloc, "{s}{s}operand", .{ sym, sep });
        defer alloc.free(expected);
        var owned = try emitAndCheckExpr(alloc, expr, node_tag, tok_tag, sym, 0, expected);
        defer owned.deinit(alloc);

        const child_node = owned.tree.nodeData(helpers.rootInitNode(&owned.tree)).node;
        try testing.expectEqual(.identifier, owned.tree.nodeTag(child_node));
        try helpers.expectIdent(&owned.tree, child_node, "operand");
    }
}

test "binary precedence, associativity, comparison, and bitwise grouping preserve ASTs" {
    const alloc = testing.allocator;
    const err_one = comptime dsl.ident("ErrorFirst");
    const err_two = comptime dsl.ident("ErrorSecond");
    const err_three = comptime dsl.ident("ErrorThird");
    const add_lm = comptime bin(.add, lhs, mid);
    const sub_right = comptime bin(.sub, lhs, bin(.sub, mid, rhs));
    const sub_left = comptime bin(.sub, bin(.sub, lhs, mid), rhs);
    const sub_grouped = comptime bin(.sub, grouped(bin(.sub, lhs, mid)), rhs);
    const eq_lm = comptime bin(.equal_equal, lhs, mid);

    try helpers.expectExprCases(alloc, &.{
        .{ sub_right, "lhs - (mid - rhs)" },
        .{ sub_left, "lhs - mid - rhs" },
        .{ sub_grouped, "(lhs - mid) - rhs" },
        .{ bin(.sub, lhs, bin(.add, mid, rhs)), "lhs - (mid + rhs)" },
        .{ bin(.add, lhs, bin(.sub, mid, rhs)), "lhs + (mid - rhs)" },
        .{ bin(.sub, add_lm, rhs), "lhs + mid - rhs" },
        .{ bin(.add, lhs, bin(.add, mid, rhs)), "lhs + (mid + rhs)" },
        .{ bin(.div, lhs, bin(.mul, mid, rhs)), "lhs / (mid * rhs)" },
        .{ bin(.div, bin(.mul, lhs, mid), rhs), "lhs * mid / rhs" },
        .{ bin(.mod, lhs, bin(.mul, mid, rhs)), "lhs % (mid * rhs)" },
        .{ bin(.sub_wrap, lhs, bin(.sub_wrap, mid, rhs)), "lhs -% (mid -% rhs)" },
        .{ bin(.mul, lhs, bin(.add, mid, rhs)), "lhs * (mid + rhs)" },
        .{ bin(.add, bin(.mul, lhs, mid), rhs), "lhs * mid + rhs" },
        .{ bin(.shl, add_lm, rhs), "lhs + mid << rhs" },
        .{ bin(.shl, grouped(add_lm), rhs), "(lhs + mid) << rhs" },
        .{ bin(.add, lhs, bin(.shl, mid, rhs)), "lhs + (mid << rhs)" },
        .{ bin(.shl, lhs, bin(.shl, mid, rhs)), "lhs << (mid << rhs)" },
        .{ bin(.shl, bin(.shl, lhs, mid), rhs), "lhs << mid << rhs" },
        .{ bin(.bool_and, lhs, bin(.bool_or, mid, rhs)), "lhs and (mid or rhs)" },
        .{ bin(.bool_and, bin(.bool_or, lhs, mid), rhs), "(lhs or mid) and rhs" },
        .{ bin(.bool_or, bin(.bool_and, lhs, mid), rhs), "lhs and mid or rhs" },
        .{ bin(.bool_and, eq_lm, bin(.bang_equal, rhs, end_id)), "lhs == mid and rhs != end" },
        .{ bin(.equal_equal, eq_lm, rhs), "(lhs == mid) == rhs" },
        .{ bin(.equal_equal, lhs, bin(.equal_equal, mid, rhs)), "lhs == (mid == rhs)" },
        .{ bin(.less_than, bin(.less_than, lhs, mid), rhs), "(lhs < mid) < rhs" },
        .{
            bin(.bang_equal, bin(.less_or_equal, lhs, mid), bin(.greater_or_equal, rhs, end_id)),
            "(lhs <= mid) != (rhs >= end)",
        },
        .{ bin(.bit_or, bin(.bit_and, lhs, mid), rhs), "(lhs & mid) | rhs" },
        .{ bin(.bit_xor, bin(.bit_and, lhs, mid), rhs), "(lhs & mid) ^ rhs" },
        .{ bin(.bit_and, lhs, bin(.bit_or, mid, rhs)), "lhs & (mid | rhs)" },
        .{ bin(.bit_and, bin(.bit_and, lhs, mid), rhs), "lhs & mid & rhs" },
        .{ bin(.bit_or, bin(.bit_or, lhs, mid), rhs), "lhs | mid | rhs" },
        .{ bin(.bit_xor, bin(.bit_xor, lhs, mid), rhs), "lhs ^ mid ^ rhs" },
        .{ bin(.equal_equal, bin(.bit_and, val, one), zero), "val & 1 == 0" },
        .{ bin(.bit_and, val, bin(.equal_equal, one, zero)), "val & (1 == 0)" },
        .{ bin(.array_cat, bin(.array_cat, lhs, mid), rhs), "lhs ++ mid ++ rhs" },
        .{ bin(.array_cat, lhs, bin(.array_cat, mid, rhs)), "lhs ++ (mid ++ rhs)" },
        .{
            bin(.merge_error_sets, bin(.merge_error_sets, err_one, err_two), err_three),
            "ErrorFirst || ErrorSecond || ErrorThird",
        },
        .{
            bin(.merge_error_sets, err_one, bin(.merge_error_sets, err_two, err_three)),
            "ErrorFirst || (ErrorSecond || ErrorThird)",
        },
    });

    var right_tree = try emitValue(alloc, sub_right);
    defer right_tree.deinit(alloc);
    var left_tree = try emitValue(alloc, sub_left);
    defer left_tree.deinit(alloc);
    var grouped_tree = try emitValue(alloc, sub_grouped);
    defer grouped_tree.deinit(alloc);

    const rtree = &right_tree.tree;
    _, const auto_grouped_rhs = rtree.nodeData(helpers.rootInitNode(rtree)).node_and_node;
    try expectGroupedNode(rtree, auto_grouped_rhs, .sub);
    try testing.expectError(
        error.AstMismatch,
        helpers.compareNormalizedAst(alloc, rtree, &left_tree.tree),
    );
    try testing.expectError(
        error.AstMismatch,
        helpers.compareNormalizedAst(alloc, &grouped_tree.tree, &left_tree.tree),
    );
}

test "unary stacking, spacing hazards, suffix, type-prefix, floor, and grouping" {
    const alloc = testing.allocator;
    const add_lm = comptime bin(.add, lhs, mid);
    const bool_or_pair = comptime bin(.bool_or, lhs, rhs);
    const neg_val = comptime unr(.negation, val);
    const not_val = comptime unr(.bool_not, val);
    const not_item = comptime unr(.bool_not, dsl.ident("ItemType"));
    const addr_item = comptime unr(.address_of, dsl.ident("ItemType"));
    const read_err = comptime dsl.ident("ReadError");
    const opts_init = comptime dsl.structInit(dsl.ref(dsl.ident("Options")), &.{}, false);
    const grouped_add = comptime grouped(bin(.add, mid, rhs));

    try helpers.expectExprCases(alloc, &.{
        .{ unr(.negation, bin(.shl, one, four)), "-(1 << 4)" },
        .{ unr(.address_of, field(dsl.ident("reading"), "count")), "&reading.count" },
        .{ unr(.negation, add_lm), "-(lhs + mid)" },
        .{ unr(.negation, bin(.add_wrap, lhs, mid)), "-(lhs +% mid)" },
        .{ unr(.bool_not, bin(.equal_equal, lhs, mid)), "!(lhs == mid)" },
        .{ unr(.bit_not, bin(.bit_or, lhs, mid)), "~(lhs | mid)" },
        .{ unr(.negation, not_val), "-!val" },
        .{ unr(.bit_not, neg_val), "~-val" },
        .{ unr(.negation_wrap, neg_val), "-%-val" },
        .{ unr(.bool_not, not_val), "!!val" },
        .{ unr(.bit_not, unr(.bit_not, val)), "~~val" },
        .{ unr(.negation, neg_val), "--val" },
        .{ unr(.negation, unr(.negation_wrap, val)), "--%val" },
        .{ unr(.address_of, unr(.address_of, val)), "&&val" },
        .{ bin(.bit_and, lhs, unr(.address_of, rhs)), "lhs & &rhs" },
        .{ bin(.sub, lhs, unr(.negation, rhs)), "lhs - -rhs" },
        .{ bin(.sub, lhs, unr(.negation_wrap, rhs)), "lhs - -%rhs" },
        .{ field(add_lm, "field"), "(lhs + mid).field" },
        .{ callExpr(add_lm, &.{}), "(lhs + mid)()" },
        .{ field(neg_val, "field"), "(-val).field" },
        .{ callExpr(neg_val, &.{}), "(-val)()" },
        // All 6 internal TypeExpr child slots require `.type_prefix`, grouping `.prefix` operands.
        .{ errUnion(dsl.ident("ErrorSet"), not_item), "ErrorSet!(!ItemType)" },
        .{ optType(neg_val), "?(-val)" },
        .{ arrType(four, not_item, null), "[4](!ItemType)" },
        .{ singlePtr(not_item, false), "*(!ItemType)" },
        .{ dsl.sliceType(not_item, false, null), "[](!ItemType)" },
        .{ dsl.structInit(dsl.ref(addr_item), &.{}, false), "(&ItemType){}" },
        .{ dsl.arrayInit(dsl.ref(addr_item), &.{one}, false), "(&ItemType){ 1 }" },
        .{ dsl.structInit(dsl.ref(try_get_type), &.{}, false), "(try getType()){}" },
        // Preserved `.type_prefix` and `.initializer` compositions, floor, and `.grouped`.
        .{ optType(optional_u32), "??u32" },
        .{ errUnion(read_err, errUnion(read_err, const_bytes)), "ReadError!ReadError![]const u8" },
        .{ unr(.address_of, opts_init), "&(Options{})" },
        .{ optType(opts_init), "?(Options{})" },
        .{ errUnion(optType(read_err), bin(.shl, u8_ty, four)), "(?ReadError)!(u8 << 4)" },
        .{ bool_or_pair, "lhs or rhs" },
        .{ grouped(bool_or_pair), "(lhs or rhs)" },
        .{ bin(.mul, lhs, grouped_add), "lhs * (mid + rhs)" },
        .{ grouped(grouped(val)), "((val))" },
    });

    var floor_tree = try emitValue(alloc, bool_or_pair);
    defer floor_tree.deinit(alloc);
    const ftree = &floor_tree.tree;
    try testing.expectEqual(.bool_or, ftree.nodeTag(helpers.rootInitNode(ftree)));

    var explicit_group = try emitValue(alloc, comptime grouped(bool_or_pair));
    defer explicit_group.deinit(alloc);
    const gtree = &explicit_group.tree;
    try expectGroupedNode(gtree, helpers.rootInitNode(gtree), .bool_or);

    var mul_grouped = try emitValue(alloc, comptime bin(.mul, lhs, grouped_add));
    defer mul_grouped.deinit(alloc);
    const mtree = &mul_grouped.tree;
    _, const grouped_rhs = mtree.nodeData(helpers.rootInitNode(mtree)).node_and_node;
    try expectGroupedNode(mtree, grouped_rhs, .add);
}

test "TypeExpr annotation paths group lower-precedence operators and preserve normal types" {
    const alloc = testing.allocator;
    const merged_errors = comptime bin(.merge_error_sets, dsl.ident("First"), dsl.ident("Second"));
    const not_item_type = comptime unr(.bool_not, dsl.ident("ItemType"));
    const error_union_u32 = comptime errUnion(dsl.ident("ErrorSet"), u32_ty);
    const first_val = comptime dsl.ident("first");
    const item_val = comptime dsl.ident("item");

    const TypeCase = struct { []const u8, []const u8, Expr, []const u8, Ast.Node.Tag, bool };
    const type_cases = [_]TypeCase{
        .{ "value", "Callback", merged_errors, "(First || Second)", .merge_error_sets, true },
        .{ "flagged", "NegReturn", not_item_type, "(!ItemType)", .bool_not, true },
        .{ "result", "ErrReturn", error_union_u32, "ErrorSet!u32", .error_union, false },
        .{ "maybe", "OptReturn", optional_u32, "?u32", .optional_type, false },
        .{ "bytes", "SliceReturn", const_bytes, "[]const u8", .ptr_type_aligned, false },
    };

    // Direct `AstContext.emitChild(.type_expr, ...)` entry point.
    {
        var ctx = try AstContext.init(alloc);
        defer ctx.deinit(alloc);
        const grouped_node = try ctx.emitChild(alloc, .type_expr, merged_errors);
        const plain_node = try ctx.emitChild(alloc, .type_expr, optional_u32);
        const tags = ctx.nodes.items(.tag);
        try testing.expectEqual(.grouped_expression, tags[@backingInt(grouped_node)]);
        try testing.expectEqual(.optional_type, tags[@backingInt(plain_node)]);
    }

    // 1. Variable annotations (`emitChecked` and local `Block.Statement.declaration`).
    for (type_cases) |case| {
        const init_expr = if (std.mem.eql(u8, case[0], "flagged")) item_val else first_val;
        const decl: Decl = .{ .type_expression = case[2], .value = init_expr };
        var owned = try helpers.emitOwnedDeclaration(alloc, decl, case[0], .public);
        defer owned.deinit(alloc);
        const expected = try std.fmt.allocPrintSentinel(
            alloc,
            "pub const {s}: {s} = {s};",
            .{ case[0], case[3], init_expr.identifier },
            0,
        );
        defer alloc.free(expected);
        try helpers.expectConstructedAst(alloc, &owned.tree, expected);
        const vdecl = owned.tree.fullVarDecl(owned.tree.rootDecls()[0]).?;
        try expectTypeNode(&owned.tree, vdecl.ast.type_node.unwrap().?, case[4], case[5]);
    }

    const local_fn: zast.FunctionDeclaration = .{
        .body = .{ .statements = &.{dsl.constDecl("value", merged_errors, first_val)} },
    };
    var local_owned = try helpers.emitOwnedDeclaration(alloc, local_fn, "localBinding", .public);
    defer local_owned.deinit(alloc);
    try helpers.expectConstructedAst(
        alloc,
        &local_owned.tree,
        "pub fn localBinding() void { const value: (First || Second) = first; }",
    );
    const ltree = &local_owned.tree;
    _, const body_node = ltree.nodeData(ltree.rootDecls()[0]).node_and_node;
    var stmt_buf: [2]Ast.Node.Index = undefined;
    const first_stmt = ltree.blockStatements(&stmt_buf, body_node).?[0];
    const local_type = ltree.fullVarDecl(first_stmt).?.ast.type_node.unwrap().?;
    try expectGroupedNode(ltree, local_type, .merge_error_sets);

    // 2. Container fields (`Field.emit` in `Container` struct and union kinds).
    var container_members: [type_cases.len]zast.Container.Member = undefined;
    for (type_cases, &container_members) |case, *slot| {
        slot.* = dsl.fieldMem(case[0], case[2], null);
    }
    const fields_src = "value: (First || Second), flagged: (!ItemType), " ++
        "result: ErrorSet!u32, maybe: ?u32, bytes: []const u8,";
    for ([_]struct { zast.Container.Kind, []const u8, [:0]const u8 }{
        .{ .{ .@"struct" = .{} }, "Record", "pub const Record = struct { " ++ fields_src ++ " };" },
        .{
            .{ .@"union" = .inferred },
            "Choice",
            "pub const Choice = union(enum) { " ++ fields_src ++ " };",
        },
    }) |entry| {
        const cont: zast.Container = .{ .kind = entry[0], .members = &container_members };
        var owned = try helpers.emitOwnedDeclaration(alloc, cont, entry[1], .public);
        defer owned.deinit(alloc);
        const tree = &owned.tree;
        try helpers.expectConstructedAst(alloc, tree, entry[2]);
        var mem_buf: [2]Ast.Node.Index = undefined;
        const members = tree.fullContainerDecl(&mem_buf, helpers.rootInitNode(tree)).?.ast.members;
        for (members, type_cases) |member, case| {
            const ftype = tree.fullContainerField(member).?.ast.type_expr.unwrap().?;
            try expectTypeNode(tree, ftype, case[4], case[5]);
        }
    }

    // 3 & 4. Function parameters and return types (named and anonymous function-type forms).
    const Slot = struct { Ast.Node.Tag, bool };
    const checkFn = struct {
        fn run(
            mem: Allocator,
            is_named: bool,
            name: []const u8,
            fn_decl: zast.FunctionDeclaration,
            src: [:0]const u8,
            params: []const Slot,
            ret: ?Slot,
        ) !void {
            const alias: Decl = .{ .value = Expr.fromType(&fn_decl) };
            var owned = if (is_named)
                try helpers.emitOwnedDeclaration(mem, fn_decl, name, .public)
            else
                try helpers.emitOwnedDeclaration(mem, alias, name, .public);
            defer owned.deinit(mem);
            const tree = &owned.tree;
            try helpers.expectConstructedAst(mem, tree, src);
            const proto = if (is_named) proto_blk: {
                const decl_node = tree.rootDecls()[0];
                try testing.expectEqual(.fn_decl, tree.nodeTag(decl_node));
                break :proto_blk tree.nodeData(decl_node).node_and_node[0];
            } else helpers.rootInitNode(tree);
            if (params.len <= 1) try testing.expectEqual(.fn_proto_simple, tree.nodeTag(proto));
            var buf: [1]Ast.Node.Index = undefined;
            const full = tree.fullFnProto(&buf, proto).?;
            var iter = full.iterate(tree);
            for (params) |slot|
                try expectTypeNode(tree, iter.next().?.type_expr.?, slot[0], slot[1]);
            if (ret) |slot|
                try expectTypeNode(tree, full.ast.return_type.unwrap().?, slot[0], slot[1]);
        }
    }.run;

    const norm_params = [_]zast.FunctionDeclaration.Parameter{
        dsl.param("result", error_union_u32),
        dsl.param("maybe", optional_u32),
        dsl.param("bytes", const_bytes),
    };
    const norm_slots = [_]Slot{
        .{ .error_union, false }, .{ .optional_type, false }, .{ .ptr_type_aligned, false },
    };
    const merged_slot = [_]Slot{.{ .merge_error_sets, true }};
    for ([_]struct {
        bool,
        []const u8,
        []const zast.FunctionDeclaration.Parameter,
        [:0]const u8,
        []const Slot,
    }{
        .{ true, "accept", &.{dsl.param("value", merged_errors)}, "pub fn accept(" ++
            "value: (First || Second)) void {}", &merged_slot },
        .{ false, "Accept", &.{dsl.param(null, merged_errors)}, "pub const Accept = " ++
            "fn ((First || Second)) void;", &merged_slot },
        .{ true, "acceptNormal", &norm_params, "pub fn acceptNormal(result: ErrorSet!u32, " ++
            "maybe: ?u32, bytes: []const u8) void {}", &norm_slots },
    }) |spec| {
        const decl: zast.FunctionDeclaration = .{ .parameters = spec[2] };
        try checkFn(alloc, spec[0], spec[1], decl, spec[3], spec[4], null);
    }

    const ret_first = comptime [_]Block.Statement{dsl.retStmt(first_val)};
    const anon_ret = type_cases ++ [_]TypeCase{
        .{ "try_val", "TryReturn", try_get_type, "(try getType())", .@"try", true },
    };
    const named_ret = [_]struct { []const u8, TypeCase }{
        .{ "make", type_cases[0] }, .{ "makeResult", type_cases[2] },
    };
    inline for (.{
        .{ false, "pub const {s} = fn () {s};", anon_ret },
        .{ true, "pub fn {s}() {s} {{ return first; }}", named_ret },
    }) |group| for (group[2]) |item| {
        const name, const case = if (group[0]) item else .{ item[1], item };
        const src = try std.fmt.allocPrintSentinel(alloc, group[1], .{ name, case[3] }, 0);
        defer alloc.free(src);
        const decl: zast.FunctionDeclaration = .{
            .return_type = case[2],
            .body = .{ .statements = if (group[0]) &ret_first else &.{} },
        };
        try checkFn(alloc, group[0], name, decl, src, &.{}, .{ case[4], case[5] });
    };
}

test "Expression.Precedence ordering is strictly monotonic and 64-bit size stays compact" {
    if (@sizeOf(usize) == 8) try testing.expectEqual(@as(usize, 40), @sizeOf(Expr));

    const expected_tiers = [_]Expr.Precedence{
        .control_flow,   .bool_or,     .bool_and, .comparison,  .bitwise, .shift,   .addition,
        .multiplication, .initializer, .prefix,   .type_prefix, .suffix,  .primary,
    };
    comptime {
        std.debug.assert(Expr.Precedence.lowest == .control_flow);
        std.debug.assert(
            std.mem.eql(Expr.Precedence, &expected_tiers, std.meta.tags(Expr.Precedence)),
        );
    }
    for (1..expected_tiers.len) |pos| {
        try testing.expect(@backingInt(expected_tiers[pos - 1]) < @backingInt(expected_tiers[pos]));
    }

    const empty_struct = comptime dsl.structOf(&.{});
    const tier_samples = comptime [_]struct { Expr, Expr.Precedence }{
        .{ dsl.ifExpr(lhs, mid, rhs), .control_flow },
        .{ bin(.bool_or, lhs, rhs), .bool_or },
        .{ bin(.bool_and, lhs, rhs), .bool_and },
        .{ bin(.equal_equal, lhs, rhs), .comparison },
        .{ bin(.bit_and, lhs, rhs), .bitwise },
        .{ bin(.@"orelse", lhs, rhs), .bitwise },
        .{ bin(.shl, lhs, rhs), .shift },
        .{ bin(.add, lhs, rhs), .addition },
        .{ bin(.mul, lhs, rhs), .multiplication },
        .{ bin(.merge_error_sets, lhs, rhs), .multiplication },
        .{ dsl.structInit(&lhs, &.{}, false), .initializer },
        .{ dsl.arrayInit(&lhs, &.{}, false), .initializer },
        .{ unr(.negation, lhs), .prefix },
        .{ unr(.address_of, lhs), .prefix },
        .{ unr(.@"try", lhs), .prefix },
        .{ optType(lhs), .type_prefix },
        .{ arrType(one, lhs, null), .type_prefix },
        .{ singlePtr(lhs, false), .type_prefix },
        .{ dsl.sliceType(lhs, false, null), .type_prefix },
        .{ errUnion(lhs, rhs), .type_prefix },
        .{ Expr.fromType(&empty_struct), .type_prefix },
        .{ field(lhs, "value"), .suffix },
        .{ callExpr(lhs, &.{}), .suffix },
        .{ one, .primary },
        .{ dsl.strLit("\"text\""), .primary },
        .{ .{ .char_literal = "'z'" }, .primary },
        .{ .{ .multiline_string_literal = &.{"line"} }, .primary },
        .{ .{ .error_value = "Failed" }, .primary },
        .{ .unreachable_literal, .primary },
        .{ val, .primary },
        .{ dsl.enumLit("ready"), .primary },
        .{ .{ .error_set_type = &.{"Failed"} }, .primary },
        .{ dsl.builtinCall("@This", &.{}), .primary },
        .{ dsl.structInit(null, &.{}, false), .primary },
        .{ dsl.arrayInit(null, &.{}, false), .primary },
        .{ grouped(lhs), .primary },
    };

    var previous_rank: u8 = 0;
    for (tier_samples) |sample| {
        const actual_tier = sample[0].precedence();
        try testing.expectEqual(sample[1], actual_tier);
        const actual_rank = @backingInt(actual_tier);
        try testing.expect(actual_rank >= previous_rank);
        previous_rank = actual_rank;
    }
    try testing.expectEqual(@backingInt(Expr.Precedence.primary), previous_rank);
}

test "generated operator smoke module compiles and evaluates precedence accurately" {
    const smoke = generated_smoke;
    try testing.expectEqual(@as(i64, 8), smoke.subRight(10, 4, 2));
    try testing.expectEqual(@as(i64, 4), smoke.subLeft(10, 4, 2));
    try testing.expect(smoke.subRight(10, 4, 2) != smoke.subLeft(10, 4, 2));
    try testing.expectEqual(@as(i64, 4), smoke.subRight(1, 5, 8));

    try testing.expectEqual(@as(i64, 27), smoke.mulGroupedAdd(3, 4, 5));
    try testing.expectEqual(@as(i64, 17), smoke.mulThenAdd(3, 4, 5));
    try testing.expect(smoke.mulGroupedAdd(3, 4, 5) != smoke.mulThenAdd(3, 4, 5));

    try testing.expectEqual(@as(u64, 17), smoke.addShifted(1, 2, 3));
    try testing.expectEqual(@as(u64, 24), smoke.shiftedSum(1, 2, 3));
    try testing.expect(smoke.addShifted(1, 2, 3) != smoke.shiftedSum(1, 2, 3));

    try testing.expectEqual(false, smoke.andOrGuard(false, true, true));
    try testing.expectEqual(true, smoke.andOrGuard(true, false, true));
    try testing.expectEqual(false, smoke.andOrGuard(true, false, false));

    const wrap_negated = smoke.wrapNegatedSum(3, 4);
    try testing.expectEqual(@as(u32, 0) -% 7, wrap_negated);
    try testing.expect(wrap_negated != (-%@as(u32, 3)) +% 4);
    try testing.expectEqual(std.math.maxInt(u32), smoke.wrapNegatedSum(std.math.maxInt(u32), 2));
    try testing.expectEqual(@as(u32, 0), smoke.wrapNegatedSum(0, 0));

    try testing.expectEqual(@as(u32, 0x0000_00f3), smoke.bitwiseMix(0x0f, 0x33, 0xffff_ff0f));
    try testing.expectEqual(@as(u32, 0b1001), smoke.bitwiseMix(0b1100, 0b1010, ~@as(u32, 0b0001)));

    try testing.expectEqual(true, smoke.nestedEqual(7, 7, true));
    try testing.expectEqual(false, smoke.nestedEqual(7, 7, false));
    try testing.expectEqual(true, smoke.nestedEqual(7, 8, false));
    try testing.expectEqual(false, smoke.nestedEqual(7, 8, true));

    try testing.expectEqual(@as(u64, 2), smoke.remainderOp(17, 5));
    try testing.expectEqual(@as(u64, 0), smoke.remainderOp(20, 5));
}

fn basicTypeAllocationScenario(alloc: Allocator) !void {
    var ctx = try AstContext.init(alloc);
    defer ctx.deinit(alloc);
    _ = try ctx.emitChild(alloc, .node, optional_u32);
    _ = try ctx.emitChild(alloc, .node, comptime optType(singlePtr(u32_ty, true)));
    _ = try ctx.emitChild(alloc, .node, comptime unr(.address_of, dsl.ident("counter")));
}

fn compoundTypeAllocationScenario(alloc: Allocator) !void {
    const compound_type = comptime type_blk: {
        const many_ptr = dsl.ptrType(.{
            .kind = .{ .many = dsl.ref(zero) },
            .child_type = dsl.ref(arrType(four, u8_ty, zero)),
            .alignment = dsl.ref(four),
            .is_const = true,
            .is_volatile = true,
            .is_allowzero = true,
        });
        const ptr_slice = dsl.ptrType(.{
            .kind = .{ .slice = dsl.ref(zero) },
            .child_type = dsl.ref(many_ptr),
            .alignment = dsl.ref(four),
        });
        const err_set: Expr = .{ .error_set_type = &.{ "InvalidData", "@\"error\"" } };
        break :type_blk errUnion(err_set, ptr_slice);
    };
    try helpers.renderAndFree(alloc, Decl{ .value = compound_type }, "Generated", .public);
}

fn nestedCallAllocationScenario(alloc: Allocator) !void {
    const expr = comptime expr_blk: {
        const nested_call = callExpr(dsl.ident("build"), &.{ one, two, dsl.intLit("3") });
        const builtin = dsl.builtinCall("@TypeOf", &.{ nested_call, nested_call, nested_call });
        break :expr_blk callExpr(nested_call, &.{
            builtin,
            nested_call,
            dsl.builtinCall("@This", &.{}),
        });
    };
    const rendered = try helpers.renderDescription(alloc, Decl{ .value = expr });
    defer alloc.free(rendered);
    try helpers.expectFormattedSource(
        alloc,
        "pub const Generated = build(1, 2, 3)(" ++
            "@TypeOf(build(1, 2, 3), build(1, 2, 3), build(1, 2, 3)), build(1, 2, 3), @This());",
        rendered,
    );
}

fn nestedInitializerAllocationScenario(alloc: Allocator) !void {
    const outer = comptime init_blk: {
        const type_expr = dsl.ident("Values");
        const empty_init = dsl.structInit(null, &.{}, false);
        const elems = [_]Expr{ dsl.enumLit("unknown"), dsl.enumLit("string"), empty_init };
        const positional = dsl.arrayInit(dsl.ref(type_expr), &elems, false);
        const nested = dsl.structInit(dsl.ref(type_expr), &.{
            .{ .name = "first", .value = positional },
            .{ .name = "second", .value = dsl.arrayInit(null, &elems, false) },
            .{ .name = "third", .value = callExpr(type_expr, &elems) },
        }, true);
        break :init_blk dsl.structInit(null, &.{
            .{ .name = "nested", .value = nested },
            .{ .name = "positional", .value = positional },
            .{ .name = "empty", .value = empty_init },
        }, true);
    };
    const rendered = try helpers.renderDescription(alloc, Decl{ .value = outer });
    defer alloc.free(rendered);
    try helpers.expectFormattedSource(
        alloc,
        "pub const Generated = .{ .nested = Values{ .first = Values{ .unknown, .string, .{} }, " ++
            ".second = .{ .unknown, .string, .{} }, .third = Values(.unknown, .string, .{}), }, " ++
            ".positional = Values{ .unknown, .string, .{} }, .empty = .{}, };",
        rendered,
    );
}

fn accessAllocationScenario(alloc: Allocator) !void {
    const rhs_expr = comptime index(
        slice(deref(unwrap(maybe_id)), bin(.add, beg_id, one), end_id, zero),
        idx_id,
    );
    const stmt = comptime dsl.setStmt(trace_cell, rhs_expr);
    var owned = try helpers.emitOwnedDeclaration(
        alloc,
        zast.FunctionDeclaration{ .body = .{ .statements = &.{stmt} } },
        "apply",
        .public,
    );
    defer owned.deinit(alloc);
    try helpers.expectConstructedAst(
        alloc,
        &owned.tree,
        "pub fn apply() void { trace[row][col] = maybe.?.*[start + 1 .. end :0][index]; }",
    );
}

fn operatorAllocationScenario(alloc: Allocator) !void {
    const root_expr = comptime expr_blk: {
        const flag = dsl.ident("flag");
        const scaled = bin(.mul, dsl.ident("scale"), grouped(bin(.sub, lhs, bin(.sub, mid, rhs))));
        const shifted = bin(.shl, unr(.negation_wrap, scaled), mid);
        const mixed = bin(.bit_or, bin(.bit_and, shifted, lhs), unr(.bit_not, rhs));
        break :expr_blk bin(
            .bool_and,
            bin(.equal_equal, mixed, zero),
            bin(.bool_or, flag, unr(.bool_not, flag)),
        );
    };
    var owned = try emitValue(alloc, root_expr);
    defer owned.deinit(alloc);
    const expected: [:0]const u8 = "pub const Generated = " ++
        "(-%(scale * (lhs - (mid - rhs))) << mid & lhs) | ~rhs == 0 and (flag or !flag);";
    try helpers.expectConstructedAst(alloc, &owned.tree, expected);
}

test "type expression emission and rendering clean up allocation failures" {
    try helpers.checkAllocationFailures(basicTypeAllocationScenario, .{});
    try helpers.checkAllocationFailures(compoundTypeAllocationScenario, .{});
}

test "nested calls preserve contiguous argument ranges and clean up allocation failures" {
    try helpers.checkAllocationFailures(nestedCallAllocationScenario, .{});
}

test "nested initializers preserve contiguous child ranges and clean up allocation failures" {
    try helpers.checkAllocationFailures(nestedInitializerAllocationScenario, .{});
}

test "nested access, slice, deref, unwrap, and assignment clean up every allocation failure" {
    try helpers.checkAllocationFailures(accessAllocationScenario, .{});
}

test "deeply nested multi-tier operator emission cleans up every allocation failure" {
    try helpers.checkAllocationFailures(operatorAllocationScenario, .{});
}

test "float_literal and Literal.float emit, validate, and preserve 40-byte Expression size" {
    const alloc = testing.allocator;
    if (@sizeOf(usize) == 8) try comptime testing.expectEqual(@as(usize, 40), @sizeOf(Expr));

    // Direct spelling emission (decimal, exponent, hex float) with parser & AstGen parity.
    for ([_]struct { []const u8, [:0]const u8 }{
        .{ "0.0", "pub const value = 0.0;" },
        .{ "1.5", "pub const value = 1.5;" },
        .{ "1_000.25e-2", "pub const value = 1_000.25e-2;" },
        .{ "0x1.fp+3", "pub const value = 0x1.fp+3;" },
    }) |case| {
        try zast.Literal.validate(.float, case[0]);
        try zast.Literal.validate(.number, case[0]);
        try testing.expectError(error.InvalidLiteral, zast.Literal.validate(.integer, case[0]));
        const decl: zast.Declaration = .{ .value = .{ .float_literal = case[0] } };
        var owned = try helpers.emitOwnedDeclaration(alloc, decl, "value", .public);
        defer owned.deinit(alloc);
        try helpers.expectConstructedAst(alloc, &owned.tree, case[1]);
        try helpers.expectAstGenCleanTree(alloc, owned.tree);
    }

    // Invalid spellings rejected by Literal.validate(.float, ...).
    for ([_][]const u8{ "", "42", "0xff", "-1.5", "+1.5", "1.", "01.5", "nan", "inf" }) |bad| {
        try testing.expectError(error.InvalidLiteral, zast.Literal.validate(.float, bad));
    }

    // Literal.float across float widths, whole numbers, negative zero, extreme exponents, NaN/Inf.
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const mem = arena.allocator();
    const cases = .{
        .{ 0.0, "pub const value = 0.0;" },
        .{ -0.0, "pub const value = -0.0;" },
        .{ @as(f64, -0.0), "pub const value = -0.0;" },
        .{ @as(f16, 2.0), "pub const value = 2.0;" },
        .{ @as(f32, -0.25), "pub const value = -0.25;" },
        .{ @as(f64, 1.5), "pub const value = 1.5;" },
        .{ @as(f80, 3.5), "pub const value = 3.5;" },
        .{ @as(f128, 1e100), "pub const value = 1e100;" },
    };
    inline for (cases) |case| {
        const expr = try zast.Literal.float(mem, case[0]);
        const decl: zast.Declaration = .{ .value = expr };
        var owned = try helpers.emitOwnedDeclaration(alloc, decl, "value", .public);
        defer owned.deinit(alloc);
        try helpers.expectConstructedAst(alloc, &owned.tree, case[1]);
        try helpers.expectAstGenCleanTree(alloc, owned.tree);
    }

    // Extreme f128 max uses scientific fallback and parses back cleanly.
    const max_f128 = try zast.Literal.float(mem, std.math.floatMax(f128));
    try zast.Literal.validate(.float, max_f128.float_literal);
    try testing.expectEqual(
        std.math.floatMax(f128),
        try std.fmt.parseFloat(f128, max_f128.float_literal),
    );

    // Non-finite floats fail with zero allocation.
    var zero_alloc = testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    for ([_]f64{
        std.math.nan(f64),
        std.math.inf(f64),
        -std.math.inf(f64),
    }) |non_finite| {
        try testing.expectError(
            error.InvalidLiteral,
            zast.Literal.float(zero_alloc.allocator(), non_finite),
        );
    }
    try testing.expectEqual(@as(usize, 0), zero_alloc.alloc_index);
}

test "comptime static leaf and descriptor value helpers emit cleanly with zero allocations" {
    const alloc = testing.allocator;
    const Param = zast.FunctionDeclaration.Parameter;
    const Stmt = zast.Block.Statement;
    const Member = zast.Container.Member;

    const u8_ptr = Expr.identPtr("u8");
    const uint32_ty = Expr.ident("u32");
    const ret_val = Expr.intPtr(-7);
    const func_desc: zast.FunctionDeclaration = .{
        .parameters = &.{
            Param.comptimeTyped("T", Expr.ident("type")),
            Param.typed("items", Expr.constSliceOf(u8_ptr)),
            Param.anytypeParam("ctx"),
        },
        .return_type = Expr.ident("i32"),
        .body = .{ .statements = &.{
            Stmt.let("label", Expr.strPtr("hi\n")),
            Stmt.let("kind", Expr.tagPtr("ready")),
            Stmt.let("fail", &Expr.err("BadInput")),
            Stmt.assign(Expr.ident("_"), Expr.ident("label")),
            Stmt.ret(ret_val),
        } },
    };
    const box_ptr = Expr.PointerType.constSingle(u8_ptr);
    const mut_ptr = Expr.PointerType.single(u8_ptr);
    const mut_slice = Expr.PointerType.slice(u8_ptr);
    const record: zast.Container = .{
        .kind = .{ .@"struct" = .{} },
        .members = &.{
            Member.pubConst("limit", &.{ .type_expression = uint32_ty, .value = Expr.int(16) }),
            Member.pubConst("Mut", &.{ .value = Expr.ptrTo(u8_ptr) }),
            Member.pubConst("Ro", &.{ .value = Expr.constPtrTo(u8_ptr) }),
            Member.pubConst("Buf", &.{ .value = Expr.sliceOf(u8_ptr) }),
            Member.pubConst("Box", &.{ .value = .{ .pointer_type = &box_ptr } }),
            Member.pubConst("MutBox", &.{ .value = .{ .pointer_type = &mut_ptr } }),
            Member.pubConst("BufBox", &.{ .value = .{ .pointer_type = &mut_slice } }),
            .{ .function = .{ .name = "run", .declaration = &func_desc, .visibility = .public } },
        },
    };
    var owned = try helpers.emitOwnedDeclaration(alloc, record, "StaticDemo", .public);
    defer owned.deinit(alloc);
    try helpers.expectConstructedAst(
        alloc,
        &owned.tree,
        \\pub const StaticDemo = struct {
        \\    pub const limit: u32 = 16;
        \\    pub const Mut = *u8;
        \\    pub const Ro = *const u8;
        \\    pub const Buf = []u8;
        \\    pub const Box = *const u8;
        \\    pub const MutBox = *u8;
        \\    pub const BufBox = []u8;
        \\    pub fn run(comptime T: type, items: []const u8, ctx: anytype) i32 {
        \\        const label = "hi\n";
        \\        const kind = .ready;
        \\        const fail = error.BadInput;
        \\        _ = label;
        \\        return -7;
        \\    }
        \\};
        ,
    );
}

test "Expression.typeOf and typeOfPtr reflect Zig types at comptime with zero allocation" {
    const alloc = testing.allocator;
    const ErrSet = error{ Invalid, Missing };
    const LargeErrSet = error{
        Err00,
        Err01,
        Err02,
        Err03,
        Err04,
        Err05,
        Err06,
        Err07,
        Err08,
        Err09,
        Err10,
        Err11,
        Err12,
        Err13,
        Err14,
        Err15,
        Err16,
        Err17,
        Err18,
        Err19,
        Err20,
        Err21,
        Err22,
        Err23,
        Err24,
        Err25,
        Err26,
        Err27,
        Err28,
        Err29,
        Err30,
        Err31,
        Err32,
        Err33,
        Err34,
        Err35,
    };
    const cases = .{
        .{ void, "pub const T = void;" },
        .{ bool, "pub const T = bool;" },
        .{ u8, "pub const T = u8;" },
        .{ usize, "pub const T = usize;" },
        .{ f64, "pub const T = f64;" },
        .{ noreturn, "pub const T = noreturn;" },
        .{ type, "pub const T = type;" },
        .{ anyopaque, "pub const T = anyopaque;" },
        .{ *anyopaque, "pub const T = *anyopaque;" },
        .{ *const anyopaque, "pub const T = *const anyopaque;" },
        .{ ?u64, "pub const T = ?u64;" },
        .{ []const u8, "pub const T = []const u8;" },
        .{ [:0]const u8, "pub const T = [:0]const u8;" },
        .{ [*:0]const u8, "pub const T = [*:0]const u8;" },
        .{ [*c]const u8, "pub const T = [*c]const u8;" },
        .{ *const [3]u64, "pub const T = *const [3]u64;" },
        .{ [4:0]u8, "pub const T = [4:0]u8;" },
        .{ [2:-1]i8, "pub const T = [2:-1]i8;" },
        .{ [2:true]bool, "pub const T = [2:true]bool;" },
        .{ [2:null]?*u8, "pub const T = [2:null]?*u8;" },
        .{ []const []const ?u32, "pub const T = []const []const ?u32;" },
        .{ *allowzero align(8) volatile u32, "pub const T = *allowzero align(8) volatile u32;" },
        .{ anyerror!u32, "pub const T = anyerror!u32;" },
        .{ ErrSet![:0]const u8, "pub const T = error{ Invalid, Missing }![:0]const u8;" },
        .{
            LargeErrSet,
            "pub const T = error{ Err00, Err01, Err02, Err03, Err04, Err05, Err06, Err07, " ++
                "Err08, Err09, Err10, Err11, Err12, Err13, Err14, Err15, Err16, Err17, Err18, " ++
                "Err19, Err20, Err21, Err22, Err23, Err24, Err25, Err26, Err27, Err28, Err29, " ++
                "Err30, Err31, Err32, Err33, Err34, Err35 };",
        },
        .{ error{type}, "pub const T = error{ @\"type\" };" },
        .{ error{@"while"}, "pub const T = error{ @\"while\" };" },
        .{ error{_}, "pub const T = error{ @\"_\" };" },
        .{ error{@"a-b"}, "pub const T = error{ @\"a-b\" };" },
        .{
            *const fn (noalias *u32, ...) callconv(.c) void,
            "pub const T = *const fn (noalias *u32, ...) callconv(.c) void;",
        },
        .{
            *const fn (u32) callconv(.@"inline") u32,
            "pub const T = *const fn (u32) callconv(.@\"inline\") u32;",
        },
    };
    inline for (cases) |case| {
        const val_expr = comptime Expr.typeOf(case[0]);
        const ptr_expr = comptime Expr.typeOfPtr(case[0]);
        try testing.expectEqual(ptr_expr, comptime Expr.typeOfPtr(case[0]));
        const decl: Decl = .{ .value = val_expr };
        var owned = try helpers.emitOwnedDeclaration(alloc, decl, "T", .public);
        defer owned.deinit(alloc);
        try helpers.expectConstructedAst(alloc, &owned.tree, case[1]);
        try helpers.expectAstGenCleanTree(alloc, owned.tree);

        const ptr_decl: Decl = .{ .value = ptr_expr.* };
        var ptr_owned = try helpers.emitOwnedDeclaration(alloc, ptr_decl, "T", .public);
        defer ptr_owned.deinit(alloc);
        try helpers.expectConstructedAst(alloc, &ptr_owned.tree, case[1]);
    }

    // Composing typeOfPtr into a static descriptor requires zero runtime allocation.
    const opt_bytes = comptime Expr{ .optional_type = Expr.typeOfPtr([]const u8) };
    try helpers.expectRenderedNamed(
        Decl{ .value = opt_bytes },
        "OptBytes",
        .public,
        "pub const OptBytes = ?[]const u8;",
    );
}
