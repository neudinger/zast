//! Statement termination, control flow, labels, `switch`, `comptime`, `orelse`,
//! `catch`, `defer`, `errdefer`, and compound assignment tests.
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
//!   and all assignment target/value positions.
//! - Dot-leading `ForInput.range` upper-bound grouping (`..(.expr)`).
//! - All 17 `Block.CompoundAssignOperator` variants, conditional target grouping,
//!   and compound continue clauses in `while`.
//! - Local `comptime var`, `comptime { ... }`, `comptime stmt;`, `comptime expr`
//!   precedence, and `InvalidComptimeDeclaration` rejection rules.
//! - Labeled blocks, labeled loops, labeled `switch` (`main_token` parity),
//!   `Expression.block` precedence, and `Expression` jump forms (`return`/`break`/`continue`).
//! - `switch` expressions and statements, empty/single/multi/range/inline prongs,
//!   captures, `unreachable` inside `if` and `switch`, and `InvalidSwitchProng` /
//!   `InvalidBranchStatement` rejections.
//! - `orelse` and `catch` (with/without `|err|`) grammar-boundary matrix,
//!   statement-leading `switch`/`block` regressions, plus `defer` and `errdefer`.
//! - Pre-write `DescriptorError` validation with untouched context state,
//!   `AstContext.emitChecked` preflight rejection without poisoning, `Validation`
//!   diagnostics, concrete `Builder` construction, `generated_smoke` runtime checks,
//!   and deterministic allocation-failure sweeps (`resize_fail_index = 0`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const Ast = std.zig.Ast;
const Token = std.zig.Token;
const zast = @import("zast");
const generated_smoke = @import("generated_smoke");
const dsl = @import("dsl.zig");
const helpers = @import("helpers.zig");
const AstContext = zast.AstContext;
const Bld = dsl.Bld;
const Block = zast.Block;
const Builder = zast.Builder;
const Container = zast.Container;
const ControlFlow = zast.ControlFlow;
const Decl = zast.Declaration;
const Expr = zast.Expression;
const FnDecl = zast.FunctionDeclaration;
const Stmt = Block.Statement;
const Body = ControlFlow.Body;
const Validation = zast.Validation;

const ref = dsl.ref;
const bin = dsl.bin;
const unr = dsl.unr;
const cap = dsl.cap;
const ifExpr = dsl.ifExpr;
const ifStmt = dsl.ifStmt;
const whileStmt = dsl.whileStmt;
const forStmt = dsl.forStmt;
const rangeInput = dsl.rangeInput;
const stmtBody = dsl.stmtBody;
const blockBody = dsl.blockBody;
const exprBody = dsl.exprBody;
const setStmt = dsl.setStmt;
const breakStmt = dsl.breakStmt;
const contStmt = dsl.contStmt;
const catchExpr = dsl.catchExpr;

fn itemsFor(body: Body, else_body: ?Body) Stmt {
    return forStmt(&items_input, &item_cap, body, else_body);
}

fn prong(items: ?[]const ControlFlow.SwitchCaseItem, body: Body) ControlFlow.SwitchProng {
    return .{ .items = items, .body = body };
}

fn whileCont(
    comptime cond: Expr,
    cont: *const ControlFlow.ContinueExpression,
    body: Body,
) Stmt {
    return .{ .@"while" = .{ .condition = ref(cond), .continue_expression = cont, .body = body } };
}

fn makeFunc(statements: []const Stmt) FnDecl {
    return .{ .body = .{ .statements = statements } };
}

const step_params = [_]FnDecl.Parameter{
    dsl.param("acc", dsl.u32_ty),
    dsl.param("rhs", dsl.u32_ty),
};

fn stepFunc(statements: []const Stmt) FnDecl {
    return .{
        .parameters = &step_params,
        .return_type = dsl.void_ty,
        .body = .{ .statements = statements },
    };
}

fn emitFunc(alloc: Allocator, statements: []const Stmt) !AstContext.OwnedAst {
    return helpers.emitOwnedDeclaration(alloc, makeFunc(statements), "run", .public);
}

fn bodyNode(tree: *const Ast) Ast.Node.Index {
    return tree.nodeData(tree.rootDecls()[0]).node_and_node[1];
}

fn firstStatement(tree: *const Ast) Ast.Node.Index {
    var buffer: [2]Ast.Node.Index = undefined;
    return tree.blockStatements(&buffer, bodyNode(tree)).?[0];
}

const OwnedAst = AstContext.OwnedAst;

fn expectSingle(alloc: Allocator, stmt: Stmt, tag: Ast.Node.Tag, src: []const u8) !OwnedAst {
    var owned = try emitFunc(alloc, &.{stmt});
    errdefer owned.deinit(alloc);
    try testing.expectEqual(tag, owned.tree.nodeTag(firstStatement(&owned.tree)));
    const want = try std.fmt.allocPrintSentinel(alloc, "pub fn run() void {{ {s} }}", .{src}, 0);
    defer alloc.free(want);
    try helpers.expectConstructedAst(alloc, &owned.tree, want);
    return owned;
}

fn expectStepBody(statements: []const Stmt, expected_source: [:0]const u8) !void {
    const func = stepFunc(statements);
    try helpers.expectRenderedNamed(&func, "step", .public, expected_source);
}

const cond_id = dsl.ident("cond");
const alt_cond = dsl.ident("other");
const lhs_id = dsl.ident("left");
const rhs_id = dsl.ident("right");
const items_id = dsl.ident("items");
const idx_id = dsl.ident("index");
const limit_id = dsl.ident("limit");
const val_id = dsl.ident("value");
const maybe_id = dsl.ident("maybe");
const res_id = dsl.ident("result");
const flag_id = dsl.ident("flag");
const acc_id = dsl.ident("acc");
const step_rhs = dsl.ident("rhs");
const tag_id = dsl.ident("tag");
const opt_id = dsl.ident("opt");
const fall_id = dsl.ident("fall");
const alt_id = dsl.ident("alt");
const mask_id = dsl.ident("mask");
const sel_id = dsl.ident("sel");
const short_val = dsl.ident("val");
const zero = dsl.zero;
const one = dsl.one;
const two = dsl.two;
const three = dsl.intLit("3");
const eight = dsl.eight;
const step_call = dsl.callExpr(dsl.ident("step"), &.{});
const done_call = dsl.callExpr(dsl.ident("done"), &.{});
const alt_call = dsl.callExpr(dsl.ident("fallback"), &.{});

