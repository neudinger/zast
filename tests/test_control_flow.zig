//! Statement termination and control-flow tests (`if`, `for`, `while`, `break`, `continue`).
//!
//! ## Coverage
//!
//! - Block trailing-semicolon selection (`.block_two`, `.block_two_semicolon`,
//!   `.block`, `.block_semicolon`) across 0, 1, 2, and 3+ statements ending in
//!   semicolon statements, nested blocks, and block- vs statement-bodied control flow.
//! - Exact Zig `0.17.0` AST tags, `main_token`, `Node.Data`, `extra_data`, and
//!   `fullIf` / `fullFor` / `fullWhile` fields for every compact and full layout.
//! - Value-producing `Expression.@"if"` precedence grouping across operators,
//!   suffix chains, nested branches, `else if` chains, all four `TypeExpr` slots,
//!   and all 11 assignment target/value positions.
//! - Dot-leading `ForInput.range` upper-bound grouping (`..(.expr)`).
//! - Pre-write `ControlFlowError` validation with untouched context state and
//!   `AstContext.emitChecked` preflight rejection without poisoning.
//! - Runtime behavioral assertions against the compiled `generated_smoke` module.
//! - Deterministic allocation-failure cleanup (`resize_fail_index = 0`).

const std = @import("std");
const testing = std.testing;
const Ast = std.zig.Ast;
const Token = std.zig.Token;
const zast = @import("zast");
const generated_smoke = @import("generated_smoke");
const helpers = @import("helpers.zig");
const AstContext = zast.AstContext;
const Block = zast.Block;
const ControlFlow = zast.ControlFlow;
const Declaration = zast.Declaration;
const Expression = zast.Expression;
const FunctionDeclaration = zast.FunctionDeclaration;

fn ref(comptime expr: Expression) *const Expression {
    const Holder = struct {
        const node = expr;
    };
    return &Holder.node;
}

fn ident(comptime name: []const u8) *const Expression {
    return ref(.{ .identifier = name });
}

fn stmtBody(comptime statement: Block.Statement) ControlFlow.Body {
    const Holder = struct {
        const item = statement;
    };
    return .{ .statement = &Holder.item };
}

fn exprBody(comptime expr: *const Expression) ControlFlow.Body {
    return stmtBody(.{ .expression = expr.* });
}

fn bin(
    comptime operator: zast.BinaryOperator,
    comptime left: *const Expression,
    comptime right: *const Expression,
) *const Expression {
    return ref(.{ .binary = .{ .operator = operator, .left = left, .right = right } });
}

fn unr(
    comptime operator: zast.UnaryOperator,
    comptime operand: *const Expression,
) *const Expression {
    return ref(.{ .unary = .{ .operator = operator, .operand = operand } });
}

fn callZero(comptime name: []const u8) *const Expression {
    return ref(.{ .call = .{ .callee = ident(name) } });
}

fn assignStmt(
    comptime target: *const Expression,
    comptime value: *const Expression,
) Block.Statement {
    return .{ .assignment = .{ .target = target.*, .value = value.* } };
}

fn ifExpr(
    comptime cond: *const Expression,
    comptime then_expr: *const Expression,
    comptime else_expr: *const Expression,
) *const Expression {
    return ref(.{ .@"if" = &.{
        .condition = cond,
        .then_expression = then_expr,
        .else_expression = else_expr,
    } });
}

fn itemsFor(
    body: ControlFlow.Body,
    else_body: ?ControlFlow.Body,
) Block.Statement {
    return .{ .@"for" = .{
        .inputs = &items_input,
        .captures = &item_cap,
        .body = body,
        .else_body = else_body,
    } };
}

fn makeFunc(statements: []const Block.Statement) FunctionDeclaration {
    return .{ .body = .{ .statements = statements } };
}

fn emitFunc(
    allocator: std.mem.Allocator,
    statements: []const Block.Statement,
) !AstContext.OwnedAst {
    var context = try AstContext.init(allocator);
    defer context.deinit(allocator);
    try context.emitChecked(allocator, makeFunc(statements), "run", .public);
    return context.finishOwned(allocator);
}

fn bodyNode(tree: *const Ast) Ast.Node.Index {
    return tree.nodeData(tree.rootDecls()[0]).node_and_node[1];
}

fn firstStatement(tree: *const Ast) Ast.Node.Index {
    var buffer: [2]Ast.Node.Index = undefined;
    return tree.blockStatements(&buffer, bodyNode(tree)).?[0];
}

fn expectSingle(
    allocator: std.mem.Allocator,
    statement: Block.Statement,
    expected_tag: Ast.Node.Tag,
    expected_body: []const u8,
) !AstContext.OwnedAst {
    var owned = try emitFunc(allocator, &.{statement});
    errdefer owned.deinit(allocator);
    try testing.expectEqual(expected_tag, owned.tree.nodeTag(firstStatement(&owned.tree)));
    const expected_source = try std.fmt.allocPrintSentinel(
        allocator,
        "pub fn run() void {{ {s} }}",
        .{expected_body},
        0,
    );
    defer allocator.free(expected_source);
    try helpers.expectConstructedAst(allocator, &owned.tree, expected_source);
    return owned;
}

fn expectNamed(
    allocator: std.mem.Allocator,
    description: anytype,
    name: []const u8,
    expected_source: [:0]const u8,
) !void {
    const rendered = try helpers.renderNamedDescription(allocator, description, name, .public);
    defer allocator.free(rendered);
    try helpers.expectFormattedSource(allocator, expected_source, rendered);
}

