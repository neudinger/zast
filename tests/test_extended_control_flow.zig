//! Extended control flow, statements, labels, `switch`, `comptime`, `orelse`,
//! `catch`, `defer`, `errdefer`, and compound assignments (`ZAST-09` Part 1).
//!
//! ## Coverage
//!
//! - Batch 9A: all 17 `CompoundAssignOperator` variants, conditional target
//!   grouping, compound continue clauses in `while`, and compound assignment statements.
//! - Batch 9B: local `comptime var`, `comptime { ... }`, `comptime stmt;`,
//!   `comptime expr` precedence across binary/type/target slots, and rejection of
//!   `comptime const` or non-local `comptime var` (`InvalidComptimeDeclaration`).
//! - Batch 9C: labeled blocks, labeled loops, labeled `switch` (`main_token`
//!   parity), `Expression.block` precedence (labeled vs unlabeled), labeled
//!   `break`/`continue` statements, and `Expression` jump forms (`return`/`break`/`continue`).
//! - Batch 9D: `switch` expressions and statements, empty/single/multi/range
//!   (including dot-leading enum bounds) and `inline` prongs, captures, and
//!   `InvalidSwitchProng` / `InvalidBranchStatement` rejections.
//! - Batch 9E: `orelse` and `catch` (with/without `|err|`) compositional
//!   grammar-boundary matrix (operators, slice dot bounds, type slots, greedy RHS
//!   and LHS chains), plus block/statement `defer` and `errdefer`.
//! - `Validation`, `Diagnostics`, `Builder` cloning/escaping, and OOM sweeps.

const std = @import("std");
const testing = std.testing;
const zast = @import("zast");
const helpers = @import("helpers.zig");
const Ast = std.zig.Ast;
const AstContext = zast.AstContext;
const Block = zast.Block;
const Builder = zast.Builder;
const ControlFlow = zast.ControlFlow;
const Declaration = zast.Declaration;
const Diagnostics = zast.Diagnostics;
const Expression = zast.Expression;
const FunctionDeclaration = zast.FunctionDeclaration;
const Container = zast.Container;
const Validation = zast.Validation;

fn expectDeclConstructed(
    allocator: std.mem.Allocator,
    description: anytype,
    name: []const u8,
    expected_source: [:0]const u8,
) !void {
    var context = try AstContext.init(allocator);
    defer context.deinit(allocator);
    try context.emitChecked(allocator, description, name, .public);
    var owned = try context.finishOwned(allocator);
    defer owned.deinit(allocator);
    try helpers.expectConstructedAst(allocator, &owned.tree, expected_source);
}

fn expectFnBody(
    allocator: std.mem.Allocator,
    statements: []const Block.Statement,
    expected_source: [:0]const u8,
) !void {
    const func: FunctionDeclaration = .{
        .parameters = &.{
            .{ .name = "acc", .type_spec = .{ .explicit = .{ .identifier = "u32" } } },
            .{ .name = "rhs", .type_spec = .{ .explicit = .{ .identifier = "u32" } } },
        },
        .return_type = .{ .identifier = "void" },
        .body = .{ .statements = statements },
    };
    try expectDeclConstructed(allocator, &func, "step", expected_source);
}