const step_block: Block = .{ .statements = &.{.{ .expression = step_call }} };
const step_body: Body = .{ .block = step_block };
const alt_body: Body = .{ .block = .{ .statements = &.{.{ .expression = alt_call }} } };
const done_body: Body = .{ .block = .{ .statements = &.{.{ .expression = done_call }} } };
const step_expr = exprBody(step_call);
const alt_expr = exprBody(alt_call);
const noop_stmt: Stmt = .{ .expression = done_call };
const items_input = [_]ControlFlow.ForInput{.{ .expression = items_id }};
const item_cap = [_]ControlFlow.Capture{cap("item", false)};
const index_cap = [_]ControlFlow.Capture{cap("index", false)};
const index_step: ControlFlow.ContinueExpression = .{
    .assignment = .{ .target = idx_id, .value = bin(.add, idx_id, one) },
};
const simple_if = ifExpr(cond_id, lhs_id, rhs_id);

test "block termination selects exact semicolon and inline variants for 0..3 statements" {
    const alloc = testing.allocator;

    var empty = try emitFunc(alloc, &.{});
    defer empty.deinit(alloc);
    try testing.expectEqual(Ast.Node.Tag.block_two, empty.tree.nodeTag(bodyNode(&empty.tree)));
    try helpers.expectConstructedAst(alloc, &empty.tree, "pub fn run() void {}");

    const cases = [_]struct { Stmt, bool, []const u8 }{
        .{ .{ .expression = step_call }, true, "step();" },
        .{ dsl.blockStmt(step_block), false, "{ step(); }" },
        .{ ifStmt(cond_id, step_body, null), false, "if (cond) { step(); }" },
        .{ ifStmt(cond_id, step_expr, null), true, "if (cond) step();" },
        .{ ifStmt(cond_id, step_expr, alt_body), false, "if (cond) step() else { fallback(); }" },
        .{ ifStmt(cond_id, step_body, alt_expr), true, "if (cond) { step(); } else fallback();" },
        .{ itemsFor(step_body, null), false, "for (items) |item| { step(); }" },
        .{ itemsFor(step_expr, null), true, "for (items) |item| step();" },
        .{ whileStmt(cond_id, step_body, null), false, "while (cond) { step(); }" },
        .{
            whileStmt(cond_id, step_body, alt_expr),
            true,
            "while (cond) { step(); } else fallback();",
        },
    };
    const prefixes = [_][]const u8{ "", "done(); ", "done(); done(); " };

    for (cases) |case| {
        for (1..4) |count| {
            errdefer std.debug.print("block term ({d}): {s}\n", .{ count, case[2] });
            var statements: [3]Stmt = undefined;
            for (0..count - 1) |pos| statements[pos] = noop_stmt;
            statements[count - 1] = case[0];

            var owned = try emitFunc(alloc, statements[0..count]);
            defer owned.deinit(alloc);
            const want_tag: Ast.Node.Tag = if (count <= 2)
                (if (case[1]) .block_two_semicolon else .block_two)
            else
                (if (case[1]) .block_semicolon else .block);
            try testing.expectEqual(want_tag, owned.tree.nodeTag(bodyNode(&owned.tree)));

            const expected = try std.fmt.allocPrintSentinel(
                alloc,
                "pub fn run() void {{ {s}{s} }}",
                .{ prefixes[count - 1], case[2] },
                0,
            );
            defer alloc.free(expected);
            try helpers.expectConstructedAst(alloc, &owned.tree, expected);
        }
    }
}

test "if statements verify exact compact, full, capture, and else-if AST layouts" {
    const alloc = testing.allocator;

    {
        var owned = try expectSingle(
            alloc,
            .{ .@"if" = .{
                .condition = ref(maybe_id),
                .payload_capture = cap("value", true),
                .then_body = stmtBody(setStmt(dsl.deref(val_id), one)),
            } },
            .if_simple,
            "if (maybe) |*value| value.* = 1;",
        );
        defer owned.deinit(alloc);
        const tree = &owned.tree;
        const if_node = firstStatement(tree);
        try testing.expectEqual(Token.Tag.keyword_if, tree.tokenTag(tree.nodeMainToken(if_node)));
        const full = tree.fullIf(if_node).?;
        try helpers.expectIdent(tree, full.ast.cond_expr, "maybe");
        try testing.expectEqual(Token.Tag.asterisk, tree.tokenTag(full.payload_token.?));
        try testing.expectEqualStrings("value", tree.tokenSlice(full.payload_token.? + 1));
        try testing.expectEqual(Ast.Node.OptionalIndex.none, full.ast.else_expr);
        try testing.expect(full.error_token == null);
    }

    {
        var owned = try expectSingle(
            alloc,
            .{ .@"if" = .{
                .condition = ref(res_id),
                .payload_capture = cap("value", false),
                .then_body = stmtBody(setStmt(lhs_id, val_id)),
                .else_branch = .{ .capture = "err", .body = stmtBody(setStmt(lhs_id, zero)) },
            } },
            .@"if",
            "if (result) |value| left = value else |err| left = 0;",
        );
        defer owned.deinit(alloc);
        const full = owned.tree.fullIf(firstStatement(&owned.tree)).?;
        try testing.expectEqualStrings("value", owned.tree.tokenSlice(full.payload_token.?));
        try testing.expectEqualStrings("err", owned.tree.tokenSlice(full.error_token.?));
        try testing.expectEqual(Token.Tag.keyword_else, owned.tree.tokenTag(full.else_token));
    }

    const else_ret = comptime stmtBody(ifStmt(
        alt_cond,
        stmtBody(dsl.retStmt(one)),
        stmtBody(dsl.retStmt(two)),
    ));
    const chain_cases = [_]struct { Stmt, Ast.Node.Tag, []const u8 }{
        .{
            ifStmt(cond_id, step_body, stmtBody(ifStmt(alt_cond, alt_body, done_body))),
            .block_two,
            "if (cond) { step(); } else if (other) { fallback(); } else { done(); }",
        },
        .{
            ifStmt(cond_id, stmtBody(dsl.retStmt(zero)), else_ret),
            .block_two_semicolon,
            "if (cond) return 0 else if (other) return 1 else return 2;",
        },
        .{
            ifStmt(cond_id, stmtBody(dsl.blockStmt(step_block)), alt_body),
            .block_two,
            "if (cond) { step(); } else { fallback(); }",
        },
    };
    for (chain_cases) |case| {
        errdefer std.debug.print("if chain: {s}\n", .{case[2]});
        var owned = try expectSingle(alloc, case[0], .@"if", case[2]);
        defer owned.deinit(alloc);
        try testing.expectEqual(case[1], owned.tree.nodeTag(bodyNode(&owned.tree)));
    }
}