fn expectIdent(tree: *const Ast, node: Ast.Node.Index, expected: []const u8) !void {
    try testing.expectEqualStrings(expected, tree.tokenSlice(tree.nodeMainToken(node)));
}

const cond_id = ident("cond");
const alt_cond = ident("other");
const lhs_id = ident("left");
const rhs_id = ident("right");
const items_id = ident("items");
const second_id = ident("extra");
const third_id = ident("third");
const idx_id = ident("index");
const limit_id = ident("limit");
const val_id = ident("value");
const maybe_id = ident("maybe");
const res_id = ident("result");
const iter_id = ident("iter");
const flag_id = ident("flag");
const zero_lit = ref(.{ .integer_literal = "0" });
const one_lit = ref(.{ .integer_literal = "1" });
const two_lit = ref(.{ .integer_literal = "2" });
const eight_lit = ref(.{ .integer_literal = "8" });
const step_call = callZero("step");
const done_call = callZero("done");
const alt_call = callZero("fallback");

const step_block: Block = .{ .statements = &.{.{ .expression = step_call.* }} };
const alt_block: Block = .{ .statements = &.{.{ .expression = alt_call.* }} };
const done_block: Block = .{ .statements = &.{.{ .expression = done_call.* }} };
const step_body: ControlFlow.Body = .{ .block = step_block };
const alt_body: ControlFlow.Body = .{ .block = alt_block };
const done_body: ControlFlow.Body = .{ .block = done_block };
const step_expr_body = exprBody(step_call);
const alt_expr_body = exprBody(alt_call);
const noop_stmt: Block.Statement = .{ .expression = done_call.* };
const items_input = [_]ControlFlow.ForInput{.{ .expression = items_id.* }};
const item_cap = [_]ControlFlow.Capture{.{ .name = "item" }};
const idx_cap = [_]ControlFlow.Capture{.{ .name = "index" }};
const idx_step_cont: ControlFlow.ContinueExpression = .{
    .assignment = .{ .target = idx_id.*, .value = bin(.add, idx_id, one_lit).* },
};
const simple_if = ifExpr(cond_id, lhs_id, rhs_id);

test "block termination selects exact semicolon and inline variants for 0..3 statements" {
    const allocator = testing.allocator;

    var empty = try emitFunc(allocator, &.{});
    defer empty.deinit(allocator);
    try testing.expectEqual(Ast.Node.Tag.block_two, empty.tree.nodeTag(bodyNode(&empty.tree)));
    try helpers.expectConstructedAst(allocator, &empty.tree, "pub fn run() void {}");

    const cases = [_]struct { Block.Statement, bool, []const u8 }{
        .{ .{ .expression = step_call.* }, true, "step();" },
        .{ .{ .block = &step_block }, false, "{ step(); }" },
        .{
            .{ .@"if" = .{ .condition = cond_id, .then_body = step_body } },
            false,
            "if (cond) { step(); }",
        },
        .{
            .{ .@"if" = .{ .condition = cond_id, .then_body = step_expr_body } },
            true,
            "if (cond) step();",
        },
        .{
            .{ .@"if" = .{
                .condition = cond_id,
                .then_body = step_expr_body,
                .else_branch = .{ .body = alt_body },
            } },
            false,
            "if (cond) step() else { fallback(); }",
        },
        .{
            .{ .@"if" = .{
                .condition = cond_id,
                .then_body = step_body,
                .else_branch = .{ .body = alt_expr_body },
            } },
            true,
            "if (cond) { step(); } else fallback();",
        },
        .{ itemsFor(step_body, null), false, "for (items) |item| { step(); }" },
        .{ itemsFor(step_expr_body, null), true, "for (items) |item| step();" },
        .{
            .{ .@"while" = .{ .condition = cond_id, .body = step_body } },
            false,
            "while (cond) { step(); }",
        },
        .{
            .{ .@"while" = .{
                .condition = cond_id,
                .body = step_body,
                .else_branch = .{ .body = alt_expr_body },
            } },
            true,
            "while (cond) { step(); } else fallback();",
        },
    };
    const prefixes = [_][]const u8{ "", "done(); ", "done(); done(); " };

    for (cases) |case| {
        for (1..4) |count| {
            var statements: [3]Block.Statement = undefined;
            for (0..count - 1) |pos| statements[pos] = noop_stmt;
            statements[count - 1] = case[0];

            var owned = try emitFunc(allocator, statements[0..count]);
            defer owned.deinit(allocator);
            const expected_tag: Ast.Node.Tag = if (count <= 2)
                (if (case[1]) .block_two_semicolon else .block_two)
            else
                (if (case[1]) .block_semicolon else .block);
            try testing.expectEqual(expected_tag, owned.tree.nodeTag(bodyNode(&owned.tree)));

            const expected_source = try std.fmt.allocPrintSentinel(
                allocator,
                "pub fn run() void {{ {s}{s} }}",
                .{ prefixes[count - 1], case[2] },
                0,
            );
            defer allocator.free(expected_source);
            try helpers.expectConstructedAst(allocator, &owned.tree, expected_source);
        }
    }
}

