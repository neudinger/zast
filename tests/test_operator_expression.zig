//! Binary and unary operator emission, precedence grouping, and compiled smoke tests.
//!
//! ## Coverage
//!
//! - Comptime-exhaustive tables for all 27 `BinaryOperator` and 5 `UnaryOperator`
//!   variants, verifying precedence, AST layouts, token tags, and `%` remainder fidelity.
//! - Legacy `.shift_left`, `.negate`, and `.address_of` parity with `.binary`/`.unary`.
//! - Precedence, associativity, comparison and bitwise left-grouping, unary stacking,
//!   spacing hazards, suffix and `TypeExpr` boundaries, floor behavior, and `.grouped`.
//! - All 4 `TypeExpr` annotation paths (`Declaration`, `Field`, `FunctionDeclaration.Parameter`,
//!   and function return types) plus local block declarations and ungrouped normal types.
//! - Monotonic `Expression.Precedence` ordering and `Precedence.lowest`.
//! - Runtime behavioral assertions against the compiled `generated_smoke` module.
//! - Deterministic allocation-failure cleanup (`resize_fail_index = 0`) over a deeply
//!   nested multi-tier operator tree.
//!
//! ## Running
//!
//! Run `zig build test` from `zast` via `test_all.zig`. Syntax tests isolate grammar and
//! grouping with intentionally unresolved identifiers; `generated_smoke` verifies
//! compiled runtime semantics separately.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const Token = std.zig.Token;
const zast = @import("zast");
const generated_smoke = @import("generated_smoke");
const helpers = @import("helpers.zig");
const AstContext = zast.AstContext;
const OwnedAst = AstContext.OwnedAst;
const Expression = zast.Expression;
const BinaryOperator = zast.BinaryOperator;
const UnaryOperator = zast.UnaryOperator;

const binary_cases = [_]struct {
    BinaryOperator,
    []const u8,
    Token.Tag,
    Ast.Node.Tag,
    Expression.Precedence,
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
};

const unary_cases = [_]struct { UnaryOperator, []const u8, Token.Tag, Ast.Node.Tag }{
    .{ .negation, "-", .minus, .negation },
    .{ .negation_wrap, "-%", .minus_percent, .negation_wrap },
    .{ .bool_not, "!", .bang, .bool_not },
    .{ .bit_not, "~", .tilde, .bit_not },
    .{ .address_of, "&", .ampersand, .address_of },
};

// Shared leaf and type expressions reused across syntax, precedence, and allocation tests.
const lhs: Expression = .{ .identifier = "lhs" };
const mid: Expression = .{ .identifier = "mid" };
const rhs: Expression = .{ .identifier = "rhs" };
const end: Expression = .{ .identifier = "end" };
const val: Expression = .{ .identifier = "val" };
const zero: Expression = .{ .integer_literal = "0" };
const one: Expression = .{ .integer_literal = "1" };
const four: Expression = .{ .integer_literal = "4" };
const byte_type: Expression = .{ .identifier = "u8" };
const int_type: Expression = .{ .identifier = "u32" };
const optional_u32: Expression = .{ .optional_type = &int_type };
const const_bytes: Expression = .{ .slice_type = .{ .child_type = &byte_type, .is_const = true } };
const try_get_type: Expression = .{ .@"try" = ref(.{ .call = .{ .callee = ident("getType") } }) };

fn assertExhaustiveEnumTable(comptime EnumType: type, comptime entries: anytype) void {
    var seen: std.EnumSet(EnumType) = .{};
    for (entries) |entry| {
        if (seen.contains(entry[0])) @compileError("duplicate tag: " ++ @tagName(entry[0]));
        seen.insert(entry[0]);
    }
    if (seen.count() != std.meta.tags(EnumType).len) @compileError(@typeName(EnumType));
}

fn ref(comptime expr: Expression) *const Expression {
    const Holder = struct {
        const node = expr;
    };
    return &Holder.node;
}

fn ident(comptime name: []const u8) *const Expression {
    return ref(.{ .identifier = name });
}

fn binary(
    comptime operator: BinaryOperator,
    comptime left_expr: *const Expression,
    comptime right_expr: *const Expression,
) *const Expression {
    return ref(.{ .binary = .{ .operator = operator, .left = left_expr, .right = right_expr } });
}

fn unary(comptime operator: UnaryOperator, comptime operand: *const Expression) *const Expression {
    return ref(.{ .unary = .{ .operator = operator, .operand = operand } });
}

fn grouped(comptime operand: *const Expression) *const Expression {
    return ref(.{ .grouped = operand });
}

fn shift(
    comptime left_expr: *const Expression,
    comptime right_expr: *const Expression,
) *const Expression {
    return ref(.{ .shift_left = .{ .left = left_expr, .right = right_expr } });
}

fn emitNamedTree(allocator: Allocator, description: anytype, name: []const u8) !OwnedAst {
    var context = try AstContext.init(allocator);
    defer context.deinit(allocator);
    try context.emitChecked(allocator, description, name, .public);
    return context.finishOwned(allocator);
}

fn emitValueTree(allocator: Allocator, expr: Expression) !OwnedAst {
    return emitNamedTree(allocator, zast.Declaration{ .value = expr }, "Generated");
}