test "value if expressions group safely across operators, suffixes, nesting, and TypeExpr slots" {
    const captured_if = comptime Expr{ .@"if" = ref(ControlFlow.IfExpression{
        .condition = ref(res_id),
        .payload_capture = cap("value", true),
        .then_expression = ref(dsl.deref(val_id)),
        .else_capture = "err",
        .else_expression = ref(zero),
    }) };
    try helpers.expectExprCases(testing.allocator, &.{
        .{ simple_if, "if (cond) left else right" },
        .{ captured_if, "if (result) |*value| value.* else |err| 0" },
        .{
            ifExpr(cond_id, zero, ifExpr(alt_cond, one, two)),
            "if (cond) 0 else if (other) 1 else 2",
        },
        .{
            ifExpr(cond_id, ifExpr(alt_cond, zero, one), two),
            "if (cond) (if (other) 0 else 1) else 2",
        },
        .{ bin(.add, simple_if, one), "(if (cond) left else right) + 1" },
        .{ bin(.add, one, simple_if), "1 + (if (cond) left else right)" },
        .{ bin(.bool_or, simple_if, flag_id), "(if (cond) left else right) or flag" },
        .{ bin(.bool_or, flag_id, simple_if), "flag or (if (cond) left else right)" },
        .{ unr(.negation, simple_if), "-(if (cond) left else right)" },
        .{ unr(.bool_not, simple_if), "!(if (cond) left else right)" },
        .{ unr(.@"try", simple_if), "try (if (cond) left else right)" },
        .{ dsl.field(simple_if, "value"), "(if (cond) left else right).value" },
        .{ dsl.index(simple_if, zero), "(if (cond) left else right)[0]" },
        .{ dsl.deref(simple_if), "(if (cond) left else right).*" },
        .{ dsl.unwrap(simple_if), "(if (cond) left else right).?" },
        .{ dsl.callExpr(simple_if, &.{zero}), "(if (cond) left else right)(0)" },
        .{ dsl.optType(simple_if), "?(if (cond) left else right)" },
        .{ dsl.singlePtr(simple_if, false), "*(if (cond) left else right)" },
        .{ dsl.arrType(eight, simple_if, null), "[8](if (cond) left else right)" },
        .{ dsl.grouped(simple_if), "(if (cond) left else right)" },
    });

    try helpers.expectRenderedNamed(
        Decl{ .type_expression = simple_if, .value = zero },
        "slot",
        .public,
        "pub const slot: (if (cond) left else right) = 0;",
    );
    try helpers.expectRenderedNamed(
        dsl.structOf(&.{dsl.fieldMem("slot", simple_if, null)}),
        "Holder",
        .public,
        "pub const Holder = struct { slot: (if (cond) left else right), };",
    );
    try helpers.expectRenderedNamed(
        FnDecl{ .parameters = &.{dsl.param("arg", simple_if)}, .return_type = simple_if },
        "choose",
        .public,
        "pub fn choose(arg: (if (cond) left else right)) (if (cond) left else right) {}",
    );
}

test "conditional assignment targets group across all statement and loop positions" {
    const alloc = testing.allocator;
    const flag_if = comptime ifExpr(flag_id, one, two);
    const chain_if = comptime ifExpr(cond_id, lhs_id, ifExpr(alt_cond, rhs_id, dsl.ident("third")));
    const capture_if = comptime Expr{ .@"if" = ref(ControlFlow.IfExpression{
        .condition = ref(res_id),
        .payload_capture = cap("val", false),
        .then_expression = ref(short_val),
        .else_capture = "err",
        .else_expression = ref(rhs_id),
    }) };
    const cond_set = comptime setStmt(simple_if, eight);
    const cond_body = comptime stmtBody(cond_set);
    const cond_alt = comptime stmtBody(setStmt(simple_if, two));
    const cond_cont: ControlFlow.ContinueExpression = .{ .assignment = cond_set.assignment };
    const rhs_cont: ControlFlow.ContinueExpression = .{
        .assignment = .{ .target = idx_id, .value = flag_if },
    };
    const tgt = "(if (cond) left else right) = 8";
    const els = " else { fallback(); }";
    const stp = "{ step(); } else ";
    const alt_tgt = " else (if (cond) left else right) = 2;";

    const cases = [_]struct { Stmt, Ast.Node.Tag, []const u8 }{
        .{ cond_set, .assign, tgt ++ ";" },
        .{ ifStmt(alt_cond, cond_body, null), .if_simple, "if (other) " ++ tgt ++ ";" },
        .{ ifStmt(alt_cond, cond_body, alt_body), .@"if", "if (other) " ++ tgt ++ els },
        .{ ifStmt(alt_cond, step_body, cond_body), .@"if", "if (other) " ++ stp ++ tgt ++ ";" },
        .{ ifStmt(alt_cond, cond_body, cond_alt), .@"if", "if (other) " ++ tgt ++ alt_tgt },
        .{ itemsFor(cond_body, null), .for_simple, "for (items) |item| " ++ tgt ++ ";" },
        .{ itemsFor(cond_body, alt_body), .@"for", "for (items) |item| " ++ tgt ++ els },
        .{ itemsFor(step_body, cond_body), .@"for", "for (items) |item| " ++ stp ++ tgt ++ ";" },
        .{ whileStmt(alt_cond, cond_body, null), .while_simple, "while (other) " ++ tgt ++ ";" },
        .{ whileStmt(alt_cond, cond_body, alt_body), .@"while", "while (other) " ++ tgt ++ els },
        .{
            whileStmt(alt_cond, step_body, cond_body),
            .@"while",
            "while (other) " ++ stp ++ tgt ++ ";",
        },
        .{
            whileCont(alt_cond, &cond_cont, step_body),
            .while_cont,
            "while (other) : (" ++ tgt ++ ") { step(); }",
        },
        .{
            setStmt(chain_if, eight),
            .assign,
            "(if (cond) left else if (other) right else third) = 8;",
        },
        .{ setStmt(capture_if, eight), .assign, "(if (result) |val| val else |err| right) = 8;" },
        .{ setStmt(lhs_id, flag_if), .assign, "left = if (flag) 1 else 2;" },
        .{
            whileCont(alt_cond, &rhs_cont, step_body),
            .while_cont,
            "while (other) : (index = if (flag) 1 else 2) { step(); }",
        },
    };
    for (cases) |case| {
        errdefer std.debug.print("cond assign: {s}\n", .{case[2]});
        var owned = try expectSingle(alloc, case[0], case[1], case[2]);
        owned.deinit(alloc);
    }

    var both_cond = try expectSingle(
        alloc,
        setStmt(simple_if, flag_if),
        .assign,
        "(if (cond) left else right) = if (flag) 1 else 2;",
    );
    defer both_cond.deinit(alloc);
    const pair = both_cond.tree.nodeData(firstStatement(&both_cond.tree)).node_and_node;
    try testing.expectEqual(Ast.Node.Tag.grouped_expression, both_cond.tree.nodeTag(pair[0]));
    try testing.expectEqual(Ast.Node.Tag.@"if", both_cond.tree.nodeTag(pair[1]));
}