test "Batch 9A: all 17 compound assignment operators, grouping, and while continue" {
    const allocator = testing.allocator;
    const target: Expression = .{ .identifier = "acc" };
    const rhs: Expression = .{ .identifier = "rhs" };
    const cases = [_]struct { Block.CompoundAssignOperator, Ast.Node.Tag, []const u8 }{
        .{ .add, .assign_add, "+=" },
        .{ .sub, .assign_sub, "-=" },
        .{ .mul, .assign_mul, "*=" },
        .{ .div, .assign_div, "/=" },
        .{ .mod, .assign_mod, "%=" },
        .{ .add_wrap, .assign_add_wrap, "+%=" },
        .{ .sub_wrap, .assign_sub_wrap, "-%=" },
        .{ .mul_wrap, .assign_mul_wrap, "*%=" },
        .{ .add_sat, .assign_add_sat, "+|=" },
        .{ .sub_sat, .assign_sub_sat, "-|=" },
        .{ .mul_sat, .assign_mul_sat, "*|=" },
        .{ .bit_and, .assign_bit_and, "&=" },
        .{ .bit_or, .assign_bit_or, "|=" },
        .{ .bit_xor, .assign_bit_xor, "^=" },
        .{ .shl, .assign_shl, "<<=" },
        .{ .shl_sat, .assign_shl_sat, "<<|=" },
        .{ .shr, .assign_shr, ">>=" },
    };
    for (cases) |entry| {
        const expected = try std.fmt.allocPrintSentinel(
            allocator,
            "pub fn step(acc: u32, rhs: u32) void {{ acc {s} rhs; }}",
            .{entry[2]},
            0,
        );
        defer allocator.free(expected);
        const stmt: Block.Statement = .{ .assignment = .{
            .operator = entry[0],
            .target = target,
            .value = rhs,
        } };
        var context = try AstContext.init(allocator);
        defer context.deinit(allocator);
        const func: FunctionDeclaration = .{
            .parameters = &.{
                .{ .name = "acc", .type_spec = .{ .explicit = .{ .identifier = "u32" } } },
                .{ .name = "rhs", .type_spec = .{ .explicit = .{ .identifier = "u32" } } },
            },
            .return_type = .{ .identifier = "void" },
            .body = .{ .statements = &.{stmt} },
        };
        try context.emitChecked(allocator, &func, "step", .public);
        var owned = try context.finishOwned(allocator);
        defer owned.deinit(allocator);
        try helpers.expectConstructedAst(allocator, &owned.tree, expected);
        const node_tags = owned.tree.nodes.items(.tag);
        try testing.expect(std.mem.indexOfScalar(Ast.Node.Tag, node_tags, entry[1]) != null);
    }

    // Conditional target groups safely, and while continue supports compound assignment.
    const flag: Expression = .{ .identifier = "flag" };
    const left_ptr: Expression = .{ .deref = &target };
    const right_ptr: Expression = .{ .deref = &rhs };
    const cond_if: ControlFlow.IfExpression = .{
        .condition = &flag,
        .then_expression = &left_ptr,
        .else_expression = &right_ptr,
    };
    const zero: Expression = .{ .integer_literal = "0" };
    const one: Expression = .{ .integer_literal = "1" };
    const gt_zero: Expression = .{ .binary = .{
        .operator = .greater_than,
        .left = &target,
        .right = &zero,
    } };
    const cont_sub: ControlFlow.ContinueExpression = .{ .assignment = .{
        .operator = .sub,
        .target = target,
        .value = one,
    } };
    try expectFnBody(
        allocator,
        &.{
            .{ .assignment = .{
                .operator = .add_wrap,
                .target = .{ .@"if" = &cond_if },
                .value = one,
            } },
            .{ .@"while" = .{
                .condition = &gt_zero,
                .continue_expression = &cont_sub,
                .body = .{ .block = .{} },
            } },
        },
        \\pub fn step(acc: u32, rhs: u32) void {
        \\    (if (flag) acc.* else rhs.*) +%= 1;
        \\    while (acc > 0) : (acc -= 1) {}
        \\}
        ,
    );
}