test "if statements verify exact compact, full, capture, and else-if AST layouts" {
    const allocator = testing.allocator;

    // .if_simple with pointer payload capture and single-statement assignment body.
    {
        var owned = try expectSingle(
            allocator,
            .{ .@"if" = .{
                .condition = maybe_id,
                .payload_capture = .{ .name = "value", .by_pointer = true },
                .then_body = stmtBody(assignStmt(ref(.{ .deref = val_id }), one_lit)),
            } },
            .if_simple,
            "if (maybe) |*value| value.* = 1;",
        );
        defer owned.deinit(allocator);
        const if_node = firstStatement(&owned.tree);
        try testing.expectEqual(
            Token.Tag.keyword_if,
            owned.tree.tokenTag(owned.tree.nodeMainToken(if_node)),
        );
        const full = owned.tree.fullIf(if_node).?;
        try expectIdent(&owned.tree, full.ast.cond_expr, "maybe");
        try testing.expectEqual(Token.Tag.asterisk, owned.tree.tokenTag(full.payload_token.?));
        try testing.expectEqualStrings("value", owned.tree.tokenSlice(full.payload_token.? + 1));
        try testing.expectEqual(Ast.Node.OptionalIndex.none, full.ast.else_expr);
        try testing.expect(full.error_token == null);
    }

    // .@"if" with error-union payload + else |err| capture and unbraced statement branches.
    {
        var owned = try expectSingle(
            allocator,
            .{ .@"if" = .{
                .condition = res_id,
                .payload_capture = .{ .name = "value" },
                .then_body = stmtBody(assignStmt(lhs_id, val_id)),
                .else_branch = .{
                    .capture = "err",
                    .body = stmtBody(assignStmt(lhs_id, zero_lit)),
                },
            } },
            .@"if",
            "if (result) |value| left = value else |err| left = 0;",
        );
        defer owned.deinit(allocator);
        const full = owned.tree.fullIf(firstStatement(&owned.tree)).?;
        try testing.expectEqualStrings("value", owned.tree.tokenSlice(full.payload_token.?));
        try testing.expectEqualStrings("err", owned.tree.tokenSlice(full.error_token.?));
        try testing.expectEqual(Token.Tag.keyword_else, owned.tree.tokenTag(full.else_token));
    }

    // else-if chains (block tail vs return tail) and Body.statement(.block) before else.
    const chain_cases = [_]struct { Block.Statement, Ast.Node.Tag, []const u8 }{
        .{
            .{ .@"if" = .{
                .condition = cond_id,
                .then_body = step_body,
                .else_branch = .{ .body = stmtBody(.{ .@"if" = .{
                    .condition = alt_cond,
                    .then_body = alt_body,
                    .else_branch = .{ .body = done_body },
                } }) },
            } },
            .block_two,
            "if (cond) { step(); } else if (other) { fallback(); } else { done(); }",
        },
        .{
            .{ .@"if" = .{
                .condition = cond_id,
                .then_body = stmtBody(.{ .return_value = zero_lit.* }),
                .else_branch = .{ .body = stmtBody(.{ .@"if" = .{
                    .condition = alt_cond,
                    .then_body = stmtBody(.{ .return_value = one_lit.* }),
                    .else_branch = .{ .body = stmtBody(.{ .return_value = two_lit.* }) },
                } }) },
            } },
            .block_two_semicolon,
            "if (cond) return 0 else if (other) return 1 else return 2;",
        },
        .{
            .{ .@"if" = .{
                .condition = cond_id,
                .then_body = stmtBody(.{ .block = &step_block }),
                .else_branch = .{ .body = alt_body },
            } },
            .block_two,
            "if (cond) { step(); } else { fallback(); }",
        },
    };
    for (chain_cases) |case| {
        var owned = try expectSingle(allocator, case[0], .@"if", case[2]);
        defer owned.deinit(allocator);
        try testing.expectEqual(case[1], owned.tree.nodeTag(bodyNode(&owned.tree)));
    }
}