test "for and inline for verify compact, multi-input, range, pointer capture, and else layouts" {
    const alloc = testing.allocator;
    const inner_for = comptime forStmt(
        &.{ .{ .expression = items_id }, rangeInput(zero, limit_id) },
        &.{ cap("inner", false), cap("pos", false) },
        step_body,
        null,
    );
    const inline_rng: Stmt = .{ .@"for" = .{
        .is_inline = true,
        .inputs = &.{rangeInput(zero, eight)},
        .captures = &index_cap,
        .body = step_body,
    } };
    const open_ptr = forStmt(
        &.{ .{ .expression = items_id }, rangeInput(zero, null) },
        &.{ cap("item", true), cap("index", false) },
        step_body,
        null,
    );
    const multi_nested: Stmt = .{ .@"for" = .{
        .is_inline = true,
        .inputs = &.{
            .{ .expression = items_id },
            .{ .expression = dsl.ident("extra") },
            rangeInput(zero, dsl.ident("third")),
        },
        .captures = &.{ cap("first", false), cap("second", true), cap("index", false) },
        .body = blockBody(&.{inner_for}),
        .else_body = alt_expr,
    } };
    const ForCase = struct {
        stmt: Stmt,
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
            .stmt = inline_rng,
            .tag = .for_simple,
            .is_inline = true,
            .inputs_len = 1,
            .range_idx = 0,
            .expected = "inline for (0..8) |index| { step(); }",
        },
        .{
            .stmt = open_ptr,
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
            .stmt = multi_nested,
            .tag = .@"for",
            .is_inline = true,
            .inputs_len = 3,
            .has_else = true,
            .range_idx = 2,
            .semi_block = true,
            .expected = "inline for (items, extra, 0..third) |first, *second, index| { " ++
                "for (items, 0..limit) |inner, pos| { step(); } } else fallback();",
        },
    };
    for (cases) |case| {
        errdefer std.debug.print("for case: {s}\n", .{case.expected});
        var owned = try expectSingle(alloc, case.stmt, case.tag, case.expected);
        defer owned.deinit(alloc);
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
    const alloc = testing.allocator;
    const dot_field = comptime dsl.field(
        dsl.structInit(null, &.{.{ .name = "limit", .value = eight }}, false),
        "limit",
    );
    const dot_arr = comptime dsl.arrayInit(null, &.{ one, eight }, false);
    const cases = [_]struct { Expr, []const u8 }{
        .{ dsl.enumLit("limit"), "for (0..(.limit)) |index| { step(); }" },
        .{ dot_field, "for (0..(.{ .limit = 8 }.limit)) |index| { step(); }" },
        .{ dsl.index(dot_arr, one), "for (0..(.{ 1, 8 }[1])) |index| { step(); }" },
        .{
            bin(.add, dot_field, one),
            "for (0..(.{ .limit = 8 }.limit + 1)) |index| { step(); }",
        },
    };
    for (cases) |case| {
        errdefer std.debug.print("for range: {s}\n", .{case[1]});
        const inputs = [_]ControlFlow.ForInput{rangeInput(zero, case[0])};
        const stmt = forStmt(&inputs, &index_cap, step_body, null);
        var owned = try expectSingle(alloc, stmt, .for_simple, case[1]);
        owned.deinit(alloc);
    }
}

test "while and inline while verify simple, continue, capture, and else AST layouts" {
    const alloc = testing.allocator;
    const next_call = comptime dsl.callExpr(dsl.field(dsl.ident("iter"), "next"), &.{});
    const done_cont: ControlFlow.ContinueExpression = .{ .expression = done_call };
    const idx_lt_lim = comptime bin(.less_than, idx_id, limit_id);

    const WhileCase = struct {
        stmt: Stmt,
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
                .condition = ref(next_call),
                .payload_capture = cap("item", false),
                .body = step_body,
            } },
            .tag = .while_simple,
            .expected = "while (iter.next()) |item| { step(); }",
        },
        .{
            .stmt = whileCont(idx_lt_lim, &index_step, step_body),
            .tag = .while_cont,
            .has_cont = true,
            .expected = "while (index < limit) : (index = index + 1) { step(); }",
        },
        .{
            .stmt = .{ .@"while" = .{
                .is_inline = true,
                .condition = ref(cond_id),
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
                .condition = ref(res_id),
                .payload_capture = cap("item", true),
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
                .condition = ref(idx_lt_lim),
                .continue_expression = &index_step,
                .body = step_expr,
                .else_branch = .{ .body = alt_expr },
            } },
            .tag = .@"while",
            .is_inline = true,
            .has_cont = true,
            .has_else = true,
            .expected = "inline while (index < limit) : (index = index + 1) " ++
                "step() else fallback();",
        },
    };
    for (cases) |case| {
        errdefer std.debug.print("while case: {s}\n", .{case.expected});
        var owned = try expectSingle(alloc, case.stmt, case.tag, case.expected);
        defer owned.deinit(alloc);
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
    const alloc = testing.allocator;

    var owned = try emitFunc(alloc, &.{
        breakStmt(null, null),
        breakStmt(null, val_id),
        contStmt(null, null),
    });
    defer owned.deinit(alloc);
    var buffer: [2]Ast.Node.Index = undefined;
    const stmts = owned.tree.blockStatements(&buffer, bodyNode(&owned.tree)).?;
    try testing.expectEqual(@as(usize, 3), stmts.len);
    for ([_]?[]const u8{ null, "value", null }, stmts) |expected_val, stmt_node| {
        const label, const target = owned.tree.nodeData(stmt_node).opt_token_and_opt_node;
        try testing.expectEqual(Ast.OptionalTokenIndex.none, label);
        try helpers.expectOptIdent(&owned.tree, target, expected_val);
    }
    try helpers.expectConstructedAst(
        alloc,
        &owned.tree,
        "pub fn run() void { break; break value; continue; }",
    );

    const nested_if = comptime ifStmt(
        cond_id,
        stmtBody(contStmt(null, null)),
        stmtBody(breakStmt(null, null)),
    );
    const nested_for = comptime itemsFor(blockBody(&.{nested_if}), null);
    var nested = try expectSingle(
        alloc,
        whileStmt(flag_id, blockBody(&.{nested_for}), null),
        .while_simple,
        "while (flag) { for (items) |item| { if (cond) continue else break; } }",
    );
    nested.deinit(alloc);
}