test "Batch 9B: comptime expressions, statements, comptime var, and rejection rules" {
    const allocator = testing.allocator;
    const lhs: Expression = .{ .identifier = "acc" };
    const rhs: Expression = .{ .identifier = "rhs" };
    const one: Expression = .{ .integer_literal = "1" };
    const sum: Expression = .{ .binary = .{ .operator = .add, .left = &lhs, .right = &rhs } };
    const comp_sum: Expression = .{ .@"comptime" = &sum };
    const comp_lhs: Expression = .{ .@"comptime" = &lhs };
    const comp_plus_rhs: Expression = .{ .binary = .{
        .operator = .add,
        .left = &comp_lhs,
        .right = &rhs,
    } };
    const comp_deref: Expression = .{ .deref = &comp_lhs };
    const slot_id: Expression = .{ .identifier = "slot" };
    const comp_assign: Block.Statement = .{ .assignment = .{
        .operator = .add,
        .target = slot_id,
        .value = one,
    } };

    try expectFnBody(
        allocator,
        &.{
            .{ .@"comptime" = .{ .block = .{ .statements = &.{
                .{ .expression = .{ .builtin_call = .{
                    .name = "@compileLog",
                    .arguments = &.{one},
                } } },
            } } } },
            .{ .declaration = .{
                .name = "slot",
                .declaration = .{
                    .kind = .variable,
                    .is_comptime = true,
                    .type_expression = .{ .identifier = "usize" },
                    .value = .{ .integer_literal = "0" },
                },
            } },
            .{ .@"comptime" = .{ .statement = &comp_assign } },
            .{ .declaration = .{ .name = "first", .declaration = .{ .value = comp_sum } } },
            .{ .declaration = .{ .name = "second", .declaration = .{ .value = comp_plus_rhs } } },
            .{ .assignment = .{ .target = comp_deref, .value = one } },
        },
        \\pub fn step(acc: u32, rhs: u32) void {
        \\    comptime {
        \\        @compileLog(1);
        \\    }
        \\    comptime var slot: usize = 0;
        \\    comptime slot += 1;
        \\    const first = comptime acc + rhs;
        \\    const second = (comptime acc) + rhs;
        \\    (comptime acc).* = 1;
        \\}
        ,
    );

    // Type-annotation slot groups `comptime` cleanly.
    const type_sig: FunctionDeclaration = .{ .return_type = comp_sum };
    try expectDeclConstructed(
        allocator,
        Declaration{ .value = Expression.fromType(&type_sig) },
        "Sig",
        "pub const Sig = fn () (comptime acc + rhs);",
    );

    // Invalid comptime declarations fail pre-write in both raw emit and Validation.
    const root_comptime_var: Declaration = .{
        .kind = .variable,
        .is_comptime = true,
        .value = one,
    };
    const comptime_const: Declaration = .{
        .kind = .constant,
        .is_comptime = true,
        .value = one,
    };
    const bad_struct: Container = .{
        .kind = .{ .@"struct" = .{} },
        .members = &.{
            .{ .declaration = .{ .name = "bad", .declaration = root_comptime_var } },
        },
    };
    const bad_local_fn: FunctionDeclaration = .{ .body = .{ .statements = &.{
        .{ .declaration = .{ .name = "bad", .declaration = comptime_const } },
    } } };

    var raw_ctx = try AstContext.init(allocator);
    defer raw_ctx.deinit(allocator);
    try testing.expectError(
        error.InvalidComptimeDeclaration,
        root_comptime_var.emit(allocator, &raw_ctx, "bad", .private),
    );
    try testing.expectError(
        error.InvalidComptimeDeclaration,
        bad_struct.emit(allocator, &raw_ctx, "BadStruct", .public),
    );
    try testing.expectError(
        error.InvalidComptimeDeclaration,
        Validation.validate(allocator, &root_comptime_var, .{}, null),
    );
    try testing.expectError(
        error.InvalidComptimeDeclaration,
        Validation.validate(allocator, &bad_struct, .{}, null),
    );
    try testing.expectError(
        error.InvalidComptimeDeclaration,
        Validation.validate(allocator, &bad_local_fn, .{}, null),
    );
}

test "Batch 9C: labeled blocks, loops, block expressions, and jump forms" {
    const allocator = testing.allocator;
    const acc: Expression = .{ .identifier = "acc" };
    const rhs: Expression = .{ .identifier = "rhs" };
    const one: Expression = .{ .integer_literal = "1" };
    const zero: Expression = .{ .integer_literal = "0" };
    const four: Expression = .{ .integer_literal = "4" };

    const val_blk: Block = .{
        .label = "val_blk",
        .statements = &.{.{ .@"break" = .{
            .label = "val_blk",
            .value = .{ .binary = .{ .operator = .add_wrap, .left = &acc, .right = &rhs } },
        } }},
    };
    const blk_expr: Expression = .{ .block = &val_blk };
    const blk_field: Expression = .{ .field_access = .{ .base = &blk_expr, .name = "value" } };

    // Unlabeled block expression groups under suffix `.field` but stays flat in `+`.
    const plain_blk: Block = .{ .statements = &.{.{ .expression = one }} };
    const plain_expr: Expression = .{ .block = &plain_blk };
    const plain_field: Expression = .{ .field_access = .{ .base = &plain_expr, .name = "len" } };
    const plain_sum: Expression = .{ .binary = .{
        .operator = .add,
        .left = &plain_expr,
        .right = &one,
    } };

    const flag: Expression = .{ .identifier = "flag" };
    const cont_outer: Block.Statement = .{ .@"continue" = .{ .label = "outer_for" } };
    const brk_outer: Block.Statement = .{ .@"break" = .{ .label = "outer_while" } };

    try expectFnBody(
        allocator,
        &.{
            .{ .declaration = .{ .name = "labeled_val", .declaration = .{ .value = blk_field } } },
            .{ .declaration = .{ .name = "plain_val", .declaration = .{ .value = plain_field } } },
            .{ .declaration = .{ .name = "plain_sum", .declaration = .{ .value = plain_sum } } },
            .{ .@"for" = .{
                .label = "outer_for",
                .is_inline = true,
                .inputs = &.{.{ .range = .{ .start = zero, .end = four } }},
                .captures = &.{.{ .name = "lane" }},
                .body = .{ .block = .{ .statements = &.{
                    .{ .@"if" = .{
                        .condition = &flag,
                        .then_body = .{ .statement = &cont_outer },
                    } },
                } } },
            } },
            .{ .@"while" = .{
                .label = "outer_while",
                .condition = &flag,
                .body = .{ .block = .{ .statements = &.{
                    .{ .@"if" = .{
                        .condition = &flag,
                        .then_body = .{ .statement = &brk_outer },
                    } },
                } } },
            } },
        },
        \\pub fn step(acc: u32, rhs: u32) void {
        \\    const labeled_val = val_blk: {
        \\        break :val_blk acc +% rhs;
        \\    }.value;
        \\    const plain_val = ({
        \\        1;
        \\    }).len;
        \\    const plain_sum = {
        \\        1;
        \\    } + 1;
        \\    outer_for: inline for (0..4) |lane| {
        \\        if (flag) continue :outer_for;
        \\    }
        \\    outer_while: while (flag) {
        \\        if (flag) break :outer_while;
        \\    }
        \\}
        ,
    );
}