test "value if expressions group safely across operators, suffixes, nesting, and TypeExpr slots" {
    const allocator = testing.allocator;

    const captured_if = comptime ref(.{ .@"if" = &.{
        .condition = res_id,
        .payload_capture = .{ .name = "value", .by_pointer = true },
        .then_expression = ref(.{ .deref = val_id }),
        .else_capture = "err",
        .else_expression = zero_lit,
    } });
    const else_if_chain = comptime ifExpr(cond_id, zero_lit, ifExpr(alt_cond, one_lit, two_lit));
    const nested_then_if = comptime ifExpr(cond_id, ifExpr(alt_cond, zero_lit, one_lit), two_lit);

    const cases = [_]helpers.ExpressionCase{
        .{
            .expression = simple_if.*,
            .source = "pub const Generated = if (cond) left else right;",
        },
        .{
            .expression = captured_if.*,
            .source = "pub const Generated = if (result) |*value| value.* else |err| 0;",
        },
        .{
            .expression = else_if_chain.*,
            .source = "pub const Generated = if (cond) 0 else if (other) 1 else 2;",
        },
        .{
            .expression = nested_then_if.*,
            .source = "pub const Generated = if (cond) (if (other) 0 else 1) else 2;",
        },
        .{
            .expression = bin(.add, simple_if, one_lit).*,
            .source = "pub const Generated = (if (cond) left else right) + 1;",
        },
        .{
            .expression = bin(.add, one_lit, simple_if).*,
            .source = "pub const Generated = 1 + (if (cond) left else right);",
        },
        .{
            .expression = bin(.bool_or, simple_if, flag_id).*,
            .source = "pub const Generated = (if (cond) left else right) or flag;",
        },
        .{
            .expression = bin(.bool_or, flag_id, simple_if).*,
            .source = "pub const Generated = flag or (if (cond) left else right);",
        },
        .{
            .expression = unr(.negation, simple_if).*,
            .source = "pub const Generated = -(if (cond) left else right);",
        },
        .{
            .expression = unr(.bool_not, simple_if).*,
            .source = "pub const Generated = !(if (cond) left else right);",
        },
        .{
            .expression = unr(.@"try", simple_if).*,
            .source = "pub const Generated = try (if (cond) left else right);",
        },
        .{
            .expression = .{ .field_access = .{ .base = simple_if, .name = "value" } },
            .source = "pub const Generated = (if (cond) left else right).value;",
        },
        .{
            .expression = .{ .array_access = .{ .base = simple_if, .index = zero_lit } },
            .source = "pub const Generated = (if (cond) left else right)[0];",
        },
        .{
            .expression = .{ .deref = simple_if },
            .source = "pub const Generated = (if (cond) left else right).*;",
        },
        .{
            .expression = .{ .unwrap_optional = simple_if },
            .source = "pub const Generated = (if (cond) left else right).?;",
        },
        .{
            .expression = .{ .call = .{ .callee = simple_if, .arguments = &.{zero_lit.*} } },
            .source = "pub const Generated = (if (cond) left else right)(0);",
        },
        .{
            .expression = .{ .optional_type = simple_if },
            .source = "pub const Generated = ?(if (cond) left else right);",
        },
        .{
            .expression = .{ .pointer_type = .{ .child_type = simple_if } },
            .source = "pub const Generated = *(if (cond) left else right);",
        },
        .{
            .expression = .{ .array_type = .{ .length = eight_lit, .child_type = simple_if } },
            .source = "pub const Generated = [8](if (cond) left else right);",
        },
        .{
            .expression = .{ .grouped = simple_if },
            .source = "pub const Generated = (if (cond) left else right);",
        },
    };
    for (cases) |case| try case.expect(allocator);

    // All four external TypeExpr slots group value `if` via emitTypeExpression.
    try expectNamed(
        allocator,
        Declaration{ .type_expression = simple_if.*, .value = zero_lit.* },
        "slot",
        "pub const slot: (if (cond) left else right) = 0;",
    );
    try expectNamed(
        allocator,
        zast.Container{
            .kind = .{ .@"struct" = .{} },
            .members = &.{.{ .field = .{ .name = "slot", .type_expression = simple_if.* } }},
        },
        "Holder",
        "pub const Holder = struct { slot: (if (cond) left else right), };",
    );
    try expectNamed(
        allocator,
        FunctionDeclaration{
            .parameters = &.{.{ .name = "arg", .type_spec = .{ .explicit = simple_if.* } }},
            .return_type = simple_if.*,
        },
        "choose",
        "pub fn choose(arg: (if (cond) left else right)) (if (cond) left else right) {}",
    );
}

test "conditional assignment targets group across all statement and loop positions" {
    const allocator = testing.allocator;
    const flag_if = comptime ifExpr(flag_id, one_lit, two_lit);
    const chain_if = comptime ifExpr(cond_id, lhs_id, ifExpr(alt_cond, rhs_id, third_id));
    const capture_if = comptime ref(.{ .@"if" = &.{
        .condition = res_id,
        .payload_capture = .{ .name = "val" },
        .then_expression = ident("val"),
        .else_capture = "err",
        .else_expression = rhs_id,
    } });
    const cond_assign = comptime assignStmt(simple_if, eight_lit);
    const cond_body = comptime stmtBody(cond_assign);
    const cond_alt_body = comptime stmtBody(assignStmt(simple_if, two_lit));
    const cond_cont: ControlFlow.ContinueExpression = .{ .assignment = cond_assign.assignment };
    const rhs_cont: ControlFlow.ContinueExpression = .{
        .assignment = .{ .target = idx_id.*, .value = flag_if.* },
    };

    const cases = [_]struct { Block.Statement, Ast.Node.Tag, []const u8 }{
        .{ cond_assign, .assign, "(if (cond) left else right) = 8;" },
        .{
            .{ .@"if" = .{ .condition = alt_cond, .then_body = cond_body } },
            .if_simple,
            "if (other) (if (cond) left else right) = 8;",
        },
        .{
            .{ .@"if" = .{
                .condition = alt_cond,
                .then_body = cond_body,
                .else_branch = .{ .body = alt_body },
            } },
            .@"if",
            "if (other) (if (cond) left else right) = 8 else { fallback(); }",
        },
        .{
            .{ .@"if" = .{
                .condition = alt_cond,
                .then_body = step_body,
                .else_branch = .{ .body = cond_body },
            } },
            .@"if",
            "if (other) { step(); } else (if (cond) left else right) = 8;",
        },
        .{
            .{ .@"if" = .{
                .condition = alt_cond,
                .then_body = cond_body,
                .else_branch = .{ .body = cond_alt_body },
            } },
            .@"if",
            "if (other) (if (cond) left else right) = 8 else (if (cond) left else right) = 2;",
        },
        .{
            itemsFor(cond_body, null),
            .for_simple,
            "for (items) |item| (if (cond) left else right) = 8;",
        },
        .{
            itemsFor(cond_body, alt_body),
            .@"for",
            "for (items) |item| (if (cond) left else right) = 8 else { fallback(); }",
        },
        .{
            itemsFor(step_body, cond_body),
            .@"for",
            "for (items) |item| { step(); } else (if (cond) left else right) = 8;",
        },
        .{
            .{ .@"while" = .{ .condition = alt_cond, .body = cond_body } },
            .while_simple,
            "while (other) (if (cond) left else right) = 8;",
        },
        .{
            .{ .@"while" = .{
                .condition = alt_cond,
                .body = cond_body,
                .else_branch = .{ .body = alt_body },
            } },
            .@"while",
            "while (other) (if (cond) left else right) = 8 else { fallback(); }",
        },
        .{
            .{ .@"while" = .{
                .condition = alt_cond,
                .body = step_body,
                .else_branch = .{ .body = cond_body },
            } },
            .@"while",
            "while (other) { step(); } else (if (cond) left else right) = 8;",
        },
        .{
            .{ .@"while" = .{
                .condition = alt_cond,
                .continue_expression = &cond_cont,
                .body = step_body,
            } },
            .while_cont,
            "while (other) : ((if (cond) left else right) = 8) { step(); }",
        },
        .{
            assignStmt(chain_if, eight_lit),
            .assign,
            "(if (cond) left else if (other) right else third) = 8;",
        },
        .{
            assignStmt(capture_if, eight_lit),
            .assign,
            "(if (result) |val| val else |err| right) = 8;",
        },
        .{ assignStmt(lhs_id, flag_if), .assign, "left = if (flag) 1 else 2;" },
        .{
            .{ .@"while" = .{
                .condition = alt_cond,
                .continue_expression = &rhs_cont,
                .body = step_body,
            } },
            .while_cont,
            "while (other) : (index = if (flag) 1 else 2) { step(); }",
        },
    };

    for (cases) |case| {
        var owned = try expectSingle(allocator, case[0], case[1], case[2]);
        defer owned.deinit(allocator);
    }

    // Verify LHS is explicitly `.grouped_expression` while RHS value `if` stays ungrouped.
    var both_cond = try expectSingle(
        allocator,
        assignStmt(simple_if, flag_if),
        .assign,
        "(if (cond) left else right) = if (flag) 1 else 2;",
    );
    defer both_cond.deinit(allocator);
    const assign_pair = both_cond.tree.nodeData(firstStatement(&both_cond.tree)).node_and_node;
    try testing.expectEqual(
        Ast.Node.Tag.grouped_expression,
        both_cond.tree.nodeTag(assign_pair[0]),
    );
    try testing.expectEqual(Ast.Node.Tag.@"if", both_cond.tree.nodeTag(assign_pair[1]));
}