test "control-flow pre-write validation rejects invalid descriptors without mutating context" {
    const alloc = testing.allocator;
    const local_decl = dsl.constDecl("local", null, one);
    const inner_if = ifStmt(alt_cond, step_body, null);
    const inner_for = itemsFor(step_body, null);
    const inner_while = whileStmt(alt_cond, step_body, null);
    const two_caps = [_]ControlFlow.Capture{ cap("first", false), cap("second", false) };
    const bad_decl_body: Body = .{ .statement = &local_decl };

    const cases = [_]struct { Stmt, zast.DescriptorError }{
        .{ forStmt(&.{}, &.{}, step_body, null), error.EmptyForInputs },
        .{ forStmt(&items_input, &.{}, step_body, null), error.CaptureCountMismatch },
        .{ forStmt(&items_input, &two_caps, step_body, null), error.CaptureCountMismatch },
        .{ ifStmt(cond_id, bad_decl_body, null), error.InvalidBranchStatement },
        .{ ifStmt(cond_id, step_body, bad_decl_body), error.InvalidBranchStatement },
        .{ ifStmt(cond_id, .{ .statement = &inner_if }, null), error.InvalidBranchStatement },
        .{ itemsFor(.{ .statement = &inner_for }, null), error.InvalidBranchStatement },
        .{ whileStmt(cond_id, .{ .statement = &inner_while }, null), error.InvalidBranchStatement },
    };
    for (cases, 0..) |case, pos| {
        errdefer std.debug.print("pre-write case #{d}: {s}\n", .{ pos, @errorName(case[1]) });
        var direct_ctx = try AstContext.init(alloc);
        defer direct_ctx.deinit(alloc);
        try testing.expectError(case[1], case[0].emit(direct_ctx.emitter(alloc), .block_statement));
        try helpers.expectUntouchedContext(&direct_ctx);
        const stmts = [_]Stmt{case[0]};
        try helpers.expectCheckedRejected(makeFunc(&stmts), "bad", case[1]);
    }

    var context = try AstContext.init(alloc);
    defer context.deinit(alloc);
    for ([_]Stmt{ local_decl, inner_if }) |bad_stmt| {
        try testing.expectError(
            error.InvalidBranchStatement,
            bad_stmt.emit(context.emitter(alloc), .unterminated),
        );
    }
    try helpers.expectUntouchedContext(&context);
}

test "all 17 compound assignment operators, conditional targets, and while continue" {
    const alloc = testing.allocator;
    const cases = [_]struct { Block.CompoundAssignOperator, Ast.Node.Tag, []const u8 }{
        .{ .add, .assign_add, "+=" },            .{ .sub, .assign_sub, "-=" },
        .{ .mul, .assign_mul, "*=" },            .{ .div, .assign_div, "/=" },
        .{ .mod, .assign_mod, "%=" },            .{ .add_wrap, .assign_add_wrap, "+%=" },
        .{ .sub_wrap, .assign_sub_wrap, "-%=" }, .{ .mul_wrap, .assign_mul_wrap, "*%=" },
        .{ .add_sat, .assign_add_sat, "+|=" },   .{ .sub_sat, .assign_sub_sat, "-|=" },
        .{ .mul_sat, .assign_mul_sat, "*|=" },   .{ .bit_and, .assign_bit_and, "&=" },
        .{ .bit_or, .assign_bit_or, "|=" },      .{ .bit_xor, .assign_bit_xor, "^=" },
        .{ .shl, .assign_shl, "<<=" },           .{ .shl_sat, .assign_shl_sat, "<<|=" },
        .{ .shr, .assign_shr, ">>=" },
    };
    for (cases) |entry| {
        errdefer std.debug.print("compound assign: {s}\n", .{entry[2]});
        const expected = try std.fmt.allocPrintSentinel(
            alloc,
            "pub fn step(acc: u32, rhs: u32) void {{ acc {s} rhs; }}",
            .{entry[2]},
            0,
        );
        defer alloc.free(expected);
        const stmt: Stmt = .{
            .assignment = .{ .operator = entry[0], .target = acc_id, .value = step_rhs },
        };
        const func = stepFunc(&.{stmt});
        var owned = try helpers.emitOwnedDeclaration(alloc, &func, "step", .public);
        defer owned.deinit(alloc);
        try helpers.expectConstructedAst(alloc, &owned.tree, expected);
        try testing.expect(helpers.hasNodeTag(&owned.tree, entry[1]));
    }

    const cond_if = comptime ifExpr(flag_id, dsl.deref(acc_id), dsl.deref(step_rhs));
    const cont_sub: ControlFlow.ContinueExpression = .{
        .assignment = .{ .operator = .sub, .target = acc_id, .value = one },
    };
    try expectStepBody(
        &.{
            dsl.assignStmt(.add_wrap, cond_if, one),
            whileCont(bin(.greater_than, acc_id, zero), &cont_sub, .{ .block = .{} }),
        },
        "pub fn step(acc: u32, rhs: u32) void { (if (flag) acc.* else rhs.*) +%= 1; " ++
            "while (acc > 0) : (acc -= 1) {} }",
    );
}