test "Batch 9D: switch expressions, statements, ranges, inline prongs, and validation" {
    const allocator = testing.allocator;
    const tag_expr: Expression = .{ .identifier = "tag" };
    const acc: Expression = .{ .identifier = "acc" };
    const one: Expression = .{ .integer_literal = "1" };
    const two: Expression = .{ .integer_literal = "2" };
    const three: Expression = .{ .integer_literal = "3" };
    const cont_sw: Block.Statement = .{ .@"continue" = .{
        .label = "dispatch",
        .value = .{ .enum_literal = "gamma" },
    } };
    const expr_one: Block.Statement = .{ .expression = one };
    const expr_two: Block.Statement = .{ .expression = two };
    const expr_three: Block.Statement = .{ .expression = three };
    const add_one: Block.Statement = .{ .assignment = .{
        .operator = .add,
        .target = acc,
        .value = one,
    } };

    const labeled_sw: ControlFlow.Switch = .{
        .label = "dispatch",
        .condition = &tag_expr,
        .prongs = &.{
            .{
                .items = &.{
                    .{ .range = .{
                        .start = .{ .enum_literal = "alpha" },
                        .end = .{ .enum_literal = "beta" },
                    } },
                    .{ .expression = .{ .enum_literal = "delta" } },
                },
                .body = .{ .statement = &cont_sw },
            },
            .{
                .is_inline = true,
                .items = &.{.{ .expression = .{ .enum_literal = "gamma" } }},
                .capture = .{ .name = "item", .by_pointer = true },
                .body = .{ .statement = &expr_three },
            },
            .{
                .is_inline = true,
                .items = null,
                .body = .{ .statement = &expr_one },
            },
        },
    };
    const empty_sw: ControlFlow.Switch = .{
        .condition = &tag_expr,
        .prongs = &.{},
        .trailing_comma = true,
    };
    const no_comma_sw: ControlFlow.Switch = .{
        .condition = &tag_expr,
        .prongs = &.{
            .{ .items = &.{.{ .expression = one }}, .body = .{ .statement = &add_one } },
            .{ .items = null, .body = .{ .block = .{ .statements = &.{expr_two} } } },
        },
        .trailing_comma = false,
    };

    try expectFnBody(
        allocator,
        &.{
            .{ .declaration = .{
                .name = "res",
                .declaration = .{ .value = .{ .@"switch" = &labeled_sw } },
            } },
            .{ .@"switch" = empty_sw },
            .{ .@"switch" = no_comma_sw },
        },
        \\pub fn step(acc: u32, rhs: u32) void {
        \\    const res = dispatch: switch (tag) {
        \\        .alpha ... .beta, .delta => continue :dispatch .gamma,
        \\        inline .gamma => |*item| 3,
        \\        inline else => 1,
        \\    };
        \\    switch (tag) {}
        \\    switch (tag) {
        \\        1 => acc += 1,
        \\        else => {
        \\            2;
        \\        }
        \\    }
        \\}
        ,
    );

    // Invalid switch prongs fail cleanly before emission and in Validation.
    const empty_prong: ControlFlow.Switch = .{
        .condition = &tag_expr,
        .prongs = &.{.{ .items = &.{}, .body = .{ .statement = &expr_one } }},
    };
    const bad_decl: Block.Statement = .{ .declaration = .{
        .name = "bad",
        .declaration = .{ .value = one },
    } };
    const decl_prong: ControlFlow.Switch = .{
        .condition = &tag_expr,
        .prongs = &.{.{ .items = null, .body = .{ .statement = &bad_decl } }},
    };

    var ctx = try AstContext.init(allocator);
    defer ctx.deinit(allocator);
    try testing.expectError(
        error.InvalidSwitchProng,
        ControlFlow.emit(empty_prong, allocator, &ctx),
    );
    try testing.expectError(
        error.InvalidBranchStatement,
        ControlFlow.emit(decl_prong, allocator, &ctx),
    );
    try testing.expectEqual(@as(usize, 0), ctx.tokens.len);

    var diag: ?Diagnostics.Diagnostic = null;
    defer if (diag) |*item| item.deinit(allocator);
    try testing.expectError(
        error.InvalidSwitchProng,
        Validation.validate(allocator, Expression{ .@"switch" = &empty_prong }, .{}, &diag),
    );
    try testing.expectEqualStrings("switch -> prongs[0]", diag.?.path);
}