test "for and inline for verify compact, multi-input, range, pointer capture, and else layouts" {
    const allocator = testing.allocator;

    const inner_for: Block.Statement = .{ .@"for" = .{
        .inputs = &.{
            .{ .expression = items_id.* },
            .{ .range = .{ .start = zero_lit.*, .end = limit_id.* } },
        },
        .captures = &.{ .{ .name = "inner" }, .{ .name = "pos" } },
        .body = step_body,
    } };

    const ForCase = struct {
        stmt: Block.Statement,
        tag: Ast.Node.Tag,
        inputs_len: u31,
        expected: []const u8,
        is_inline: bool = false,
        has_else: bool = false,
        range_idx: ?usize = null,
        open_range: bool = false,
        semi_block: bool = false,
    };
    const cases = [_]ForCase{
        .{
            .stmt = itemsFor(step_body, null),
            .tag = .for_simple,
            .inputs_len = 1,
            .expected = "for (items) |item| { step(); }",
        },
        .{
            .stmt = .{ .@"for" = .{
                .is_inline = true,
                .inputs = &.{.{ .range = .{ .start = zero_lit.*, .end = eight_lit.* } }},
                .captures = &idx_cap,
                .body = step_body,
            } },
            .tag = .for_simple,
            .is_inline = true,
            .inputs_len = 1,
            .range_idx = 0,
            .expected = "inline for (0..8) |index| { step(); }",
        },
        .{
            .stmt = .{ .@"for" = .{
                .inputs = &.{
                    .{ .expression = items_id.* },
                    .{ .range = .{ .start = zero_lit.*, .end = null } },
                },
                .captures = &.{ .{ .name = "item", .by_pointer = true }, .{ .name = "index" } },
                .body = step_body,
            } },
            .tag = .@"for",
            .inputs_len = 2,
            .range_idx = 1,
            .open_range = true,
            .expected = "for (items, 0..) |*item, index| { step(); }",
        },
        .{
            .stmt = itemsFor(step_body, alt_body),
            .tag = .@"for",
            .inputs_len = 1,
            .has_else = true,
            .expected = "for (items) |item| { step(); } else { fallback(); }",
        },
        .{
            .stmt = .{ .@"for" = .{
                .is_inline = true,
                .inputs = &.{
                    .{ .expression = items_id.* },
                    .{ .expression = second_id.* },
                    .{ .range = .{ .start = zero_lit.*, .end = third_id.* } },
                },
                .captures = &.{
                    .{ .name = "first" },
                    .{ .name = "second", .by_pointer = true },
                    .{ .name = "index" },
                },
                .body = .{ .block = .{ .statements = &.{inner_for} } },
                .else_body = alt_expr_body,
            } },
            .tag = .@"for",
            .is_inline = true,
            .inputs_len = 3,
            .has_else = true,
            .range_idx = 2,
            .semi_block = true,
            .expected =
            \\inline for (items, extra, 0..third) |first, *second, index| {
            \\    for (items, 0..limit) |inner, pos| { step(); }
            \\} else fallback();
            ,
        },
    };

    for (cases) |case| {
        var owned = try expectSingle(allocator, case.stmt, case.tag, case.expected);
        defer owned.deinit(allocator);
        const loop_node = firstStatement(&owned.tree);
        const full = owned.tree.fullFor(loop_node).?;
        try testing.expectEqual(case.is_inline, full.inline_token != null);
        try testing.expectEqual(@as(usize, case.inputs_len), full.ast.inputs.len);
        try testing.expectEqual(case.has_else, full.ast.else_expr != .none);
        if (case.tag == .@"for") {
            _, const header = owned.tree.nodeData(loop_node).@"for";
            try testing.expectEqual(case.inputs_len, header.inputs);
            try testing.expectEqual(case.has_else, header.has_else);
        }
        if (case.range_idx) |pos| {
            const range_node = full.ast.inputs[pos];
            try testing.expectEqual(Ast.Node.Tag.for_range, owned.tree.nodeTag(range_node));
            _, const opt_end = owned.tree.nodeData(range_node).node_and_opt_node;
            try testing.expectEqual(case.open_range, opt_end == .none);
        }
        const block_tag: Ast.Node.Tag = if (case.semi_block) .block_two_semicolon else .block_two;
        try testing.expectEqual(block_tag, owned.tree.nodeTag(bodyNode(&owned.tree)));
    }
}