test "comptime expressions, statements, comptime var, and rejection rules" {
    const alloc = testing.allocator;
    const sum_expr = comptime bin(.add, acc_id, step_rhs);
    const comp_lhs = comptime Expr{ .@"comptime" = ref(acc_id) };

    try expectStepBody(
        &.{
            .{ .@"comptime" = blockBody(&.{
                .{ .expression = dsl.builtinCall("@compileLog", &.{one}) },
            }) },
            .{ .declaration = .{
                .name = "slot",
                .declaration = .{
                    .kind = .variable,
                    .is_comptime = true,
                    .type_expression = dsl.usize_ty,
                    .value = zero,
                },
            } },
            .{ .@"comptime" = stmtBody(dsl.assignStmt(.add, dsl.ident("slot"), one)) },
            dsl.constDecl("first", null, .{ .@"comptime" = ref(sum_expr) }),
            dsl.constDecl("second", null, bin(.add, comp_lhs, step_rhs)),
            setStmt(dsl.deref(comp_lhs), one),
        },
        "pub fn step(acc: u32, rhs: u32) void { comptime { @compileLog(1); } " ++
            "comptime var slot: usize = 0; comptime slot += 1; " ++
            "const first = comptime acc + rhs; const second = (comptime acc) + rhs; " ++
            "(comptime acc).* = 1; }",
    );

    const type_sig: FnDecl = .{ .return_type = .{ .@"comptime" = ref(sum_expr) } };
    try helpers.expectRenderedNamed(
        Decl{ .value = Expr.fromType(&type_sig) },
        "Sig",
        .public,
        "pub const Sig = fn () (comptime acc + rhs);",
    );

    const root_comptime_var: Decl = .{ .kind = .variable, .is_comptime = true, .value = one };
    const comptime_const: Decl = .{ .kind = .constant, .is_comptime = true, .value = one };
    const bad_struct = dsl.structOf(&.{dsl.declMem("bad", .private, root_comptime_var)});
    const bad_local_fn = makeFunc(&.{
        .{ .declaration = .{ .name = "bad", .declaration = comptime_const } },
    });

    var raw_context = try AstContext.init(alloc);
    defer raw_context.deinit(alloc);
    try testing.expectError(
        error.InvalidComptimeDeclaration,
        helpers.emitUncheckedDecl(alloc, &raw_context, root_comptime_var, "bad", .private),
    );
    try testing.expectError(
        error.InvalidComptimeDeclaration,
        helpers.emitUncheckedDecl(alloc, &raw_context, bad_struct, "BadStruct", .public),
    );
    try helpers.expectUntouchedContext(&raw_context);

    for ([_]Validation.Target{
        .{ .declaration = &root_comptime_var },
        .{ .container = &bad_struct },
        .{ .function = &bad_local_fn },
    }) |target| {
        try testing.expectError(
            error.InvalidComptimeDeclaration,
            Validation.validate(alloc, target, .{}, null),
        );
    }
}

test "labeled blocks, loops, block expressions, and jump forms" {
    const blk_expr = comptime Expr{ .block = ref(Block{
        .label = "val_blk",
        .statements = &.{breakStmt("val_blk", bin(.add_wrap, acc_id, step_rhs))},
    }) };
    const plain_expr = comptime Expr{ .block = ref(Block{
        .statements = &.{.{ .expression = one }},
    }) };

    try expectStepBody(
        &.{
            dsl.constDecl("labeled_val", null, comptime dsl.field(blk_expr, "value")),
            dsl.constDecl("plain_val", null, comptime dsl.field(plain_expr, "len")),
            dsl.constDecl("plain_sum", null, comptime bin(.add, plain_expr, one)),
            .{ .@"for" = .{
                .label = "outer_for",
                .is_inline = true,
                .inputs = &.{rangeInput(zero, dsl.four)},
                .captures = &.{cap("lane", false)},
                .body = blockBody(&.{ifStmt(flag_id, stmtBody(contStmt("outer_for", null)), null)}),
            } },
            .{ .@"while" = .{
                .label = "outer_while",
                .condition = ref(flag_id),
                .body = blockBody(&.{
                    ifStmt(flag_id, stmtBody(breakStmt("outer_while", null)), null),
                }),
            } },
        },
        "pub fn step(acc: u32, rhs: u32) void { " ++
            "const labeled_val = val_blk: { break :val_blk acc +% rhs; }.value; " ++
            "const plain_val = ({ 1; }).len; const plain_sum = { 1; } + 1; " ++
            "outer_for: inline for (0..4) |lane| { if (flag) continue :outer_for; } " ++
            "outer_while: while (flag) { if (flag) break :outer_while; } }",
    );
}

test "switch expressions, statements, ranges, inline prongs, unreachable, and validation" {
    const alloc = testing.allocator;
    const labeled_switch: ControlFlow.Switch = comptime .{
        .label = "dispatch",
        .condition = ref(tag_id),
        .prongs = &.{
            prong(&.{
                .{ .range = .{ .start = dsl.enumLit("alpha"), .end = dsl.enumLit("beta") } },
                .{ .expression = dsl.enumLit("delta") },
            }, stmtBody(contStmt("dispatch", dsl.enumLit("gamma")))),
            .{
                .is_inline = true,
                .items = &.{.{ .expression = dsl.enumLit("gamma") }},
                .capture = cap("item", true),
                .body = exprBody(three),
            },
            .{ .is_inline = true, .items = null, .body = exprBody(one) },
        },
    };
    const empty_switch: ControlFlow.Switch = comptime .{
        .condition = ref(tag_id),
        .prongs = &.{},
        .trailing_comma = true,
    };
    const inc_acc = comptime stmtBody(dsl.assignStmt(.add, acc_id, one));
    const no_comma_switch: ControlFlow.Switch = comptime .{
        .condition = ref(tag_id),
        .prongs = &.{
            prong(&.{.{ .expression = one }}, inc_acc),
            prong(null, blockBody(&.{.{ .expression = two }})),
        },
        .trailing_comma = false,
    };

    try expectStepBody(
        &.{
            dsl.constDecl("res", null, .{ .@"switch" = &labeled_switch }),
            dsl.switchStmt(empty_switch),
            dsl.switchStmt(no_comma_switch),
        },
        "pub fn step(acc: u32, rhs: u32) void { const res = dispatch: switch (tag) { " ++
            ".alpha ... .beta, .delta => continue :dispatch .gamma, " ++
            "inline .gamma => |*item| 3, inline else => 1, }; switch (tag) {} " ++
            "switch (tag) { 1 => acc += 1, else => { 2; } } }",
    );

    const guard_if = comptime ifExpr(dsl.ident("ready"), val_id, .unreachable_literal);
    const dispatch_fn: FnDecl = .{
        .parameters = &.{
            dsl.param("ready", dsl.bool_ty),
            dsl.param("code", dsl.u8_ty),
            dsl.param("value", dsl.u32_ty),
        },
        .return_type = dsl.u32_ty,
        .body = .{ .statements = &.{dsl.switchStmt(.{
            .condition = ref(dsl.ident("code")),
            .prongs = &.{
                prong(&.{.{ .expression = zero }}, stmtBody(dsl.retStmt(guard_if))),
                prong(null, exprBody(.unreachable_literal)),
            },
        })} },
    };
    try helpers.expectRenderedNamed(
        dispatch_fn,
        "dispatch",
        .public,
        "pub fn dispatch(ready: bool, code: u8, value: u32) u32 { switch (code) { " ++
            "0 => return if (ready) value else unreachable, else => unreachable, } }",
    );

    const empty_prong: ControlFlow.Switch = .{
        .condition = ref(tag_id),
        .prongs = &.{prong(&.{}, exprBody(one))},
    };
    const bad_decl = dsl.constDecl("bad", null, one);
    const decl_prong: ControlFlow.Switch = .{
        .condition = ref(tag_id),
        .prongs = &.{prong(null, .{ .statement = &bad_decl })},
    };
    var context = try AstContext.init(alloc);
    defer context.deinit(alloc);
    try testing.expectError(error.InvalidSwitchProng, context.emitChild(alloc, .node, empty_prong));
    try testing.expectError(
        error.InvalidBranchStatement,
        context.emitChild(alloc, .node, decl_prong),
    );
    try helpers.expectUntouchedContext(&context);

    const empty_switch_expr: Expr = .{ .@"switch" = &empty_prong };
    try helpers.expectValidationRejected(
        .{ .expression = &empty_switch_expr },
        error.InvalidSwitchProng,
        .invalid_descriptor,
        "switch -> prongs[0]",
    );
}