test "Batch 9E: orelse, catch grammar-boundary matrix, defer, and errdefer" {
    const allocator = testing.allocator;
    const opt: Expression = .{ .identifier = "opt" };
    const fall: Expression = .{ .identifier = "fall" };
    const alt: Expression = .{ .identifier = "alt" };
    const mask: Expression = .{ .identifier = "mask" };
    const zero: Expression = .{ .integer_literal = "0" };
    const one: Expression = .{ .integer_literal = "1" };
    const dot_enum: Expression = .{ .enum_literal = "zero" };
    const data_id: Expression = .{ .identifier = "data" };

    const or_chain_left: Expression = .{
        .binary = .{ .operator = .@"orelse", .left = &opt, .right = &fall },
    };
    const catch_cap: Expression = .{ .@"catch" = .{
        .left = &opt,
        .capture = "err",
        .right = &fall,
    } };
    const bit_or: Expression = .{ .binary = .{
        .operator = .bit_or,
        .left = &opt,
        .right = &mask,
    } };
    const eq_expr: Expression = .{ .binary = .{
        .operator = .equal_equal,
        .left = &opt,
        .right = &mask,
    } };
    const add_expr: Expression = .{ .binary = .{ .operator = .add, .left = &fall, .right = &one } };
    const ret_expr: Expression = .{ .@"return" = &zero };
    const err_id: Expression = .{ .identifier = "err" };
    const ret_err: Expression = .{ .@"return" = &err_id };
    const brk_val: Block.Jump = .{ .label = "blk", .value = zero };
    const brk_expr: Expression = .{ .@"break" = &brk_val };
    const orelse_ret: Expression = .{
        .binary = .{ .operator = .@"orelse", .left = &opt, .right = &ret_expr },
    };
    const dot_orelse: Expression = .{
        .binary = .{ .operator = .@"orelse", .left = &dot_enum, .right = &fall },
    };

    const expr_cases = [_]helpers.ExpressionCase{
        .{
            .expression = .{
                .binary = .{ .operator = .@"orelse", .left = &or_chain_left, .right = &alt },
            },
            .source = "pub const Generated = opt orelse fall orelse alt;",
        },
        .{
            .expression = .{
                .binary = .{ .operator = .@"orelse", .left = &opt, .right = &or_chain_left },
            },
            .source = "pub const Generated = opt orelse (opt orelse fall);",
        },
        .{
            .expression = .{
                .binary = .{ .operator = .@"orelse", .left = &bit_or, .right = &alt },
            },
            .source = "pub const Generated = (opt | mask) orelse alt;",
        },
        .{
            .expression = .{
                .binary = .{ .operator = .@"orelse", .left = &eq_expr, .right = &alt },
            },
            .source = "pub const Generated = (opt == mask) orelse alt;",
        },
        .{
            .expression = .{
                .binary = .{ .operator = .@"orelse", .left = &opt, .right = &add_expr },
            },
            .source = "pub const Generated = opt orelse fall + 1;",
        },
        .{
            .expression = .{ .@"catch" = .{ .left = &or_chain_left, .right = &alt } },
            .source = "pub const Generated = (opt orelse fall) catch alt;",
        },
        .{
            .expression = .{ .@"catch" = .{ .left = &opt, .capture = "err", .right = &ret_err } },
            .source = "pub const Generated = opt catch |err| return err;",
        },
        .{
            .expression = .{
                .binary = .{ .operator = .@"orelse", .left = &opt, .right = &brk_expr },
            },
            .source = "pub const Generated = opt orelse break :blk 0;",
        },
        .{
            .expression = .{
                .binary = .{ .operator = .@"orelse", .left = &orelse_ret, .right = &alt },
            },
            .source = "pub const Generated = (opt orelse return 0) orelse alt;",
        },
        .{
            .expression = .{ .slice = .{ .base = &data_id, .start = &zero, .end = &dot_orelse } },
            .source = "pub const Generated = data[0..(.zero orelse fall)];",
        },
        .{
            .expression = .{ .binary = .{ .operator = .add, .left = &catch_cap, .right = &one } },
            .source = "pub const Generated = (opt catch |err| fall) + 1;",
        },
    };
    for (expr_cases) |case| {
        try expectDeclConstructed(
            allocator,
            Declaration{ .value = case.expression },
            "Generated",
            case.source,
        );
    }

    // Type-annotation slot groups `orelse` cleanly.
    const orelse_fn: FunctionDeclaration = .{ .return_type = or_chain_left };
    try expectDeclConstructed(
        allocator,
        Declaration{ .value = Expression.fromType(&orelse_fn) },
        "Callback",
        "pub const Callback = fn () (opt orelse fall);",
    );

    // `defer` and `errdefer` in block and single-statement forms.
    const set_zero: Block.Statement = .{ .assignment = .{ .target = opt, .value = zero } };
    const defer_stmt: Block.Statement = .{ .@"defer" = .{ .statement = &set_zero } };
    try expectFnBody(
        allocator,
        &.{
            defer_stmt,
            .{ .@"defer" = .{ .block = .{ .statements = &.{set_zero} } } },
            .{ .@"errdefer" = .{ .statement = &set_zero } },
            .{ .@"errdefer" = .{ .block = .{ .statements = &.{set_zero} } } },
        },
        \\pub fn step(acc: u32, rhs: u32) void {
        \\    defer opt = 0;
        \\    defer {
        \\        opt = 0;
        \\    }
        \\    errdefer opt = 0;
        \\    errdefer {
        \\        opt = 0;
        \\    }
        \\}
        ,
    );

    // `defer`/`errdefer` are rejected in unbraced `if` / `else` branches.
    const bad_if: Block.Statement = .{ .@"if" = .{
        .condition = &opt,
        .then_body = .{ .block = .{} },
        .else_branch = .{ .body = .{ .statement = &defer_stmt } },
    } };
    try testing.expectError(
        error.InvalidBranchStatement,
        Validation.validate(allocator, Block{ .statements = &.{bad_if} }, .{}, null),
    );
}