test "for range upper bounds group dot-leading expressions to avoid ellipsis collisions" {
    const allocator = testing.allocator;

    const struct_dot = comptime ref(.{ .struct_init = .{
        .fields = &.{.{ .name = "limit", .value = eight_lit.* }},
    } });
    const dot_field = comptime ref(.{ .field_access = .{ .base = struct_dot, .name = "limit" } });
    const dot_index = comptime ref(.{ .array_access = .{
        .base = ref(.{ .array_init = .{ .elements = &.{ one_lit.*, eight_lit.* } } }),
        .index = one_lit,
    } });

    const cases = [_]struct { Expression, []const u8 }{
        .{ .{ .enum_literal = "limit" }, "for (0..(.limit)) |index| { step(); }" },
        .{ dot_field.*, "for (0..(.{ .limit = 8 }.limit)) |index| { step(); }" },
        .{ dot_index.*, "for (0..(.{ 1, 8 }[1])) |index| { step(); }" },
        .{
            bin(.add, dot_field, one_lit).*,
            "for (0..(.{ .limit = 8 }.limit + 1)) |index| { step(); }",
        },
    };
    for (cases) |case| {
        var owned = try expectSingle(allocator, .{ .@"for" = .{
            .inputs = &.{.{ .range = .{ .start = zero_lit.*, .end = case[0] } }},
            .captures = &idx_cap,
            .body = step_body,
        } }, .for_simple, case[1]);
        owned.deinit(allocator);
    }
}

test "while and inline while verify simple, continue, capture, and else AST layouts" {
    const allocator = testing.allocator;
    const next_call = ref(.{
        .call = .{ .callee = ref(.{ .field_access = .{ .base = iter_id, .name = "next" } }) },
    });
    const done_cont: ControlFlow.ContinueExpression = .{ .expression = done_call.* };

    const WhileCase = struct {
        stmt: Block.Statement,
        tag: Ast.Node.Tag,
        expected: []const u8,
        is_inline: bool = false,
        has_cont: bool = false,
        has_else: bool = false,
        payload_ptr: bool = false,
        err_name: ?[]const u8 = null,
    };
    const cases = [_]WhileCase{
        .{
            .stmt = .{ .@"while" = .{
                .condition = next_call,
                .payload_capture = .{ .name = "item" },
                .body = step_body,
            } },
            .tag = .while_simple,
            .expected = "while (iter.next()) |item| { step(); }",
        },
        .{
            .stmt = .{ .@"while" = .{
                .condition = bin(.less_than, idx_id, limit_id),
                .continue_expression = &idx_step_cont,
                .body = step_body,
            } },
            .tag = .while_cont,
            .has_cont = true,
            .expected = "while (index < limit) : (index = index + 1) { step(); }",
        },
        .{
            .stmt = .{ .@"while" = .{
                .is_inline = true,
                .condition = cond_id,
                .continue_expression = &done_cont,
                .body = step_body,
            } },
            .tag = .while_cont,
            .is_inline = true,
            .has_cont = true,
            .expected = "inline while (cond) : (done()) { step(); }",
        },
        .{
            .stmt = .{ .@"while" = .{
                .condition = res_id,
                .payload_capture = .{ .name = "item", .by_pointer = true },
                .body = step_body,
                .else_branch = .{ .capture = "err", .body = alt_body },
            } },
            .tag = .@"while",
            .has_else = true,
            .payload_ptr = true,
            .err_name = "err",
            .expected = "while (result) |*item| { step(); } else |err| { fallback(); }",
        },
        .{
            .stmt = .{ .@"while" = .{
                .is_inline = true,
                .condition = bin(.less_than, idx_id, limit_id),
                .continue_expression = &idx_step_cont,
                .body = step_expr_body,
                .else_branch = .{ .body = alt_expr_body },
            } },
            .tag = .@"while",
            .is_inline = true,
            .has_cont = true,
            .has_else = true,
            .expected =
            \\inline while (index < limit) : (index = index + 1) step() else fallback();
            ,
        },
    };

    for (cases) |case| {
        var owned = try expectSingle(allocator, case.stmt, case.tag, case.expected);
        defer owned.deinit(allocator);
        const full = owned.tree.fullWhile(firstStatement(&owned.tree)).?;
        try testing.expectEqual(case.is_inline, full.inline_token != null);
        try testing.expectEqual(case.has_cont, full.ast.cont_expr != .none);
        try testing.expectEqual(case.has_else, full.ast.else_expr != .none);
        if (case.payload_ptr) {
            try testing.expectEqual(Token.Tag.asterisk, owned.tree.tokenTag(full.payload_token.?));
        }
        if (case.err_name) |name| {
            try testing.expectEqualStrings(name, owned.tree.tokenSlice(full.error_token.?));
        }
    }
}