test "orelse, catch grammar-boundary matrix, defer, and errdefer" {
    const alloc = testing.allocator;
    const or_chain = comptime bin(.@"orelse", opt_id, fall_id);
    const ret_zero = comptime Expr{ .@"return" = ref(zero) };
    const ret_err = comptime Expr{ .@"return" = ref(dsl.ident("err")) };
    const brk_expr = comptime Expr{
        .@"break" = ref(Block.Jump{ .label = "blk", .value = zero }),
    };
    const dot_or = comptime bin(.@"orelse", dsl.enumLit("zero"), fall_id);

    try helpers.expectExprCases(alloc, &.{
        .{ bin(.@"orelse", or_chain, alt_id), "opt orelse fall orelse alt" },
        .{ bin(.@"orelse", opt_id, or_chain), "opt orelse (opt orelse fall)" },
        .{ bin(.@"orelse", bin(.bit_or, opt_id, mask_id), alt_id), "(opt | mask) orelse alt" },
        .{
            bin(.@"orelse", bin(.equal_equal, opt_id, mask_id), alt_id),
            "(opt == mask) orelse alt",
        },
        .{ bin(.@"orelse", opt_id, bin(.add, fall_id, one)), "opt orelse fall + 1" },
        .{ catchExpr(or_chain, null, alt_id), "(opt orelse fall) catch alt" },
        .{ catchExpr(opt_id, "err", ret_err), "opt catch |err| return err" },
        .{ bin(.@"orelse", opt_id, brk_expr), "opt orelse break :blk 0" },
        .{
            bin(.@"orelse", bin(.@"orelse", opt_id, ret_zero), alt_id),
            "(opt orelse return 0) orelse alt",
        },
        .{ dsl.slice(dsl.ident("data"), zero, dot_or, null), "data[0..(.zero orelse fall)]" },
        .{ bin(.add, catchExpr(opt_id, "err", fall_id), one), "(opt catch |err| fall) + 1" },
    });

    const orelse_fn: FnDecl = .{ .return_type = or_chain };
    try helpers.expectRenderedNamed(
        Decl{ .value = Expr.fromType(&orelse_fn) },
        "Callback",
        .public,
        "pub const Callback = fn () (opt orelse fall);",
    );

    const set_zero = comptime setStmt(opt_id, zero);
    const defer_stmt: Stmt = .{ .@"defer" = stmtBody(set_zero) };
    try expectStepBody(
        &.{
            defer_stmt,
            .{ .@"defer" = blockBody(&.{set_zero}) },
            .{ .@"errdefer" = stmtBody(set_zero) },
            .{ .@"errdefer" = blockBody(&.{set_zero}) },
        },
        "pub fn step(acc: u32, rhs: u32) void { " ++
            "defer opt = 0; defer { opt = 0; } errdefer opt = 0; errdefer { opt = 0; } }",
    );

    const bad_block: Block = .{
        .statements = &.{ifStmt(opt_id, .{ .block = .{} }, .{ .statement = &defer_stmt })},
    };
    try testing.expectError(
        error.InvalidBranchStatement,
        Validation.validate(alloc, .{ .block = &bad_block }, .{}, null),
    );
}

test "regressions: control-flow binary leaks, statement-leading switch/block, and branch switch" {
    const ret_alt = comptime Expr{ .@"return" = ref(alt_id) };
    const and_or = comptime bin(.bool_and, flag_id, bin(.@"orelse", maybe_id, ret_alt));
    const eq_catch = comptime bin(.equal_equal, flag_id, catchExpr(maybe_id, "err", ret_alt));

    try helpers.expectExprCases(testing.allocator, &.{
        .{ bin(.bool_or, and_or, alt_cond), "(flag and maybe orelse return alt) or other" },
        .{ bin(.bool_and, eq_catch, alt_cond), "(flag == maybe catch |err| return alt) and other" },
        .{
            bin(.bool_or, bin(.bool_or, flag_id, and_or), alt_cond),
            "(flag or flag and maybe orelse return alt) or other",
        },
    });

    const prong_val: Stmt = comptime .{ .expression = short_val };
    const switch_expr = comptime Expr{ .@"switch" = ref(ControlFlow.Switch{
        .condition = ref(sel_id),
        .prongs = &.{prong(null, stmtBody(prong_val))},
    }) };
    const blk_expr = comptime Expr{ .block = ref(Block{
        .label = "ptr_blk",
        .statements = &.{breakStmt("ptr_blk", short_val)},
    }) };
    const switch_field = comptime dsl.field(switch_expr, "field");
    const blk_plus = comptime bin(.add, blk_expr, one);
    const switch_stmt: Stmt = comptime .{ .expression = switch_expr };
    const blk_plus_stmt: Stmt = comptime .{ .expression = blk_plus };

    try expectStepBody(
        &.{
            .{ .expression = comptime dsl.callExpr(switch_expr, &.{dsl.ident("arg")}) },
            .{ .expression = switch_field },
            .{ .expression = comptime dsl.field(.{ .block = ref(Block{}) }, "field") },
            .{ .expression = comptime dsl.field(blk_plus, "field") },
            setStmt(comptime dsl.deref(blk_expr), short_val),
            dsl.assignStmt(.add, switch_expr, one),
            .{ .expression = .{ .@"comptime" = ref(blk_plus) } },
            .{ .expression = comptime ifExpr(flag_id, short_val, switch_field) },
            .{ .@"defer" = stmtBody(switch_stmt) },
            .{ .@"errdefer" = stmtBody(switch_stmt) },
            .{ .@"comptime" = stmtBody(switch_stmt) },
            ifStmt(flag_id, stmtBody(blk_plus_stmt), stmtBody(prong_val)),
        },
        \\pub fn step(acc: u32, rhs: u32) void {
        \\    (switch (sel) { else => val, }(arg));
        \\    (switch (sel) { else => val, }.field);
        \\    ({}).field;
        \\    (ptr_blk: { break :ptr_blk val; } + 1).field;
        \\    (ptr_blk: { break :ptr_blk val; }.*) = val;
        \\    (switch (sel) { else => val, }) += 1;
        \\    (comptime ptr_blk: { break :ptr_blk val; } + 1);
        \\    (if (flag) val else switch (sel) { else => val, }.field);
        \\    defer switch (sel) { else => val, };
        \\    errdefer switch (sel) { else => val, };
        \\    comptime switch (sel) { else => val, };
        \\    if (flag) (ptr_blk: { break :ptr_blk val; } + 1) else val;
        \\}
        ,
    );
}