test "Regressions: control-flow binary leaks, statement-leading switch/block, and branch switch" {
    const allocator = testing.allocator;
    const flag: Expression = .{ .identifier = "flag" };
    const maybe: Expression = .{ .identifier = "maybe" };
    const alt_val: Expression = .{ .identifier = "alt" };
    const other: Expression = .{ .identifier = "other" };
    const sel: Expression = .{ .identifier = "sel" };
    const arg: Expression = .{ .identifier = "arg" };
    const val: Expression = .{ .identifier = "val" };
    const one: Expression = .{ .integer_literal = "1" };

    // Finding 1: control-flow right operand of `orelse`/`catch` nested inside `and`/`or`/`==`.
    const ret_alt: Expression = .{ .@"return" = &alt_val };
    const orelse_ret: Expression = .{
        .binary = .{ .operator = .@"orelse", .left = &maybe, .right = &ret_alt },
    };
    const catch_ret: Expression = .{ .@"catch" = .{
        .left = &maybe,
        .capture = "err",
        .right = &ret_alt,
    } };
    const and_orelse: Expression = .{ .binary = .{
        .operator = .bool_and,
        .left = &flag,
        .right = &orelse_ret,
    } };
    const eq_catch: Expression = .{ .binary = .{
        .operator = .equal_equal,
        .left = &flag,
        .right = &catch_ret,
    } };
    const or_and_orelse: Expression = .{ .binary = .{
        .operator = .bool_or,
        .left = &flag,
        .right = &and_orelse,
    } };

    const prec_cases = [_]helpers.ExpressionCase{
        .{
            .expression = .{ .binary = .{
                .operator = .bool_or,
                .left = &and_orelse,
                .right = &other,
            } },
            .source = "pub const Generated = (flag and maybe orelse return alt) or other;",
        },
        .{
            .expression = .{ .binary = .{
                .operator = .bool_and,
                .left = &eq_catch,
                .right = &other,
            } },
            .source = "pub const Generated = (flag == maybe catch |err| return alt) and other;",
        },
        .{
            .expression = .{ .binary = .{
                .operator = .bool_or,
                .left = &or_and_orelse,
                .right = &other,
            } },
            .source = "pub const Generated = (flag or flag and maybe orelse return alt) or other;",
        },
    };
    for (prec_cases) |case| {
        try expectDeclConstructed(
            allocator,
            Declaration{ .value = case.expression },
            "Generated",
            case.source,
        );
    }

    // Findings 2 & 3: statement-leading switch/block and switch in defer/errdefer/comptime.
    const prong_val: Block.Statement = .{ .expression = val };
    const sel_switch: ControlFlow.Switch = .{
        .condition = &sel,
        .prongs = &.{.{ .items = null, .body = .{ .statement = &prong_val } }},
    };
    const sw_expr: Expression = .{ .@"switch" = &sel_switch };
    const val_blk: Block = .{
        .label = "ptr_blk",
        .statements = &.{.{ .@"break" = .{ .label = "ptr_blk", .value = val } }},
    };
    const blk_expr: Expression = .{ .block = &val_blk };
    const sw_call: Expression = .{ .call = .{ .callee = &sw_expr, .arguments = &.{arg} } };
    const sw_field: Expression = .{ .field_access = .{ .base = &sw_expr, .name = "field" } };
    const blk_deref: Expression = .{ .deref = &blk_expr };
    const blk_plus: Expression = .{ .binary = .{
        .operator = .add,
        .left = &blk_expr,
        .right = &one,
    } };
    const plain_blk: Block = .{};
    const plain_blk_expr: Expression = .{ .block = &plain_blk };
    const plain_blk_field: Expression = .{ .field_access = .{
        .base = &plain_blk_expr,
        .name = "field",
    } };
    const blk_plus_field: Expression = .{ .field_access = .{
        .base = &blk_plus,
        .name = "field",
    } };
    const sw_stmt: Block.Statement = .{ .expression = sw_expr };
    const blk_plus_stmt: Block.Statement = .{ .expression = blk_plus };
    const if_else_sw_field: ControlFlow.IfExpression = .{
        .condition = &flag,
        .then_expression = &val,
        .else_expression = &sw_field,
    };

    try expectFnBody(
        allocator,
        &.{
            .{ .expression = sw_call },
            .{ .expression = sw_field },
            .{ .expression = plain_blk_field },
            .{ .expression = blk_plus_field },
            .{ .assignment = .{ .target = blk_deref, .value = val } },
            .{ .assignment = .{ .operator = .add, .target = sw_expr, .value = one } },
            .{ .expression = .{ .@"comptime" = &blk_plus } },
            .{ .expression = .{ .@"if" = &if_else_sw_field } },
            .{ .@"defer" = .{ .statement = &sw_stmt } },
            .{ .@"errdefer" = .{ .statement = &sw_stmt } },
            .{ .@"comptime" = .{ .statement = &sw_stmt } },
            .{ .@"if" = .{
                .condition = &flag,
                .then_body = .{ .statement = &blk_plus_stmt },
                .else_branch = .{ .body = .{ .statement = &prong_val } },
            } },
        },
        \\pub fn step(acc: u32, rhs: u32) void {
        \\    (switch (sel) {
        \\        else => val,
        \\    }(arg));
        \\    (switch (sel) {
        \\        else => val,
        \\    }.field);
        \\    ({}).field;
        \\    (ptr_blk: {
        \\        break :ptr_blk val;
        \\    } + 1).field;
        \\    (ptr_blk: {
        \\        break :ptr_blk val;
        \\    }.*) = val;
        \\    (switch (sel) {
        \\        else => val,
        \\    }) += 1;
        \\    (comptime ptr_blk: {
        \\        break :ptr_blk val;
        \\    } + 1);
        \\    (if (flag) val else switch (sel) {
        \\        else => val,
        \\    }.field);
        \\    defer switch (sel) {
        \\        else => val,
        \\    };
        \\    errdefer switch (sel) {
        \\        else => val,
        \\    };
        \\    comptime switch (sel) {
        \\        else => val,
        \\    };
        \\    if (flag) (ptr_blk: {
        \\        break :ptr_blk val;
        \\    } + 1) else val;
        \\}
        ,
    );
}