test "break, continue, and nested control flow verify exact AST layouts" {
    const allocator = testing.allocator;

    var owned = try emitFunc(allocator, &.{
        .{ .@"break" = .{} },
        .{ .@"break" = .{ .value = val_id.* } },
        .{ .@"continue" = .{} },
    });
    defer owned.deinit(allocator);
    var buffer: [2]Ast.Node.Index = undefined;
    const stmts = owned.tree.blockStatements(&buffer, bodyNode(&owned.tree)).?;
    try testing.expectEqual(@as(usize, 3), stmts.len);
    for ([_]?[]const u8{ null, "value", null }, stmts) |expected_val, stmt_node| {
        const label, const target = owned.tree.nodeData(stmt_node).opt_token_and_opt_node;
        try testing.expectEqual(Ast.OptionalTokenIndex.none, label);
        if (expected_val) |name| {
            try expectIdent(&owned.tree, target.unwrap().?, name);
        } else {
            try testing.expectEqual(Ast.Node.OptionalIndex.none, target);
        }
    }
    try helpers.expectConstructedAst(
        allocator,
        &owned.tree,
        "pub fn run() void { break; break value; continue; }",
    );

    const nested_if: Block.Statement = .{ .@"if" = .{
        .condition = cond_id,
        .then_body = stmtBody(.{ .@"continue" = .{} }),
        .else_branch = .{ .body = stmtBody(.{ .@"break" = .{} }) },
    } };
    const nested_for = itemsFor(.{ .block = .{ .statements = &.{nested_if} } }, null);
    var nested = try expectSingle(
        allocator,
        .{ .@"while" = .{
            .condition = flag_id,
            .body = .{ .block = .{ .statements = &.{nested_for} } },
        } },
        .while_simple,
        "while (flag) { for (items) |item| { if (cond) continue else break; } }",
    );
    nested.deinit(allocator);
}

test "control-flow pre-write validation rejects invalid descriptors without mutating context" {
    const allocator = testing.allocator;
    const local_decl: Block.Statement = .{
        .declaration = .{ .name = "local", .declaration = .{ .value = one_lit.* } },
    };
    const inner_if: Block.Statement = .{
        .@"if" = .{ .condition = alt_cond, .then_body = step_body },
    };
    const inner_for = itemsFor(step_body, null);
    const inner_while: Block.Statement = .{
        .@"while" = .{ .condition = alt_cond, .body = step_body },
    };

    const cases = [_]struct { Block.Statement, zast.ControlFlowError }{
        .{
            .{ .@"for" = .{ .inputs = &.{}, .captures = &.{}, .body = step_body } },
            error.EmptyForInputs,
        },
        .{
            .{ .@"for" = .{ .inputs = &items_input, .captures = &.{}, .body = step_body } },
            error.CaptureCountMismatch,
        },
        .{
            .{ .@"for" = .{
                .inputs = &items_input,
                .captures = &.{ .{ .name = "first" }, .{ .name = "second" } },
                .body = step_body,
            } },
            error.CaptureCountMismatch,
        },
        .{
            .{ .@"if" = .{ .condition = cond_id, .then_body = .{ .statement = &local_decl } } },
            error.InvalidBranchStatement,
        },
        .{
            .{ .@"if" = .{
                .condition = cond_id,
                .then_body = step_body,
                .else_branch = .{ .body = .{ .statement = &local_decl } },
            } },
            error.InvalidBranchStatement,
        },
        .{
            .{ .@"if" = .{ .condition = cond_id, .then_body = .{ .statement = &inner_if } } },
            error.InvalidBranchStatement,
        },
        .{ itemsFor(.{ .statement = &inner_for }, null), error.InvalidBranchStatement },
        .{
            .{ .@"while" = .{ .condition = cond_id, .body = .{ .statement = &inner_while } } },
            error.InvalidBranchStatement,
        },
    };

    for (cases) |case| {
        var direct_ctx = try AstContext.init(allocator);
        defer direct_ctx.deinit(allocator);
        try testing.expectError(
            case[1],
            case[0].emitWithMode(direct_ctx.emitter(allocator), .block_statement),
        );
        try testing.expectEqual(@as(usize, 0), direct_ctx.tokens.len);
        try testing.expectEqual(@as(usize, 1), direct_ctx.nodes.len);
        try testing.expectEqual(@as(usize, 0), direct_ctx.source.items.len);
        try testing.expectEqual(@as(usize, 0), direct_ctx.extra_data.items.len);

        var checked_ctx = try AstContext.init(allocator);
        defer checked_ctx.deinit(allocator);
        const stmts = [_]Block.Statement{case[0]};
        try testing.expectError(
            case[1],
            checked_ctx.emitChecked(allocator, makeFunc(&stmts), "bad", .public),
        );
        try testing.expectEqual(AstContext.LifecycleState.building, checked_ctx.state);
        try testing.expectEqual(@as(usize, 0), checked_ctx.tokens.len);
        try testing.expectEqual(@as(usize, 1), checked_ctx.nodes.len);
        try testing.expectEqual(@as(usize, 0), checked_ctx.source.items.len);
        try testing.expectEqual(@as(usize, 0), checked_ctx.extra_data.items.len);
        try testing.expectEqual(@as(usize, 0), checked_ctx.declarations.items.len);
    }

    // emitWithMode(..., .unterminated) also rejects declaration and control-flow statements pre-write.
    var ctx = try AstContext.init(allocator);
    defer ctx.deinit(allocator);
    try testing.expectError(
        error.InvalidBranchStatement,
        local_decl.emitWithMode(ctx.emitter(allocator), .unterminated),
    );
    try testing.expectError(
        error.InvalidBranchStatement,
        inner_if.emitWithMode(ctx.emitter(allocator), .unterminated),
    );
    try testing.expectEqual(@as(usize, 0), ctx.tokens.len);
}