test "compiled control-flow smoke module executes accurately at runtime" {
    try testing.expectEqual(@as(u64, 11), generated_smoke.selectPlusOne(true, 10, 20));
    try testing.expectEqual(@as(u64, 21), generated_smoke.selectPlusOne(false, 10, 20));
    for ([_]struct { i64, u8 }{ .{ -5, 1 }, .{ 0, 2 }, .{ 9, 3 } }) |case| {
        try testing.expectEqual(case[1], generated_smoke.classifyValue(case[0]));
        try testing.expectEqual(case[1], generated_smoke.classifyBranch(case[0]));
    }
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

fn emitControlFlowSweep(alloc: Allocator) !void {
    const sweep_statements = [_]Stmt{
        dsl.constDecl("chosen", null, bin(.add, simple_if, one)),
        .{ .@"for" = .{
            .is_inline = true,
            .inputs = &.{ .{ .expression = items_id }, rangeInput(zero, eight) },
            .captures = &.{ cap("item", true), cap("index", false) },
            .body = step_body,
            .else_body = alt_body,
        } },
        .{ .@"while" = .{
            .condition = ref(bin(.less_than, idx_id, limit_id)),
            .payload_capture = cap("item", false),
            .continue_expression = &index_step,
            .body = blockBody(&.{
                ifStmt(cond_id, stmtBody(contStmt(null, null)), stmtBody(breakStmt(null, null))),
            }),
            .else_branch = .{ .capture = "err", .body = done_body },
        } },
    };
    try helpers.renderAndFree(alloc, makeFunc(&sweep_statements), "sweep", .public);
}

fn extendedControlFlowOomScenario(alloc: Allocator) !void {
    var bld = Builder.init(alloc);
    defer bld.deinit();
    const ops: Bld = .{ .builder = &bld };

    const one_val = try bld.uint(1);
    const zero_val = try bld.uint(0);
    const fallback = try ops.bin(.@"orelse", try bld.ident("maybe_seed"), one_val);
    const guarded = try bld.expr(.@"catch", .{
        .left = try bld.ident("acc"),
        .capture = "err",
        .right = try bld.expr(.@"return", zero_val),
    });
    const brk_expr = try bld.expr(.@"break", &.{ .label = "step_blk", .value = guarded.* });
    const blk_val = try bld.expr(.block, &.{
        .label = "step_blk",
        .statements = &.{try bld.stmt(.expression, brk_expr.*)},
    });
    const range_item: ControlFlow.SwitchCaseItem = .{
        .range = .{ .start = zero_val.*, .end = one_val.* },
    };
    const switch_expr = try bld.expr(.@"switch", &.{
        .label = "dispatch",
        .condition = try bld.ident("opcode"),
        .prongs = &.{
            prong(&.{range_item}, try ops.exprBody(blk_val.*)),
            prong(null, try ops.exprBody(fallback.*)),
        },
    });
    const u32_ty = try bld.identRaw("u32");
    const func = try bld.create(FnDecl, .{
        .parameters = &.{
            Bld.param("opcode", (try bld.identRaw("u8")).*, .none),
            Bld.param("maybe_seed", (try ops.optType(u32_ty)).*, .none),
        },
        .return_type = u32_ty.*,
        .body = .{ .statements = &.{
            try bld.stmt(.@"comptime", .{ .block = .{} }),
            try bld.stmt(.declaration, .{
                .name = "slot",
                .declaration = .{
                    .kind = .variable,
                    .is_comptime = true,
                    .type_expression = (try bld.identRaw("usize")).*,
                    .value = zero_val.*,
                },
            }),
            try ops.assignStmt(.add, (try bld.ident("slot")).*, one_val.*),
            try bld.stmt(.@"defer", .{ .block = .{} }),
            try bld.stmt(.@"errdefer", .{ .block = .{} }),
            try ops.retStmt(switch_expr),
        } },
    });
    var context = try AstContext.init(alloc);
    defer context.deinit(alloc);
    try context.emitChecked(alloc, func, "run", .public);
    try helpers.finishAndRender(alloc, &context);
}

test "Builder, Validation diagnostics, and OOM sweeps cover control-flow constructs" {
    const bad_catch = comptime catchExpr(short_val, "u32", alt_id);
    try helpers.expectValidationRejected(
        .{ .expression = &bad_catch },
        error.InvalidIdentifier,
        .invalid_capture,
        "catch.capture",
    );

    const bad_blk: Block = .{ .label = "bad label" };
    const bad_blk_expr: Expr = .{ .block = &bad_blk };
    try helpers.expectValidationRejected(
        .{ .expression = &bad_blk_expr },
        error.InvalidIdentifier,
        .invalid_identifier,
        "block -> label",
    );

    var cyclic: Expr = .{ .identifier = "seed" };
    cyclic = .{
        .binary = .{ .operator = .@"orelse", .left = ref(short_val), .right = &cyclic },
    };
    try testing.expectError(
        error.CycleDetected,
        Validation.validate(testing.allocator, .{ .expression = &cyclic }, .{}, null),
    );

    try helpers.checkAllocationFailures(emitControlFlowSweep, .{});
    try helpers.checkAllocationFailures(extendedControlFlowOomScenario, .{});
}