test "Builder, Validation diagnostics, and OOM sweeps cover Step 9 constructs" {
    const allocator = testing.allocator;

    // Validation catches invalid catch capture and invalid block label with exact codes.
    const id_a: Expression = .{ .identifier = "val" };
    const id_b: Expression = .{ .identifier = "alt" };
    var diag: ?Diagnostics.Diagnostic = null;
    defer if (diag) |*item| item.deinit(allocator);
    try testing.expectError(
        error.InvalidIdentifier,
        Validation.validate(
            allocator,
            Expression{ .@"catch" = .{ .left = &id_a, .capture = "u32", .right = &id_b } },
            .{},
            &diag,
        ),
    );
    try testing.expectEqual(Diagnostics.Code.invalid_capture, diag.?.code);
    diag.?.deinit(allocator);
    diag = null;

    const bad_blk: Block = .{ .label = "bad label" };
    try testing.expectError(
        error.InvalidIdentifier,
        Validation.validate(allocator, Expression{ .block = &bad_blk }, .{}, &diag),
    );
    try testing.expectEqual(Diagnostics.Code.invalid_identifier, diag.?.code);
    try testing.expectEqualStrings("block -> block.label", diag.?.path);

    // Cycle through binary `orelse` fails with CycleDetected.
    var cyclic: Expression = .{ .identifier = "seed" };
    cyclic = .{ .binary = .{ .operator = .@"orelse", .left = &id_a, .right = &cyclic } };
    try testing.expectError(
        error.CycleDetected,
        Validation.validate(allocator, &cyclic, .{}, null),
    );

    // OOM sweep over Builder + emitChecked + finishOwned using all Step 9 features.
    try testing.checkAllAllocationFailures(allocator, step9AllocationScenario, .{});
}