fn rootInitNode(tree: *const Ast) Ast.Node.Index {
    return tree.fullVarDecl(tree.rootDecls()[0]).?.ast.init_node.unwrap().?;
}

fn expectGenerated(allocator: Allocator, tree: *const Ast, expected_expr: []const u8) !void {
    const source = try std.fmt.allocPrintSentinel(
        allocator,
        "pub const Generated = {s};",
        .{expected_expr},
        0,
    );
    defer allocator.free(source);
    try helpers.expectConstructedAst(allocator, tree, source);
}

fn expectConstructedExpression(allocator: Allocator, expr: Expression, expected: []const u8) !void {
    errdefer std.debug.print("Operator ({s}): {s}\n", .{ @tagName(expr), expected });
    var owned = try emitValueTree(allocator, expr);
    defer owned.deinit(allocator);
    try expectGenerated(allocator, &owned.tree, expected);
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

fn verifyOp(allocator: Allocator, expr: Expression, case: anytype, expected: []const u8) !OwnedAst {
    var context = try AstContext.init(allocator);
    defer context.deinit(allocator);
    try context.emitChecked(allocator, zast.Declaration{ .value = expr }, "Generated", .public);
    try testing.expectEqual(@as(usize, 0), context.extra_data.items.len);

    var owned = try context.finishOwned(allocator);
    errdefer owned.deinit(allocator);
    const tree = &owned.tree;

    const expr_node = rootInitNode(tree);
    try testing.expectEqual(case[3], tree.nodeTag(expr_node));
    const main_token = tree.nodeMainToken(expr_node);
    try testing.expectEqual(case[2], tree.tokenTag(main_token));
    try testing.expectEqualStrings(case[1], tree.tokenSlice(main_token));
    try expectGenerated(allocator, tree, expected);
    return owned;
}

test "binary operator table covers every Zig 0.17.0 operator and AST layout" {
    comptime {
        std.debug.assert(zast.BinaryOperator == Expression.BinaryOperator);
        std.debug.assert(std.meta.tags(BinaryOperator).len == 27);
        assertExhaustiveEnumTable(BinaryOperator, binary_cases);
    }

    const allocator = testing.allocator;
    const left_value: Expression = .{ .identifier = "left_value" };
    const right_value: Expression = .{ .identifier = "right_value" };

    for (binary_cases) |case| {
        const operator, const symbol, _, _, const expected_prec = case;
        errdefer std.debug.print("Binary operator: {s}\n", .{@tagName(operator)});
        try testing.expectEqual(expected_prec, operator.precedence());

        const expr: Expression = .{
            .binary = .{ .operator = operator, .left = &left_value, .right = &right_value },
        };
        try testing.expectEqual(expected_prec, expr.precedence());

        const expected = try std.fmt.allocPrint(allocator, "left_value {s} right_value", .{symbol});
        defer allocator.free(expected);
        var owned = try verifyOp(allocator, expr, case, expected);
        defer owned.deinit(allocator);
        const tree = &owned.tree;

        const lhs_node, const rhs_node = tree.nodeData(rootInitNode(tree)).node_and_node;
        try testing.expect(lhs_node != rhs_node);
        try testing.expectEqual(.identifier, tree.nodeTag(lhs_node));
        try testing.expectEqual(.identifier, tree.nodeTag(rhs_node));
        try testing.expectEqualStrings("left_value", tree.tokenSlice(tree.nodeMainToken(lhs_node)));
        const rhs_text = tree.tokenSlice(tree.nodeMainToken(rhs_node));
        try testing.expectEqualStrings("right_value", rhs_text);

        if (operator == .mod) {
            const rendered = try owned.renderAlloc(allocator);
            defer allocator.free(rendered);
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
        std.debug.assert(zast.UnaryOperator == Expression.UnaryOperator);
        std.debug.assert(std.meta.tags(UnaryOperator).len == 5);
        assertExhaustiveEnumTable(UnaryOperator, unary_cases);
    }

    const allocator = testing.allocator;
    const operand: Expression = .{ .identifier = "operand" };

    for (unary_cases) |case| {
        errdefer std.debug.print("Unary operator: {s}\n", .{@tagName(case[0])});
        const expr: Expression = .{ .unary = .{ .operator = case[0], .operand = &operand } };
        try testing.expectEqual(Expression.Precedence.prefix, expr.precedence());

        const expected = try std.fmt.allocPrint(allocator, "{s}operand", .{case[1]});
        defer allocator.free(expected);
        var owned = try verifyOp(allocator, expr, case, expected);
        defer owned.deinit(allocator);
        const tree = &owned.tree;

        const child_node = tree.nodeData(rootInitNode(tree)).node;
        try testing.expectEqual(.identifier, tree.nodeTag(child_node));
        try testing.expectEqualStrings("operand", tree.tokenSlice(tree.nodeMainToken(child_node)));
    }
}

test "legacy operator shorthands match general binary and unary emission" {
    const allocator = testing.allocator;
    const opt_error = comptime ref(.{ .optional_type = ident("ReadError") });
    const decode_call = comptime ref(.{ .call = .{ .callee = ident("decode") } });
    const try_decode = comptime ref(.{ .@"try" = decode_call });
    const count_ref = comptime ref(.{
        .field_access = .{ .base = ident("reading"), .name = "count" },
    });
    const options_init = comptime ref(.{ .struct_init = .{ .type_expression = ident("Options") } });
    const bytes_arg = [_]Expression{.{ .identifier = "bytes" }};

    const parity_cases = [_]struct { Expression, Expression, []const u8 }{
        .{
            .{ .negate = shift(&one, &four) },
            unary(.negation, binary(.shl, &one, &four)).*,
            "-(1 << 4)",
        },
        .{
            shift(&lhs, shift(&mid, &rhs)).*,
            binary(.shl, &lhs, binary(.shl, &mid, &rhs)).*,
            "lhs << (mid << rhs)",
        },
        .{
            shift(shift(&lhs, &mid), &rhs).*,
            binary(.shl, binary(.shl, &lhs, &mid), &rhs).*,
            "lhs << mid << rhs",
        },
        .{
            .{ .call = .{ .callee = shift(ident("read"), &one), .arguments = &bytes_arg } },
            .{ .call = .{ .callee = binary(.shl, ident("read"), &one), .arguments = &bytes_arg } },
            "(read << 1)(bytes)",
        },
        .{
            .{ .error_union_type = .{
                .error_set = opt_error,
                .payload_type = shift(&byte_type, &four),
            } },
            .{ .error_union_type = .{
                .error_set = opt_error,
                .payload_type = binary(.shl, &byte_type, &four),
            } },
            "(?ReadError)!(u8 << 4)",
        },
        .{ .{ .negate = try_decode }, unary(.negation, try_decode).*, "-try decode()" },
        .{ .{ .address_of = count_ref }, unary(.address_of, count_ref).*, "&reading.count" },
        .{ .{ .address_of = options_init }, unary(.address_of, options_init).*, "&(Options{})" },
    };

    for (parity_cases) |case| {
        const legacy_expr, const general_expr, const expected_expr = case;
        errdefer std.debug.print("Parity case: {s}\n", .{expected_expr});
        try testing.expectEqual(legacy_expr.precedence(), general_expr.precedence());

        var legacy_owned = try emitValueTree(allocator, legacy_expr);
        defer legacy_owned.deinit(allocator);
        var general_owned = try emitValueTree(allocator, general_expr);
        defer general_owned.deinit(allocator);

        try expectGenerated(allocator, &legacy_owned.tree, expected_expr);
        try expectGenerated(allocator, &general_owned.tree, expected_expr);
        try testing.expectEqualSlices(
            Token.Tag,
            legacy_owned.tree.tokens.items(.tag),
            general_owned.tree.tokens.items(.tag),
        );
        try helpers.compareNormalizedAst(allocator, &legacy_owned.tree, &general_owned.tree);

        const legacy_rendered = try legacy_owned.renderAlloc(allocator);
        defer allocator.free(legacy_rendered);
        const general_rendered = try general_owned.renderAlloc(allocator);
        defer allocator.free(general_rendered);
        try testing.expectEqualStrings(legacy_rendered, general_rendered);
    }
}

test "binary precedence, associativity, comparison, and bitwise grouping preserve ASTs" {
    const allocator = testing.allocator;
    const err_one = comptime ident("ErrorFirst");
    const err_two = comptime ident("ErrorSecond");
    const err_three = comptime ident("ErrorThird");
    const add_lhs_mid = comptime binary(.add, &lhs, &mid);
    const sub_right = comptime binary(.sub, &lhs, binary(.sub, &mid, &rhs));
    const sub_left = comptime binary(.sub, binary(.sub, &lhs, &mid), &rhs);
    const sub_grouped = comptime binary(.sub, grouped(binary(.sub, &lhs, &mid)), &rhs);
    const le_lhs_mid = comptime binary(.less_or_equal, &lhs, &mid);
    const ge_rhs_end = comptime binary(.greater_or_equal, &rhs, &end);

    const cases = [_]struct { *const Expression, []const u8 }{
        .{ sub_right, "lhs - (mid - rhs)" },
        .{ sub_left, "lhs - mid - rhs" },
        .{ sub_grouped, "(lhs - mid) - rhs" },
        .{ binary(.sub, &lhs, binary(.add, &mid, &rhs)), "lhs - (mid + rhs)" },
        .{ binary(.add, &lhs, binary(.sub, &mid, &rhs)), "lhs + (mid - rhs)" },
        .{ binary(.sub, add_lhs_mid, &rhs), "lhs + mid - rhs" },
        .{ binary(.add, &lhs, binary(.add, &mid, &rhs)), "lhs + (mid + rhs)" },
        .{ binary(.div, &lhs, binary(.mul, &mid, &rhs)), "lhs / (mid * rhs)" },
        .{ binary(.div, binary(.mul, &lhs, &mid), &rhs), "lhs * mid / rhs" },
        .{ binary(.mod, &lhs, binary(.mul, &mid, &rhs)), "lhs % (mid * rhs)" },
        .{ binary(.sub_wrap, &lhs, binary(.sub_wrap, &mid, &rhs)), "lhs -% (mid -% rhs)" },
        .{ binary(.mul, &lhs, binary(.add, &mid, &rhs)), "lhs * (mid + rhs)" },
        .{ binary(.add, binary(.mul, &lhs, &mid), &rhs), "lhs * mid + rhs" },
        .{ binary(.shl, add_lhs_mid, &rhs), "lhs + mid << rhs" },
        .{ binary(.shl, grouped(add_lhs_mid), &rhs), "(lhs + mid) << rhs" },
        .{ binary(.add, &lhs, binary(.shl, &mid, &rhs)), "lhs + (mid << rhs)" },
        .{ binary(.shl, binary(.shl, &lhs, &mid), &rhs), "lhs << mid << rhs" },
        .{ binary(.bool_and, &lhs, binary(.bool_or, &mid, &rhs)), "lhs and (mid or rhs)" },
        .{ binary(.bool_and, binary(.bool_or, &lhs, &mid), &rhs), "(lhs or mid) and rhs" },
        .{ binary(.bool_or, binary(.bool_and, &lhs, &mid), &rhs), "lhs and mid or rhs" },
        .{
            binary(.bool_and, binary(.equal_equal, &lhs, &mid), binary(.bang_equal, &rhs, &end)),
            "lhs == mid and rhs != end",
        },
        .{ binary(.equal_equal, binary(.equal_equal, &lhs, &mid), &rhs), "(lhs == mid) == rhs" },
        .{ binary(.equal_equal, &lhs, binary(.equal_equal, &mid, &rhs)), "lhs == (mid == rhs)" },
        .{ binary(.less_than, binary(.less_than, &lhs, &mid), &rhs), "(lhs < mid) < rhs" },
        .{ binary(.bang_equal, le_lhs_mid, ge_rhs_end), "(lhs <= mid) != (rhs >= end)" },
        .{ binary(.bit_or, binary(.bit_and, &lhs, &mid), &rhs), "(lhs & mid) | rhs" },
        .{ binary(.bit_xor, binary(.bit_and, &lhs, &mid), &rhs), "(lhs & mid) ^ rhs" },
        .{ binary(.bit_and, &lhs, binary(.bit_or, &mid, &rhs)), "lhs & (mid | rhs)" },
        .{ binary(.bit_and, binary(.bit_and, &lhs, &mid), &rhs), "lhs & mid & rhs" },
        .{ binary(.bit_or, binary(.bit_or, &lhs, &mid), &rhs), "lhs | mid | rhs" },
        .{ binary(.bit_xor, binary(.bit_xor, &lhs, &mid), &rhs), "lhs ^ mid ^ rhs" },
        .{ binary(.equal_equal, binary(.bit_and, &val, &one), &zero), "val & 1 == 0" },
        .{ binary(.bit_and, &val, binary(.equal_equal, &one, &zero)), "val & (1 == 0)" },
        .{ binary(.array_cat, binary(.array_cat, &lhs, &mid), &rhs), "lhs ++ mid ++ rhs" },
        .{ binary(.array_cat, &lhs, binary(.array_cat, &mid, &rhs)), "lhs ++ (mid ++ rhs)" },
        .{
            binary(.merge_error_sets, binary(.merge_error_sets, err_one, err_two), err_three),
            "ErrorFirst || ErrorSecond || ErrorThird",
        },
        .{
            binary(.merge_error_sets, err_one, binary(.merge_error_sets, err_two, err_three)),
            "ErrorFirst || (ErrorSecond || ErrorThird)",
        },
    };
    for (cases) |case| try expectConstructedExpression(allocator, case[0].*, case[1]);

    var right_tree = try emitValueTree(allocator, sub_right.*);
    defer right_tree.deinit(allocator);
    var left_tree = try emitValueTree(allocator, sub_left.*);
    defer left_tree.deinit(allocator);
    var grouped_tree = try emitValueTree(allocator, sub_grouped.*);
    defer grouped_tree.deinit(allocator);

    _, const auto_grouped_rhs =
        right_tree.tree.nodeData(rootInitNode(&right_tree.tree)).node_and_node;
    try expectGroupedNode(&right_tree.tree, auto_grouped_rhs, .sub);
    try testing.expectError(
        error.AstMismatch,
        helpers.compareNormalizedAst(allocator, &right_tree.tree, &left_tree.tree),
    );
    try testing.expectError(
        error.AstMismatch,
        helpers.compareNormalizedAst(allocator, &grouped_tree.tree, &left_tree.tree),
    );
}

test "unary stacking, spacing hazards, suffix, type-prefix, floor, and grouping" {
    const allocator = testing.allocator;
    const add_lhs_mid = comptime binary(.add, &lhs, &mid);
    const bool_or_pair = comptime binary(.bool_or, &lhs, &rhs);
    const neg_val = comptime unary(.negation, &val);
    const not_val = comptime unary(.bool_not, &val);
    const not_item = comptime unary(.bool_not, ident("ItemType"));
    const addr_item = comptime unary(.address_of, ident("ItemType"));
    const read_err = comptime ident("ReadError");
    const options_init = comptime ref(.{ .struct_init = .{ .type_expression = ident("Options") } });
    const grouped_add = comptime grouped(binary(.add, &mid, &rhs));
    const inner_err = comptime ref(.{
        .error_union_type = .{ .error_set = read_err, .payload_type = &const_bytes },
    });

    const cases = [_]struct { Expression, []const u8 }{
        .{ unary(.negation, add_lhs_mid).*, "-(lhs + mid)" },
        .{ unary(.negation, binary(.add_wrap, &lhs, &mid)).*, "-(lhs +% mid)" },
        .{ unary(.bool_not, binary(.equal_equal, &lhs, &mid)).*, "!(lhs == mid)" },
        .{ unary(.bit_not, binary(.bit_or, &lhs, &mid)).*, "~(lhs | mid)" },
        .{ unary(.negation, not_val).*, "-!val" },
        .{ unary(.bit_not, neg_val).*, "~-val" },
        .{ unary(.negation_wrap, neg_val).*, "-%-val" },
        .{ unary(.bool_not, not_val).*, "!!val" },
        .{ unary(.bit_not, unary(.bit_not, &val)).*, "~~val" },
        .{ unary(.negation, neg_val).*, "--val" },
        .{ unary(.negation, unary(.negation_wrap, &val)).*, "--%val" },
        .{ unary(.address_of, unary(.address_of, &val)).*, "&&val" },
        .{ binary(.bit_and, &lhs, unary(.address_of, &rhs)).*, "lhs & &rhs" },
        .{ binary(.sub, &lhs, unary(.negation, &rhs)).*, "lhs - -rhs" },
        .{ binary(.sub, &lhs, unary(.negation_wrap, &rhs)).*, "lhs - -%rhs" },
        .{ .{ .field_access = .{ .base = add_lhs_mid, .name = "field" } }, "(lhs + mid).field" },
        .{ .{ .call = .{ .callee = add_lhs_mid } }, "(lhs + mid)()" },
        .{ .{ .field_access = .{ .base = neg_val, .name = "field" } }, "(-val).field" },
        .{ .{ .call = .{ .callee = neg_val } }, "(-val)()" },
        // All 6 internal TypeExpr child slots require `.type_prefix`, grouping `.prefix` operands.
        .{
            .{ .error_union_type = .{ .error_set = ident("ErrorSet"), .payload_type = not_item } },
            "ErrorSet!(!ItemType)",
        },
        .{ .{ .optional_type = neg_val }, "?(-val)" },
        .{ .{ .array_type = .{ .length = &four, .child_type = not_item } }, "[4](!ItemType)" },
        .{ .{ .pointer_type = .{ .child_type = not_item } }, "*(!ItemType)" },
        .{ .{ .slice_type = .{ .child_type = not_item } }, "[](!ItemType)" },
        .{ .{ .struct_init = .{ .type_expression = addr_item } }, "(&ItemType){}" },
        .{
            .{ .array_init = .{ .type_expression = addr_item, .elements = &.{one} } },
            "(&ItemType){ 1 }",
        },
        .{ .{ .struct_init = .{ .type_expression = &try_get_type } }, "(try getType()){}" },
        // Preserved `.type_prefix` and `.initializer` compositions, floor, and `.grouped`.
        .{ .{ .optional_type = &optional_u32 }, "??u32" },
        .{
            .{ .error_union_type = .{ .error_set = read_err, .payload_type = inner_err } },
            "ReadError!ReadError![]const u8",
        },
        .{ unary(.address_of, options_init).*, "&(Options{})" },
        .{ .{ .optional_type = options_init }, "?(Options{})" },
        .{
            .{ .error_union_type = .{
                .error_set = ref(.{ .optional_type = read_err }),
                .payload_type = binary(.shl, &byte_type, &four),
            } },
            "(?ReadError)!(u8 << 4)",
        },
        .{ bool_or_pair.*, "lhs or rhs" },
        .{ .{ .grouped = bool_or_pair }, "(lhs or rhs)" },
        .{ binary(.mul, &lhs, grouped_add).*, "lhs * (mid + rhs)" },
        .{ .{ .grouped = grouped(&val) }, "((val))" },
    };
    for (cases) |case| try expectConstructedExpression(allocator, case[0], case[1]);

    var floor_tree = try emitValueTree(allocator, bool_or_pair.*);
    defer floor_tree.deinit(allocator);
    try testing.expectEqual(.bool_or, floor_tree.tree.nodeTag(rootInitNode(&floor_tree.tree)));

    var explicit_group = try emitValueTree(allocator, .{ .grouped = bool_or_pair });
    defer explicit_group.deinit(allocator);
    try expectGroupedNode(&explicit_group.tree, rootInitNode(&explicit_group.tree), .bool_or);

    var mul_grouped = try emitValueTree(allocator, binary(.mul, &lhs, grouped_add).*);
    defer mul_grouped.deinit(allocator);
    _, const grouped_rhs = mul_grouped.tree.nodeData(rootInitNode(&mul_grouped.tree)).node_and_node;
    try expectGroupedNode(&mul_grouped.tree, grouped_rhs, .add);
}

test "TypeExpr annotation paths group lower-precedence operators and preserve normal types" {
    const allocator = testing.allocator;
    const merged_errors = binary(.merge_error_sets, ident("First"), ident("Second")).*;
    const not_item_type = unary(.bool_not, ident("ItemType")).*;
    const error_union_u32: Expression = .{
        .error_union_type = .{ .error_set = ident("ErrorSet"), .payload_type = &int_type },
    };
    const first_val: Expression = .{ .identifier = "first" };
    const item_val: Expression = .{ .identifier = "item" };

    // Shared 5-case table reused across Declaration, Field, Parameter, and Return paths.
    const TypeCase = struct { []const u8, []const u8, Expression, []const u8, Ast.Node.Tag, bool };
    const type_cases = [_]TypeCase{
        .{ "value", "Callback", merged_errors, "(First || Second)", .merge_error_sets, true },
        .{ "flagged", "NegReturn", not_item_type, "(!ItemType)", .bool_not, true },
        .{ "result", "ErrReturn", error_union_u32, "ErrorSet!u32", .error_union, false },
        .{ "maybe", "OptReturn", optional_u32, "?u32", .optional_type, false },
        .{ "bytes", "SliceReturn", const_bytes, "[]const u8", .ptr_type_aligned, false },
    };

    // Direct `Expression.emitTypeExpression` entry point.
    {
        var context = try AstContext.init(allocator);
        defer context.deinit(allocator);
        const grouped_node = try merged_errors.emitTypeExpression(allocator, &context);
        const plain_node = try optional_u32.emitTypeExpression(allocator, &context);
        const tags = context.nodes.items(.tag);
        try testing.expectEqual(.grouped_expression, tags[@backingInt(grouped_node)]);
        try testing.expectEqual(.optional_type, tags[@backingInt(plain_node)]);
    }

    // 1. Variable annotations (`Declaration.emit` and local `Block.Statement.declaration`).
    for (type_cases) |case| {
        const init_expr = if (std.mem.eql(u8, case[0], "flagged")) item_val else first_val;
        const decl: zast.Declaration = .{ .type_expression = case[2], .value = init_expr };
        var owned = try emitNamedTree(allocator, decl, case[0]);
        defer owned.deinit(allocator);
        const tree = &owned.tree;
        const expected = try std.fmt.allocPrintSentinel(
            allocator,
            "pub const {s}: {s} = {s};",
            .{ case[0], case[3], init_expr.identifier },
            0,
        );
        defer allocator.free(expected);
        try helpers.expectConstructedAst(allocator, tree, expected);
        const type_node = tree.fullVarDecl(tree.rootDecls()[0]).?.ast.type_node.unwrap().?;
        try expectTypeNode(tree, type_node, case[4], case[5]);
    }

    const local_fn: zast.FunctionDeclaration = .{
        .body = .{ .statements = &.{.{ .declaration = .{
            .name = "value",
            .declaration = .{ .type_expression = merged_errors, .value = first_val },
        } }} },
    };
    var local_owned = try emitNamedTree(allocator, local_fn, "localBinding");
    defer local_owned.deinit(allocator);
    try helpers.expectConstructedAst(
        allocator,
        &local_owned.tree,
        "pub fn localBinding() void { const value: (First || Second) = first; }",
    );
    _, const body_node = local_owned.tree.nodeData(local_owned.tree.rootDecls()[0]).node_and_node;
    var stmt_buf: [2]Ast.Node.Index = undefined;
    const local_stmts = local_owned.tree.blockStatements(&stmt_buf, body_node).?;
    const local_type = local_owned.tree.fullVarDecl(local_stmts[0]).?.ast.type_node.unwrap().?;
    try expectGroupedNode(&local_owned.tree, local_type, .merge_error_sets);

    // 2. Container fields (`Field.emit` in `StructDeclaration` and `UnionDeclaration`).
    var fields: [type_cases.len]zast.Field = undefined;
    var struct_members: [type_cases.len]zast.StructDeclaration.Member = undefined;
    for (type_cases, &fields, &struct_members) |case, *field_slot, *member_slot| {
        field_slot.* = .{ .name = case[0], .type_expression = case[2] };
        member_slot.* = .{ .field = field_slot.* };
    }
    var record_owned = try emitNamedTree(
        allocator,
        zast.StructDeclaration{ .members = &struct_members },
        "Record",
    );
    defer record_owned.deinit(allocator);
    var choice_owned = try emitNamedTree(
        allocator,
        zast.UnionDeclaration{ .tag_type = .inferred, .fields = &fields },
        "Choice",
    );
    defer choice_owned.deinit(allocator);

    const field_lines = "    value: (First || Second),\n    flagged: (!ItemType),\n" ++
        "    result: ErrorSet!u32,\n    maybe: ?u32,\n    bytes: []const u8,\n";
    for ([_]struct { *const Ast, [:0]const u8 }{
        .{ &record_owned.tree, "pub const Record = struct {\n" ++ field_lines ++ "};" },
        .{ &choice_owned.tree, "pub const Choice = union(enum) {\n" ++ field_lines ++ "};" },
    }) |entry| {
        const tree = entry[0];
        try helpers.expectConstructedAst(allocator, tree, entry[1]);
        var member_buf: [2]Ast.Node.Index = undefined;
        const members = tree.fullContainerDecl(&member_buf, rootInitNode(tree)).?.ast.members;
        for (members, type_cases) |member, case| {
            const field_type = tree.fullContainerField(member).?.ast.type_expr.unwrap().?;
            try expectTypeNode(tree, field_type, case[4], case[5]);
        }
    }

    // 3. Function parameters (`FunctionDeclaration.Parameter` in named and type forms).
    var proto_buf: [1]Ast.Node.Index = undefined;
    const param_specs = [_]struct {
        []const u8,
        bool,
        []const zast.FunctionDeclaration.Parameter,
        [:0]const u8,
        []const struct { Ast.Node.Tag, bool },
    }{
        .{
            "accept",
            false,
            &.{.{ .name = "value", .type_expression = merged_errors }},
            "pub fn accept(value: (First || Second)) void {}",
            &.{.{ .merge_error_sets, true }},
        },
        .{
            "Accept",
            true,
            &.{.{ .type_expression = merged_errors }},
            "pub const Accept = fn ((First || Second)) void;",
            &.{.{ .merge_error_sets, true }},
        },
        .{
            "acceptNormal",
            false,
            &.{
                .{ .name = "result", .type_expression = error_union_u32 },
                .{ .name = "maybe", .type_expression = optional_u32 },
                .{ .name = "bytes", .type_expression = const_bytes },
            },
            "pub fn acceptNormal(result: ErrorSet!u32, maybe: ?u32, bytes: []const u8) void {}",
            &.{
                .{ .error_union, false },
                .{ .optional_type, false },
                .{ .ptr_type_aligned, false },
            },
        },
    };
    for (param_specs) |spec| {
        const name, const is_type, const params_slice, const expected_src, const slots = spec;
        const func_decl: zast.FunctionDeclaration = .{ .parameters = params_slice };
        const type_decl: zast.Declaration = .{ .value = Expression.fromType(&func_decl) };
        var owned = if (is_type)
            try emitNamedTree(allocator, type_decl, name)
        else
            try emitNamedTree(allocator, func_decl, name);
        defer owned.deinit(allocator);
        const tree = &owned.tree;
        try helpers.expectConstructedAst(allocator, tree, expected_src);

        const proto_node = if (is_type)
            rootInitNode(tree)
        else
            tree.nodeData(tree.rootDecls()[0]).node_and_node[0];
        if (is_type) try testing.expectEqual(.fn_proto_simple, tree.nodeTag(proto_node));
        var iter = tree.fullFnProto(&proto_buf, proto_node).?.iterate(tree);
        for (slots) |slot| try expectTypeNode(tree, iter.next().?.type_expr.?, slot[0], slot[1]);
    }

    // 4. Function return types (`FunctionDeclaration.emitType` and `FunctionDeclaration.emit`).
    var return_specs: [type_cases.len + 3]struct { bool, []const u8, TypeCase } = undefined;
    for (type_cases, return_specs[0..type_cases.len]) |case, *slot| {
        slot.* = .{ false, case[1], case };
    }
    return_specs[type_cases.len] = .{
        false,
        "TryReturn",
        .{ "try_val", "TryReturn", try_get_type, "(try getType())", .@"try", true },
    };
    return_specs[type_cases.len + 1] = .{ true, "make", type_cases[0] };
    return_specs[type_cases.len + 2] = .{ true, "makeResult", type_cases[2] };
    const return_first = [_]zast.Block.Statement{.{ .return_value = first_val }};
    for (return_specs) |spec| {
        const is_named, const name, const case = spec;
        const func_decl: zast.FunctionDeclaration = .{
            .return_type = case[2],
            .body = .{ .statements = if (is_named) &return_first else &.{} },
        };
        const type_decl: zast.Declaration = .{ .value = Expression.fromType(&func_decl) };
        var owned = if (is_named)
            try emitNamedTree(allocator, func_decl, name)
        else
            try emitNamedTree(allocator, type_decl, name);
        defer owned.deinit(allocator);
        const tree = &owned.tree;
        const expected = if (is_named)
            try std.fmt.allocPrintSentinel(
                allocator,
                "pub fn {s}() {s} {{ return first; }}",
                .{ name, case[3] },
                0,
            )
        else
            try std.fmt.allocPrintSentinel(
                allocator,
                "pub const {s} = fn () {s};",
                .{ name, case[3] },
                0,
            );
        defer allocator.free(expected);
        try helpers.expectConstructedAst(allocator, tree, expected);

        const proto_node = if (is_named) proto_blk: {
            const decl_node = tree.rootDecls()[0];
            try testing.expectEqual(.fn_decl, tree.nodeTag(decl_node));
            break :proto_blk tree.nodeData(decl_node).node_and_node[0];
        } else rootInitNode(tree);
        try testing.expectEqual(.fn_proto_simple, tree.nodeTag(proto_node));
        const ret_node = tree.fullFnProto(&proto_buf, proto_node).?.ast.return_type.unwrap().?;
        try expectTypeNode(tree, ret_node, case[4], case[5]);
    }
}

test "Expression.Precedence ordering is strictly monotonic across all thirteen tiers" {
    const expected_tiers = [_]Expression.Precedence{
        .control_flow,
        .bool_or,
        .bool_and,
        .comparison,
        .bitwise,
        .shift,
        .addition,
        .multiplication,
        .initializer,
        .prefix,
        .type_prefix,
        .suffix,
        .primary,
    };
    comptime {
        std.debug.assert(Expression.Precedence.lowest == .control_flow);
        std.debug.assert(std.mem.eql(
            Expression.Precedence,
            &expected_tiers,
            std.meta.tags(Expression.Precedence),
        ));
    }
    for (1..expected_tiers.len) |index| {
        const prev_rank = @backingInt(expected_tiers[index - 1]);
        try testing.expect(prev_rank < @backingInt(expected_tiers[index]));
    }

    const empty_struct: zast.StructDeclaration = .{};
    const tier_samples = [_]struct { Expression, Expression.Precedence }{
        .{ .{ .@"if" = &.{
            .condition = &lhs,
            .then_expression = &mid,
            .else_expression = &rhs,
        } }, .control_flow },
        .{ binary(.bool_or, &lhs, &rhs).*, .bool_or },
        .{ binary(.bool_and, &lhs, &rhs).*, .bool_and },
        .{ binary(.equal_equal, &lhs, &rhs).*, .comparison },
        .{ binary(.bit_and, &lhs, &rhs).*, .bitwise },
        .{ binary(.shl, &lhs, &rhs).*, .shift },
        .{ .{ .shift_left = .{ .left = &lhs, .right = &rhs } }, .shift },
        .{ binary(.add, &lhs, &rhs).*, .addition },
        .{ binary(.mul, &lhs, &rhs).*, .multiplication },
        .{ binary(.merge_error_sets, &lhs, &rhs).*, .multiplication },
        .{ .{ .struct_init = .{ .type_expression = &lhs } }, .initializer },
        .{ .{ .array_init = .{ .type_expression = &lhs } }, .initializer },
        .{ unary(.negation, &lhs).*, .prefix },
        .{ .{ .negate = &lhs }, .prefix },
        .{ .{ .address_of = &lhs }, .prefix },
        .{ .{ .@"try" = &lhs }, .prefix },
        .{ .{ .optional_type = &lhs }, .type_prefix },
        .{ .{ .array_type = .{ .length = &one, .child_type = &lhs } }, .type_prefix },
        .{ .{ .pointer_type = .{ .child_type = &lhs } }, .type_prefix },
        .{ .{ .slice_type = .{ .child_type = &lhs } }, .type_prefix },
        .{ .{ .error_union_type = .{ .error_set = &lhs, .payload_type = &rhs } }, .type_prefix },
        .{ Expression.fromType(&empty_struct), .type_prefix },
        .{ .{ .field_access = .{ .base = &lhs, .name = "value" } }, .suffix },
        .{ .{ .call = .{ .callee = &lhs } }, .suffix },
        .{ one, .primary },
        .{ .{ .string_literal = "\"text\"" }, .primary },
        .{ .{ .char_literal = "'z'" }, .primary },
        .{ val, .primary },
        .{ .{ .enum_literal = "ready" }, .primary },
        .{ .{ .error_set_type = &.{"Failed"} }, .primary },
        .{ .{ .builtin_call = .{ .name = "@This" } }, .primary },
        .{ .{ .struct_init = .{} }, .primary },
        .{ .{ .array_init = .{} }, .primary },
        .{ .{ .grouped = &lhs }, .primary },
    };

    var previous_rank: u8 = 0;
    for (tier_samples) |sample| {
        const actual_tier = sample[0].precedence();
        try testing.expectEqual(sample[1], actual_tier);
        const actual_rank = @backingInt(actual_tier);
        try testing.expect(actual_rank >= previous_rank);
        previous_rank = actual_rank;
    }
    try testing.expectEqual(@backingInt(Expression.Precedence.primary), previous_rank);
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

fn operatorAllocationScenario(backing_allocator: Allocator) !void {
    // Force owned-slice fallbacks so every allocation site fails deterministically.
    var allocator_state = testing.FailingAllocator.init(
        backing_allocator,
        .{ .resize_fail_index = 0 },
    );
    const allocator = allocator_state.allocator();

    const flag = comptime ident("flag");
    const diff_right = comptime binary(.sub, &lhs, binary(.sub, &mid, &rhs));
    const scaled = comptime binary(.mul, ident("scale"), grouped(diff_right));
    const shifted = comptime binary(.shl, unary(.negation_wrap, scaled), &mid);
    const mixed = comptime binary(.bit_or, binary(.bit_and, shifted, &lhs), unary(.bit_not, &rhs));
    const root_expression = comptime binary(
        .bool_and,
        binary(.equal_equal, mixed, &zero),
        binary(.bool_or, flag, unary(.bool_not, flag)),
    );

    var owned = finished_blk: {
        var context = try AstContext.init(allocator);
        defer context.deinit(allocator);
        try context.emitChecked(
            allocator,
            zast.Declaration{ .value = root_expression.* },
            "Generated",
            .public,
        );
        break :finished_blk try context.finishOwned(allocator);
    };
    defer owned.deinit(allocator);

    const expected_source: [:0]const u8 = "pub const Generated = " ++
        "(-%(scale * (lhs - (mid - rhs))) << mid & lhs) | ~rhs == 0 " ++
        "and (flag or !flag);";
    try helpers.expectConstructedAst(allocator, &owned.tree, expected_source);
}

test "deeply nested multi-tier operator emission cleans up every allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, operatorAllocationScenario, .{});
}