test "compiled control-flow smoke module executes accurately at runtime" {
    try testing.expectEqual(@as(u64, 11), generated_smoke.selectPlusOne(true, 10, 20));
    try testing.expectEqual(@as(u64, 21), generated_smoke.selectPlusOne(false, 10, 20));
    try testing.expectEqual(@as(u8, 1), generated_smoke.classifyValue(-5));
    try testing.expectEqual(@as(u8, 2), generated_smoke.classifyValue(0));
    try testing.expectEqual(@as(u8, 3), generated_smoke.classifyValue(9));
    try testing.expectEqual(@as(u8, 1), generated_smoke.classifyBranch(-5));
    try testing.expectEqual(@as(u8, 2), generated_smoke.classifyBranch(0));
    try testing.expectEqual(@as(u8, 3), generated_smoke.classifyBranch(9));
    try testing.expectEqual(@as(u64, 42), generated_smoke.optionalFallback(42, 99));
    try testing.expectEqual(@as(u64, 99), generated_smoke.optionalFallback(null, 99));
    try testing.expectEqual(@as(u64, 7), generated_smoke.errorFallback(7, 99));
    try testing.expectEqual(@as(u64, 104), generated_smoke.errorFallback(error.Empty, 99));

    var items = [_]u64{ 10, 20, 30, 40 };
    generated_smoke.scaleInPlace(&items);
    try testing.expectEqualSlices(u64, &.{ 10, 21, 32, 43 }, &items);

    var squares = [_]u64{ 99, 99, 99, 99 };
    generated_smoke.unrolledSquares(&squares);
    try testing.expectEqualSlices(u64, &.{ 0, 1, 4, 9 }, &squares);

    const sequence = [_]u64{ 3, 4, 5, 6, 0, 8, 10 };
    try testing.expectEqual(@as(u64, 10), generated_smoke.sumEvenUntilZero(&sequence));
    try testing.expectEqual(@as(u64, 0), generated_smoke.sumEvenUntilZero(&.{ 1, 3, 5 }));
    try testing.expectEqual(@as(usize, 4), generated_smoke.findFirstZero(&sequence));
    try testing.expectEqual(@as(usize, 3), generated_smoke.findFirstZero(&.{ 1, 2, 3 }));

    var left_slot: u64 = 0;
    var right_slot: u64 = 0;
    generated_smoke.writeSelected(true, &left_slot, &right_slot, 10);
    try testing.expectEqual(@as(u64, 11), left_slot);
    try testing.expectEqual(@as(u64, 0), right_slot);
    generated_smoke.writeSelected(false, &left_slot, &right_slot, 10);
    try testing.expectEqual(@as(u64, 11), left_slot);
    try testing.expectEqual(@as(u64, 12), right_slot);
}

fn emitControlFlowSweep(backing_allocator: std.mem.Allocator) !void {
    var allocator_state = testing.FailingAllocator.init(
        backing_allocator,
        .{ .resize_fail_index = 0 },
    );
    const allocator = allocator_state.allocator();
    const sweep_statements = [_]Block.Statement{
        .{ .declaration = .{
            .name = "chosen",
            .declaration = .{ .value = bin(.add, simple_if, one_lit).* },
        } },
        .{ .@"for" = .{
            .is_inline = true,
            .inputs = &.{
                .{ .expression = items_id.* },
                .{ .range = .{ .start = zero_lit.*, .end = eight_lit.* } },
            },
            .captures = &.{ .{ .name = "item", .by_pointer = true }, .{ .name = "index" } },
            .body = step_body,
            .else_body = alt_body,
        } },
        .{ .@"while" = .{
            .condition = bin(.less_than, idx_id, limit_id),
            .payload_capture = .{ .name = "item" },
            .continue_expression = &idx_step_cont,
            .body = .{ .block = .{ .statements = &.{.{ .@"if" = .{
                .condition = cond_id,
                .then_body = stmtBody(.{ .@"continue" = .{} }),
                .else_branch = .{ .body = stmtBody(.{ .@"break" = .{} }) },
            } }} } },
            .else_branch = .{ .capture = "err", .body = done_body },
        } },
    };
    const rendered = try helpers.renderNamedDescription(
        allocator,
        makeFunc(&sweep_statements),
        "sweep",
        .public,
    );
    defer allocator.free(rendered);
}

test "control-flow emission cleans up on every allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, emitControlFlowSweep, .{});
}