fn step9AllocationScenario(backing_allocator: std.mem.Allocator) !void {
    var failing_state = testing.FailingAllocator.init(
        backing_allocator,
        .{ .resize_fail_index = 0 },
    );
    const allocator = failing_state.allocator();

    var builder = Builder.init(allocator);
    defer builder.deinit();

    const opcode = try builder.ident("opcode");
    const seed = try builder.ident("maybe_seed");
    const acc = try builder.ident("acc");
    const one = try builder.uint(1);
    const zero = try builder.uint(0);
    const slot = try builder.ident("slot");

    const fallback = try builder.binary(.@"orelse", seed, one);
    const ret_zero = try builder.expr(.@"return", zero);
    const guarded = try builder.expr(.@"catch", .{
        .left = acc,
        .capture = "err",
        .right = ret_zero,
    });
    const blk_val = try builder.expr(.block, .{
        .label = "step_blk",
        .statements = &.{
            try builder.stmt(.@"break", .{ .label = "step_blk", .value = guarded }),
        },
    });
    const switch_expr = try builder.expr(.@"switch", .{
        .label = "dispatch",
        .condition = opcode,
        .prongs = &.{
            .{
                .items = &.{.{ .range = .{ .start = zero, .end = one } }},
                .body = try builder.bodyExpr(blk_val),
            },
            .{
                .items = null,
                .body = try builder.bodyExpr(fallback),
            },
        },
    });

    const func = try builder.func(
        &.{
            try builder.param("opcode", try builder.identRaw("u8"), .{}),
            try builder.param(
                "maybe_seed",
                try builder.expr(.optional_type, try builder.identRaw("u32")),
                .{},
            ),
        },
        try builder.identRaw("u32"),
        &.{
            try builder.stmt(.@"comptime", try builder.bodyBlock(&.{})),
            try builder.stmt(.declaration, .{
                .name = "slot",
                .declaration = .{
                    .kind = .variable,
                    .is_comptime = true,
                    .type_expression = try builder.identRaw("usize"),
                    .value = zero,
                },
            }),
            try builder.stmt(.assignment, .{ .operator = .add, .target = slot, .value = one }),
            try builder.stmt(.@"defer", try builder.bodyBlock(&.{})),
            try builder.stmt(.@"errdefer", try builder.bodyBlock(&.{})),
            try builder.stmtReturn(switch_expr),
        },
        .{},
    );

    var context = try AstContext.init(allocator);
    defer context.deinit(allocator);
    try context.emitChecked(allocator, func, "run", .public);
    var owned = try context.finishOwned(allocator);
    defer owned.deinit(allocator);
    const rendered = try owned.renderAlloc(allocator);
    defer allocator.free(rendered);
    try testing.expect(rendered.len > 0);
}
