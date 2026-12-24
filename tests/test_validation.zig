//! Preflight descriptor-graph validation, structured diagnostics, and AST invariants.
//!
//! ## Coverage
//!
//! - Shared expression and call-argument DAGs (`unique_nodes`, `max_depth_seen`,
//!   `estimated_emitted_nodes`) and exponential 40-level diamond blowup rejection
//!   (`NodeBudgetExceeded`) in O(|V| + |E|) time.
//! - Direct, indirect, slice, block, statement, `IfExpression`, and `While`
//!   continue-expression cycle rejection (`CycleDetected`) with exact paths.
//! - Depth limits on linear chains and deeper second references to shared
//!   subgraphs (`DepthLimitExceeded`).
//! - Token spelling checks across identifiers, bindings, parameters, captures,
//!   builtins, literals, and `validate_token_spellings = false` opt-out.
//! - Structural descriptor rules (`UnsupportedPointerQualifier`,
//!   `UnexpectedEnumFieldType`, `ContainerError`, `FunctionError`,
//!   `ControlFlowError`).
//! - Opaque descriptor handling under `.allow_trusted` vs `.reject`.
//! - `AstContext.emitChecked` / `emitCheckedWithOptions` untouched-context
//!   guarantees on preflight failure vs `.failed` poisoning on mid-emission failure.
//! - `Validation.validateAstInvariants` and `AstContext.finishOwned` rejecting
//!   every structural buffer corruption mode before `renderAlloc`.
//! - `Diagnostic` formatting, escaping, `codeFromError`, and deterministic
//!   `testing.checkAllAllocationFailures` sweeps.

const std = @import("std");
const testing = std.testing;
const zast = @import("zast");
const AstContext = zast.AstContext;
const Block = zast.Block;
const ControlFlow = zast.ControlFlow;
const Declaration = zast.Declaration;
const Diagnostics = zast.Diagnostics;
const Container = zast.Container;
const Expression = zast.Expression;
const FunctionDeclaration = zast.FunctionDeclaration;
const Validation = zast.Validation;
const Ast = std.zig.Ast;

const CustomRootEmitter = struct {
    fail_after_write: bool = false,

    pub fn emit(
        self: @This(),
        allocator: std.mem.Allocator,
        context: *AstContext,
        name: []const u8,
        visibility: Declaration.Visibility,
    ) !void {
        if (self.fail_after_write) {
            const tok = try context.token(allocator, .keyword_const, null);
            _ = try context.addNode(allocator, .identifier, tok, undefined);
            return error.CustomEmitBoom;
        }
        const decl: Declaration = .{ .value = .{ .integer_literal = "7" } };
        try context.emitDecl(allocator, decl, name, visibility);
    }
};

fn expectDiagnostic(
    _: std.mem.Allocator,
    maybe_diag: ?Diagnostics.Diagnostic,
    expected_code: Diagnostics.Code,
    expected_path: []const u8,
) !void {
    const diag = maybe_diag orelse return error.TestExpectedDiagnostic;
    try testing.expectEqual(expected_code, diag.code);
    try testing.expect(diag.detail.len > 0);
    try testing.expectEqualStrings(expected_path, diag.path);
}

fn expectValidateFail(
    target: anytype,
    options: Validation.Options,
    expected_err: anyerror,
    expected_code: Diagnostics.Code,
    expected_path: []const u8,
) !void {
    const allocator = testing.allocator;
    var diag: ?Diagnostics.Diagnostic = null;
    defer if (diag) |*item| item.deinit(allocator);
    try testing.expectError(
        expected_err,
        Validation.validate(allocator, target, options, &diag),
    );
    try expectDiagnostic(allocator, diag, expected_code, expected_path);
}

fn expectDeclFail(
    description: anytype,
    name: []const u8,
    options: Validation.Options,
    expected_err: anyerror,
    expected_code: Diagnostics.Code,
    expected_path: []const u8,
) !void {
    const allocator = testing.allocator;
    var diag: ?Diagnostics.Diagnostic = null;
    defer if (diag) |*item| item.deinit(allocator);
    var named_options = options;
    named_options.declaration_name = name;
    try testing.expectError(
        expected_err,
        Validation.validate(allocator, description, named_options, &diag),
    );
    try expectDiagnostic(allocator, diag, expected_code, expected_path);
}

fn expectEmitFail(
    context: *AstContext,
    description: anytype,
    name: []const u8,
    visibility: Declaration.Visibility,
    expected_err: anyerror,
    expected_code: Diagnostics.Code,
    expected_path: []const u8,
) !void {
    const allocator = testing.allocator;
    var diag: ?Diagnostics.Diagnostic = null;
    defer if (diag) |*item| item.deinit(allocator);
    try testing.expectError(
        expected_err,
        context.emitCheckedWithOptions(allocator, description, name, visibility, .{}, &diag),
    );
    try expectDiagnostic(allocator, diag, expected_code, expected_path);
}

fn expectUntouchedContext(context: *const AstContext) !void {
    try testing.expectEqual(AstContext.LifecycleState.building, context.state);
    try testing.expectEqual(@as(usize, 1), context.nodes.len);
    try testing.expectEqual(@as(usize, 0), context.tokens.len);
    try testing.expectEqual(@as(usize, 0), context.source.items.len);
    try testing.expectEqual(@as(usize, 0), context.extra_data.items.len);
    try testing.expectEqual(@as(usize, 0), context.declarations.items.len);
}

test "shared pointer and call-slice DAGs report exact unique, depth, and expanded metrics" {
    const allocator = testing.allocator;

    const leaf: Expression = .{ .identifier = "wire" };
    const mid: Expression = .{ .binary = .{ .operator = .add, .left = &leaf, .right = &leaf } };
    const top: Expression = .{ .binary = .{ .operator = .mul, .left = &mid, .right = &mid } };

    var diag: ?Diagnostics.Diagnostic = null;
    defer if (diag) |*item| item.deinit(allocator);
    const report = try Validation.validate(allocator, &top, .{}, &diag);
    try testing.expectEqual(@as(?Diagnostics.Diagnostic, null), diag);
    try testing.expectEqual(@as(usize, 3), report.unique_nodes);
    try testing.expectEqual(@as(usize, 2), report.max_depth_seen);
    try testing.expectEqual(@as(usize, 7), report.estimated_emitted_nodes);
    try testing.expectEqual(@as(usize, 0), report.opaque_nodes_seen);

    // Value and pointer forms of standalone Declaration also normalize cleanly.
    const decl: Declaration = .{ .value = top };
    const decl_report = try Validation.validate(allocator, decl, .{}, null);
    try testing.expectEqual(@as(usize, 8), decl_report.estimated_emitted_nodes);

    const callee: Expression = .{ .identifier = "mix" };
    const shared_args = [_]Expression{ mid, leaf };
    const call_node: Expression = .{ .call = .{ .callee = &callee, .arguments = &shared_args } };
    const combined: Expression = .{ .binary = .{
        .operator = .add,
        .left = &call_node,
        .right = &call_node,
    } };
    const slice_report = try Validation.validate(allocator, &combined, .{}, null);
    try testing.expectEqual(@as(usize, 6), slice_report.unique_nodes);
    try testing.expectEqual(@as(usize, 3), slice_report.max_depth_seen);
    try testing.expectEqual(@as(usize, 13), slice_report.estimated_emitted_nodes);
}

test "40-level exponential pointer and slice diamond DAGs fail with NodeBudgetExceeded" {
    const allocator = testing.allocator;

    var pointer_chain: [41]Expression = undefined;
    pointer_chain[0] = .{ .identifier = "seed" };
    for (1..pointer_chain.len) |index| {
        pointer_chain[index] = .{ .binary = .{
            .operator = .add,
            .left = &pointer_chain[index - 1],
            .right = &pointer_chain[index - 1],
        } };
    }
    var diag: ?Diagnostics.Diagnostic = null;
    defer if (diag) |*item| item.deinit(allocator);
    try testing.expectError(
        error.NodeBudgetExceeded,
        Validation.validate(allocator, &pointer_chain[40], .{}, &diag),
    );
    try testing.expectEqual(Diagnostics.Code.node_budget_exceeded, diag.?.code);
    try testing.expect(diag.?.path.len > 0);
    diag.?.deinit(allocator);
    diag = null;

    const callee: Expression = .{ .identifier = "step" };
    var slice_args: [40][2]Expression = undefined;
    var slice_chain: [41]Expression = undefined;
    slice_chain[0] = .{ .identifier = "seed" };
    for (1..slice_chain.len) |index| {
        const prev = slice_chain[index - 1];
        slice_args[index - 1] = .{ prev, prev };
        slice_chain[index] = .{ .call = .{
            .callee = &callee,
            .arguments = &slice_args[index - 1],
        } };
    }
    try testing.expectError(
        error.NodeBudgetExceeded,
        Validation.validate(allocator, &slice_chain[40], .{}, &diag),
    );
    try testing.expectEqual(Diagnostics.Code.node_budget_exceeded, diag.?.code);
}

test "direct, indirect, slice, block, statement, and control-flow cycles fail with CycleDetected" {
    const allocator = testing.allocator;
    const leaf: Expression = .{ .identifier = "leaf" };
    const flag: Expression = .{ .identifier = "flag" };

    // Direct self-cycle: a -> a.
    var self_cycle: Expression = .{ .identifier = "placeholder" };
    self_cycle = .{ .unary = .{ .operator = .negation, .operand = &self_cycle } };
    try expectValidateFail(&self_cycle, .{}, error.CycleDetected, .cycle_detected, "unary.operand");

    // Indirect cycle: node_a -> node_b -> node_c -> node_a.
    var node_a: Expression = .{ .identifier = "placeholder" };
    var node_b: Expression = .{ .identifier = "placeholder" };
    var node_c: Expression = .{ .unary = .{ .operator = .bool_not, .operand = &node_a } };
    node_b = .{ .binary = .{ .operator = .add, .left = &leaf, .right = &node_c } };
    node_a = .{ .binary = .{ .operator = .mul, .left = &node_b, .right = &leaf } };
    try expectValidateFail(
        &node_a,
        .{},
        error.CycleDetected,
        .cycle_detected,
        "binary.left -> binary.right -> unary.operand",
    );

    // Slice cycle through call.arguments.
    const callee: Expression = .{ .identifier = "recurse" };
    var cyclic_args = [_]Expression{.{ .identifier = "placeholder" }};
    cyclic_args[0] = .{ .call = .{ .callee = &callee, .arguments = &cyclic_args } };
    try expectValidateFail(
        &cyclic_args[0],
        .{},
        error.CycleDetected,
        .cycle_detected,
        "arguments[0]",
    );

    // Block pointer cycle.
    var cyclic_block: Block = .{};
    const block_stmts = [_]Block.Statement{.{ .block = &cyclic_block }};
    cyclic_block.statements = &block_stmts;
    try expectValidateFail(
        &cyclic_block,
        .{},
        error.CycleDetected,
        .cycle_detected,
        "statements[0]",
    );

    // ControlFlow.Body statement pointer cycle.
    var cyclic_stmt: Block.Statement = .{ .@"continue" = .{} };
    cyclic_stmt = .{ .@"if" = .{
        .condition = &flag,
        .then_body = .{ .block = .{} },
        .else_branch = .{ .body = .{ .statement = &cyclic_stmt } },
    } };
    const wrapper: Block = .{ .statements = &.{cyclic_stmt} };
    try expectValidateFail(
        &wrapper,
        .{},
        error.CycleDetected,
        .cycle_detected,
        "statements[0] -> if.else_body -> if.else_body",
    );

    // IfExpression cycle and While continue_expression cycle.
    var cyclic_if_expr: ControlFlow.IfExpression = .{
        .condition = &flag,
        .then_expression = &leaf,
        .else_expression = &leaf,
    };
    const if_val_expr: Expression = .{ .@"if" = &cyclic_if_expr };
    cyclic_if_expr.else_expression = &if_val_expr;
    try expectValidateFail(&if_val_expr, .{}, error.CycleDetected, .cycle_detected, "if.else");

    var cyclic_cont: ControlFlow.ContinueExpression = .{ .expression = leaf };
    const while_block: Block = .{ .statements = &.{.{ .@"while" = .{
        .condition = &flag,
        .continue_expression = &cyclic_cont,
        .body = .{ .block = .{} },
    } }} };
    try testing.expectEqual(
        @as(usize, 5),
        (try Validation.validate(allocator, &while_block, .{}, null)).estimated_emitted_nodes,
    );
    cyclic_cont = .{ .expression = self_cycle };
    try expectValidateFail(
        &while_block,
        .{},
        error.CycleDetected,
        .cycle_detected,
        "statements[0] -> while.continue -> unary.operand -> unary.operand",
    );
}

test "linear chains and deeper shared-subgraph references enforce max_depth" {
    var chain: [5]Expression = undefined;
    chain[0] = .{ .identifier = "base" };
    for (1..chain.len) |index| {
        chain[index] = .{ .unary = .{ .operator = .negation, .operand = &chain[index - 1] } };
    }

    const ok_report = try Validation.validate(
        testing.allocator,
        &chain[4],
        .{ .max_depth = 4 },
        null,
    );
    try testing.expectEqual(@as(usize, 4), ok_report.max_depth_seen);
    try expectValidateFail(
        &chain[4],
        .{ .max_depth = 3 },
        error.DepthLimitExceeded,
        .depth_limit_exceeded,
        "unary.operand -> unary.operand -> unary.operand -> unary.operand",
    );

    // Shared subgraph (depth 2) visited at depth 1 (total 3 <= 3), then depth 2 (total 4 > 3).
    const deeper_wrap: Expression = .{ .grouped = &chain[2] };
    const root_expr: Expression = .{ .binary = .{
        .operator = .add,
        .left = &chain[2],
        .right = &deeper_wrap,
    } };
    try expectValidateFail(
        &root_expr,
        .{ .max_depth = 3 },
        error.DepthLimitExceeded,
        .depth_limit_exceeded,
        "binary.right -> grouped",
    );
}

test "token spelling checks report exact diagnostic codes and paths, with opt-out" {
    const allocator = testing.allocator;
    const valid_decl: Declaration = .{ .value = .{ .integer_literal = "1" } };
    const bad_names = [_]struct { []const u8, anyerror, []const u8 }{
        .{ "", error.EmptyIdentifier, "declaration(\"\")" },
        .{ "foo bar", error.InvalidIdentifier, "declaration(\"foo bar\")" },
        .{ "const", error.InvalidIdentifier, "declaration(\"const\")" },
        .{ "_", error.InvalidIdentifier, "declaration(\"_\")" },
        .{ "u32", error.InvalidIdentifier, "declaration(\"u32\")" },
    };
    for (bad_names) |entry| {
        try expectDeclFail(valid_decl, entry[0], .{}, entry[1], .invalid_identifier, entry[2]);
    }

    const good_id: Expression = .{ .identifier = "ok" };
    const bad_exprs = [_]struct { Expression, anyerror, Diagnostics.Code, []const u8 }{
        .{ .{ .identifier = "a + 1" }, error.InvalidIdentifier, .invalid_identifier, "<root>" },
        .{ .{ .enum_literal = "const" }, error.InvalidIdentifier, .invalid_identifier, "<root>" },
        .{ .{ .integer_literal = "12xyz" }, error.InvalidLiteral, .invalid_literal, "<root>" },
        .{ .{ .integer_literal = "01" }, error.InvalidLiteral, .invalid_literal, "<root>" },
        .{ .{ .integer_literal = "1.5" }, error.InvalidLiteral, .invalid_literal, "<root>" },
        .{
            .{ .string_literal = "\"unterminated" },
            error.InvalidLiteral,
            .invalid_literal,
            "<root>",
        },
        .{ .{ .char_literal = "'\xc3'" }, error.InvalidLiteral, .invalid_literal, "<root>" },
        .{
            .{ .field_access = .{ .base = &good_id, .name = "bad field" } },
            error.InvalidIdentifier,
            .invalid_identifier,
            "field_access.name",
        },
        .{
            .{ .builtin_call = .{ .name = "import" } },
            error.InvalidIdentifier,
            .invalid_identifier,
            "builtin_call.name",
        },
        .{
            .{ .error_set_type = &.{ "ValidErr", "bad err" } },
            error.InvalidIdentifier,
            .invalid_identifier,
            "error_set[1]",
        },
    };
    for (bad_exprs) |entry| {
        try expectValidateFail(&entry[0], .{}, entry[1], entry[2], entry[3]);
        _ = try Validation.validate(
            allocator,
            &entry[0],
            .{ .validate_token_spellings = false },
            null,
        );
    }

    // Deep declaration path into function body -> statement -> assignment.value -> binary.right.
    const bad_right: Expression = .{ .identifier = "foo bar" };
    const sum: Expression = .{ .binary = .{
        .operator = .add,
        .left = &good_id,
        .right = &bad_right,
    } };
    const func: FunctionDeclaration = .{
        .parameters = &.{.{ .name = "_", .type_spec = .{ .explicit = .{ .identifier = "u32" } } }},
        .body = .{ .statements = &.{.{ .assignment = .{ .target = good_id, .value = sum } }} },
    };
    try expectDeclFail(
        &func,
        "evaluateTransition",
        .{},
        error.InvalidIdentifier,
        .invalid_identifier,
        "declaration(\"evaluateTransition\") -> body -> statements[0] -> " ++
            "assignment.value -> binary.right",
    );

    // Captures report .invalid_capture and permit "_" while rejecting primitives.
    const cond: Expression = .{ .identifier = "maybe" };
    const bad_for_block: Block = .{ .statements = &.{.{ .@"for" = .{
        .inputs = &.{.{ .expression = cond }},
        .captures = &.{.{ .name = "u32" }},
        .body = .{ .block = .{} },
    } }} };
    try expectValidateFail(
        &bad_for_block,
        .{},
        error.InvalidIdentifier,
        .invalid_capture,
        "statements[0] -> captures[0]",
    );

    const ok_for_block: Block = .{ .statements = &.{.{ .@"for" = .{
        .inputs = &.{.{ .expression = cond }},
        .captures = &.{.{ .name = "_" }},
        .body = .{ .block = .{} },
    } }} };
    _ = try Validation.validate(allocator, &ok_for_block, .{}, null);

    const bad_param_fn: FunctionDeclaration = .{
        .parameters = &.{.{ .name = "u32", .type_spec = .{ .explicit = .{ .identifier = "u32" } } }},
    };
    try expectValidateFail(
        &bad_param_fn,
        .{},
        error.InvalidIdentifier,
        .invalid_identifier,
        "parameters[0]",
    );
}

test "structural validation covers pointers, enums, unions, structs, functions, and control flow" {
    const allocator = testing.allocator;
    const byte_type: Expression = .{ .identifier = "u8" };

    try expectValidateFail(
        Expression{ .pointer_type = .{
            .child_type = &byte_type,
            .kind = .c,
            .is_allowzero = true,
        } },
        .{},
        error.UnsupportedPointerQualifier,
        .unsupported_descriptor,
        "pointer_type.is_allowzero",
    );
    for ([_]Expression{
        .{ .pointer_type = .{ .child_type = &byte_type, .kind = .c, .is_const = true } },
        .{ .pointer_type = .{
            .child_type = &byte_type,
            .kind = .{ .many = null },
            .is_allowzero = true,
        } },
    }) |ok_ptr| _ = try Validation.validate(allocator, ok_ptr, .{}, null);

    try expectValidateFail(
        Container{
            .kind = .{ .@"enum" = .{ .backing_type = .{ .identifier = "u8" } } },
            .members = &.{.{ .field = .{ .name = "bad", .type_expression = byte_type } }},
        },
        .{},
        error.UnexpectedEnumFieldType,
        .invalid_descriptor,
        "fields[0]",
    );
    try expectValidateFail(
        Container{
            .kind = .{ .@"enum" = .{ .backing_type = null } },
            .members = &.{.{ .field = .{ .name = "ok", .value = .{ .integer_literal = "1" } } }},
        },
        .{},
        error.MissingBackingType,
        .invalid_descriptor,
        "fields[0]",
    );
    try expectValidateFail(
        Container{
            .kind = .{ .@"union" = .untagged },
            .members = &.{.{ .field = .{ .name = "empty" } }},
        },
        .{},
        error.MissingFieldType,
        .invalid_descriptor,
        "field(\"empty\")",
    );
    try expectValidateFail(
        Container{
            .kind = .{ .@"struct" = .{} },
            .members = &.{
                .{ .field = .{ .name = "first", .type_expression = byte_type } },
                .{ .declaration = .{
                    .name = "flag",
                    .declaration = .{ .value = .{ .identifier = "true" } },
                } },
                .{ .field = .{ .name = "late", .type_expression = byte_type } },
            },
        },
        .{},
        error.NonContiguousFields,
        .invalid_descriptor,
        "members[2]",
    );
    // Member order: method parameter errors before a later typeless field match raw emit order.
    const broken_fn: FunctionDeclaration = .{
        .parameters = &.{.{ .type_spec = .{ .explicit = byte_type } }},
    };
    const mixed_struct: Container = .{
        .kind = .{ .@"struct" = .{} },
        .members = &.{
            .{ .function = .{ .name = "broken", .declaration = &broken_fn } },
            .{ .field = .{ .name = "missing" } },
        },
    };
    var raw_ctx = try AstContext.init(allocator);
    defer raw_ctx.deinit(allocator);
    try testing.expectError(
        error.MissingParameterName,
        raw_ctx.emitDecl(allocator, mixed_struct, "Mixed", .public),
    );
    try expectUntouchedContext(&raw_ctx);
    var mixed_diag: ?Diagnostics.Diagnostic = null;
    defer if (mixed_diag) |*item| item.deinit(allocator);
    try testing.expectError(
        error.MissingParameterName,
        Validation.validate(allocator, &mixed_struct, .{}, &mixed_diag),
    );
    try expectDiagnostic(
        allocator,
        mixed_diag,
        .invalid_descriptor,
        "member(\"broken\") -> parameters[0]",
    );
    try testing.expect(std.mem.indexOfScalar(u8, mixed_diag.?.detail, ' ') != null);

    const cond: Expression = .{ .identifier = "cond" };
    const local_decl: Block.Statement = .{ .declaration = .{
        .name = "tmp",
        .declaration = .{ .value = .{ .integer_literal = "1" } },
    } };
    const bad_cf_cases = [_]struct { Block.Statement, anyerror, []const u8 }{
        .{
            .{ .@"if" = .{ .condition = &cond, .then_body = .{ .statement = &local_decl } } },
            error.InvalidBranchStatement,
            "statements[0] -> if.then_body",
        },
        .{
            .{ .@"for" = .{ .inputs = &.{}, .captures = &.{}, .body = .{ .block = .{} } } },
            error.EmptyForInputs,
            "statements[0] -> for.inputs",
        },
    };
    for (bad_cf_cases) |case| {
        var case_diag: ?Diagnostics.Diagnostic = null;
        defer if (case_diag) |*item| item.deinit(allocator);
        try testing.expectError(
            case[1],
            Validation.validate(allocator, Block{ .statements = &.{case[0]} }, .{}, &case_diag),
        );
        try expectDiagnostic(allocator, case_diag, .invalid_descriptor, case[2]);
        try testing.expect(std.mem.indexOfScalar(u8, case_diag.?.detail, ' ') != null);
    }
}

test "opaque descriptors honor allow_trusted and reject policies" {
    const allocator = testing.allocator;
    const OpaqueType = struct {
        pub fn emitType(
            _: *const @This(),
            alloc: std.mem.Allocator,
            ctx: *AstContext,
        ) zast.EmitError!Ast.Node.Index {
            return ctx.identifierExpression(alloc, "u8");
        }
    };
    const opaque_type: OpaqueType = .{};
    const opaque_expr = Expression.fromType(&opaque_type);
    const pair: Expression = .{ .array_init = .{ .elements = &.{ opaque_expr, opaque_expr } } };

    const trusted = try Validation.validate(allocator, &pair, .{}, null);
    try testing.expectEqual(@as(usize, 2), trusted.opaque_nodes_seen);
    try expectValidateFail(
        &pair,
        .{ .opaque_policy = .reject },
        error.OpaqueDescriptorUnchecked,
        .opaque_descriptor_unchecked,
        "elements[0]",
    );

    const custom: CustomRootEmitter = .{};
    const trusted_root = try Validation.validate(
        allocator,
        custom,
        .{ .declaration_name = "customValue" },
        null,
    );
    try testing.expectEqual(@as(usize, 1), trusted_root.opaque_nodes_seen);
    try expectDeclFail(
        custom,
        "customValue",
        .{ .opaque_policy = .reject },
        error.OpaqueDescriptorUnchecked,
        .opaque_descriptor_unchecked,
        "declaration(\"customValue\")",
    );
}

test "first-class container and function_type expressions validate cycles, structure, and memo keys" {
    const allocator = testing.allocator;

    // 1. Cycle through .container (struct field referencing outer struct).
    var cyclic_struct: Container = .{ .kind = .{ .@"struct" = .{} } };
    const cyclic_field = [_]Container.Member{.{ .field = .{
        .name = "self",
        .type_expression = .{ .container = &cyclic_struct },
    } }};
    cyclic_struct.members = &cyclic_field;
    try testing.expectError(
        error.CycleDetected,
        Validation.validate(allocator, &cyclic_struct, .{}, null),
    );

    // 2. Cycle through .function_type (function return referencing outer FunctionDeclaration).
    var cyclic_fn: FunctionDeclaration = .{};
    cyclic_fn.return_type = .{ .function_type = &cyclic_fn };
    try testing.expectError(
        error.CycleDetected,
        Validation.validate(allocator, Expression{ .function_type = &cyclic_fn }, .{}, null),
    );

    // 3. Preflight catches invalid spelling, MissingFieldType, UnexpectedEnumFieldType,
    //    and InvalidFunctionModifier before mutating AstContext.
    var ctx = try AstContext.init(allocator);
    defer ctx.deinit(allocator);

    const bad_spelling_struct: Container = .{
        .kind = .{ .@"struct" = .{} },
        .members = &.{.{ .field = .{
            .name = "bad name",
            .type_expression = .{ .identifier = "u32" },
        } }},
    };
    try testing.expectError(
        error.InvalidIdentifier,
        ctx.emitChecked(
            allocator,
            Declaration{ .value = .{ .container = &bad_spelling_struct } },
            "BadSpell",
            .public,
        ),
    );

    const missing_field_type: Container = .{
        .kind = .{ .@"struct" = .{} },
        .members = &.{.{ .field = .{ .name = "value" } }},
    };
    try testing.expectError(
        error.MissingFieldType,
        ctx.emitChecked(
            allocator,
            Declaration{ .value = .{ .container = &missing_field_type } },
            "MissingType",
            .public,
        ),
    );

    const typed_enum_field: Container = .{
        .kind = .{ .@"enum" = .{} },
        .members = &.{.{ .field = .{
            .name = "alpha",
            .type_expression = .{ .identifier = "u8" },
        } }},
    };
    try testing.expectError(
        error.UnexpectedEnumFieldType,
        ctx.emitChecked(
            allocator,
            Declaration{ .value = .{ .container = &typed_enum_field } },
            "BadEnum",
            .public,
        ),
    );

    const bad_fn_type: FunctionDeclaration = .{
        .modifier = .@"inline",
        .return_type = .{ .identifier = "void" },
    };
    try testing.expectError(
        error.InvalidFunctionModifier,
        ctx.emitChecked(
            allocator,
            Declaration{ .value = .{ .function_type = &bad_fn_type } },
            "BadFnType",
            .public,
        ),
    );

    try testing.expectEqual(AstContext.LifecycleState.building, ctx.state);
    try testing.expectEqual(@as(usize, 0), ctx.source.items.len);
    try testing.expectEqual(@as(usize, 0), ctx.tokens.len);

    // 4. .function_type allows unnamed parameters and ignores .body (even if invalid).
    const fn_with_bad_body: FunctionDeclaration = .{
        .parameters = &.{.{ .type_spec = .{ .explicit = .{ .identifier = "u32" } } }},
        .return_type = .{ .identifier = "u32" },
        .body = .{ .statements = &.{.{ .return_value = .{ .identifier = "bad ident" } }} },
    };
    const fn_type_report = try Validation.validate(
        allocator,
        Declaration{ .value = .{ .function_type = &fn_with_bad_body } },
        .{ .opaque_policy = .reject },
        null,
    );
    try testing.expectEqual(@as(usize, 0), fn_type_report.opaque_nodes_seen);

    // 5. Same *const FunctionDeclaration as .function_type vs named member uses distinct memo keys.
    const dual_container: Container = .{
        .kind = .{ .@"struct" = .{} },
        .members = &.{
            .{ .declaration = .{
                .name = "Callback",
                .declaration = .{ .value = .{ .function_type = &fn_with_bad_body } },
            } },
            .{ .function = .{ .name = "impl", .declaration = &fn_with_bad_body } },
        },
    };
    try testing.expectError(
        error.MissingParameterName,
        Validation.validate(allocator, &dual_container, .{}, null),
    );
}

test "emitCheckedWithOptions preserves context on preflight failure and poisons on emit failure" {
    const allocator = testing.allocator;
    const good_decl: Declaration = .{ .value = .{ .integer_literal = "42" } };

    var no_root: AstContext = .{};
    defer no_root.deinit(allocator);
    try expectEmitFail(
        &no_root,
        good_decl,
        "answer",
        .public,
        error.MissingRootNode,
        .invalid_lifecycle,
        "declaration(\"answer\")",
    );
    try testing.expectEqual(AstContext.LifecycleState.building, no_root.state);

    var ctx = try AstContext.init(allocator);
    defer ctx.deinit(allocator);
    var cyclic: Expression = .{ .identifier = "placeholder" };
    cyclic = .{ .unary = .{ .operator = .negation, .operand = &cyclic } };
    try expectEmitFail(
        &ctx,
        Declaration{ .value = cyclic },
        "badCycle",
        .public,
        error.CycleDetected,
        .cycle_detected,
        "declaration(\"badCycle\") -> value -> unary.operand -> unary.operand",
    );
    try expectUntouchedContext(&ctx);

    var diag: ?Diagnostics.Diagnostic = null;
    defer if (diag) |*item| item.deinit(allocator);
    try ctx.emitCheckedWithOptions(allocator, good_decl, "answer", .public, .{}, &diag);
    try testing.expectEqual(@as(?Diagnostics.Diagnostic, null), diag);
    var owned = try ctx.finishOwned(allocator);
    defer owned.deinit(allocator);
    const rendered = try owned.renderAlloc(allocator);
    defer allocator.free(rendered);
    try testing.expectEqualStrings("pub const answer = 42;\n", rendered);

    var failing_ctx = try AstContext.init(allocator);
    defer failing_ctx.deinit(allocator);
    try expectEmitFail(
        &failing_ctx,
        CustomRootEmitter{ .fail_after_write = true },
        "broken",
        .private,
        error.CustomEmitBoom,
        .invalid_descriptor,
        "declaration(\"broken\")",
    );
    try testing.expectEqual(AstContext.LifecycleState.failed, failing_ctx.state);
    try testing.expect(failing_ctx.nodes.len > 1);
    try testing.expectError(error.InvalidLifecycle, failing_ctx.finishOwned(allocator));
}

test "validateAstInvariants and finishOwned reject corrupt AST buffers before renderAlloc" {
    const allocator = testing.allocator;

    // Missing root and non-root node zero.
    var empty: AstContext = .{};
    defer empty.deinit(allocator);
    try testing.expectError(error.MissingRootNode, Validation.validateAstInvariants(&empty));
    _ = try empty.addNode(allocator, .identifier, 0, undefined);
    try testing.expectError(error.InvalidRootNode, Validation.validateAstInvariants(&empty));

    const Corruption = enum {
        root_main_token,
        duplicate_root,
        oob_main_token,
        non_monotonic_tokens,
        oob_token_start,
        stray_eof,
        oob_decl_index,
        root_decl_index,
        oob_child_node,
        root_child_node,
        sentinel_slot,
        zero_for_inputs,
        oob_for_extra,
        oob_orelse_rhs,
        zero_destructure_count,
        oob_switch_subrange,
    };
    for (std.meta.tags(Corruption)) |kind| {
        var ctx = try AstContext.init(allocator);
        defer ctx.deinit(allocator);
        switch (kind) {
            .root_main_token => ctx.nodes.items(.main_token)[0] = 1,
            .duplicate_root => {
                const tok = try ctx.token(allocator, .identifier, "x");
                _ = try ctx.addNode(allocator, .identifier, tok, undefined);
                ctx.nodes.items(.tag)[1] = .root;
            },
            .oob_main_token => _ = try ctx.addNode(allocator, .identifier, 99, undefined),
            .non_monotonic_tokens, .oob_token_start => {
                _ = try ctx.token(allocator, .identifier, "first");
                _ = try ctx.token(allocator, .identifier, "second");
                ctx.tokens.items(.start)[0] = 5;
                ctx.tokens.items(.start)[1] = if (kind == .non_monotonic_tokens) 2 else 999;
            },
            .stray_eof => {
                _ = try ctx.token(allocator, .identifier, "alpha");
                _ = try ctx.token(allocator, .semicolon, null);
                ctx.tokens.items(.tag)[0] = .eof;
            },
            .oob_decl_index => try ctx.declarations.append(allocator, 5),
            .root_decl_index => try ctx.declarations.append(allocator, 0),
            .oob_child_node, .root_child_node => {
                const tok = try ctx.token(allocator, .minus, null);
                const bad_node: Ast.Node.Index = if (kind == .oob_child_node)
                    @fromBackingInt(42)
                else
                    .root;
                _ = try ctx.addNode(allocator, .negation, tok, .{ .node = bad_node });
            },
            .sentinel_slot => {
                const lbrace = try ctx.token(allocator, .l_brace, null);
                const sentinel_word = @backingInt(Ast.Node.OptionalIndex.none);
                const start = try ctx.addExtra(allocator, &.{sentinel_word});
                _ = try ctx.addNode(allocator, .block, lbrace, .{ .extra_range = .{
                    .start = start,
                    .end = @fromBackingInt(@backingInt(start) + 1),
                } });
            },
            .zero_for_inputs, .oob_for_extra => {
                const tok = try ctx.token(allocator, .keyword_for, null);
                const inputs: u31 = if (kind == .zero_for_inputs) 0 else 2;
                _ = try ctx.addNode(allocator, .@"for", tok, .{
                    .@"for" = .{
                        @fromBackingInt(0),
                        .{ .inputs = inputs, .has_else = kind == .oob_for_extra },
                    },
                });
            },
            .oob_orelse_rhs => {
                const lhs = try ctx.identifierExpression(allocator, "maybe");
                const tok = try ctx.token(allocator, .keyword_orelse, null);
                _ = try ctx.addNode(allocator, .@"orelse", tok, .{
                    .node_and_node = .{ lhs, @fromBackingInt(99) },
                });
            },
            .zero_destructure_count => {
                const rhs = try ctx.identifierExpression(allocator, "pair");
                const tok = try ctx.token(allocator, .equal, null);
                const extra_index = try ctx.addExtra(allocator, &.{0});
                _ = try ctx.addNode(allocator, .assign_destructure, tok, .{
                    .extra_and_node = .{ extra_index, rhs },
                });
            },
            .oob_switch_subrange => {
                const cond = try ctx.identifierExpression(allocator, "tag");
                const tok = try ctx.token(allocator, .keyword_switch, null);
                const range_idx = try ctx.addExtra(allocator, &.{ 10, 20 });
                _ = try ctx.addNode(allocator, .@"switch", tok, .{
                    .node_and_extra = .{ cond, range_idx },
                });
            },
        }
        try testing.expectError(error.InvalidAstInvariant, Validation.validateAstInvariants(&ctx));
        try testing.expectError(error.InvalidAstInvariant, ctx.finishOwned(allocator));
        try testing.expectEqual(AstContext.LifecycleState.building, ctx.state);
    }
}

test "trusted custom fromType emitters using extra Zig AST tags pass finalization" {
    const allocator = testing.allocator;

    const UnreachableEmitter = struct {
        pub fn emitType(
            _: *const @This(),
            alloc: std.mem.Allocator,
            ctx: *AstContext,
        ) !Ast.Node.Index {
            const tok = try ctx.token(alloc, .keyword_unreachable, null);
            return ctx.addNode(alloc, .unreachable_literal, tok, undefined);
        }
    };
    const OrelseEmitter = struct {
        pub fn emitType(
            _: *const @This(),
            alloc: std.mem.Allocator,
            ctx: *AstContext,
        ) !Ast.Node.Index {
            const lhs = try ctx.identifierExpression(alloc, "maybe");
            const tok = try ctx.token(alloc, .keyword_orelse, null);
            const rhs = try ctx.identifierExpression(alloc, "fallback");
            return ctx.addNode(alloc, .@"orelse", tok, .{ .node_and_node = .{ lhs, rhs } });
        }
    };

    const unreach: UnreachableEmitter = .{};
    const orelse_emit: OrelseEmitter = .{};
    const cases = [_]struct { Expression, []const u8 }{
        .{ Expression.fromType(&unreach), "pub const value = unreachable;\n" },
        .{ Expression.fromType(&orelse_emit), "pub const value = maybe orelse fallback;\n" },
    };
    for (cases) |case| {
        // Checked emit + finishOwned path.
        var checked = try AstContext.init(allocator);
        defer checked.deinit(allocator);
        try checked.emitChecked(allocator, Declaration{ .value = case[0] }, "value", .public);
        var owned = try checked.finishOwned(allocator);
        defer owned.deinit(allocator);
        const rendered = try owned.renderAlloc(allocator);
        defer allocator.free(rendered);
        try testing.expectEqualStrings(case[1], rendered);

        // Legacy finish path.
        var legacy = try AstContext.init(allocator);
        defer legacy.deinit(allocator);
        try legacy.emitDecl(allocator, Declaration{ .value = case[0] }, "value", .public);
        var tree = try legacy.finish(allocator);
        const src = tree.source;
        defer allocator.free(src);
        defer tree.deinit(allocator);
        const legacy_rendered = try tree.renderAlloc(allocator);
        defer allocator.free(legacy_rendered);
        try testing.expectEqualStrings(case[1], legacy_rendered);
    }
}

test "validateAstInvariants accepts parsed Zig 0.17.0 corpus across AST node layouts" {
    const allocator = testing.allocator;
    const corpus: [:0]const u8 =
        \\const bare = 1;
        \\pub const aligned align(4) = 2;
        \\extern var global_var: u32 align(4) addrspace(.generic) linksection(".data") = 0;
        \\const ErrSet = error{ Alpha, Beta };
        \\const err_val = error.Alpha;
        \\const multi_str =
        \\    \\line one
        \\    \\line two
        \\;
        \\const PtrAlign = *align(2) u8;
        \\const PtrBit = *align(4:0:8) addrspace(.generic) const u8;
        \\const PtrSent = [*:0]align(2) const u8;
        \\const PtrFull = [*:0]align(2) addrspace(.generic) const u8;
        \\const ArrSent = [2:0]u8;
        \\const FnSimple = fn (u8) void;
        \\const FnOne = fn (u8) align(4) callconv(.c) void;
        \\const FnMulti = fn (u8, u16) void;
        \\const FnFull = fn (u8, u16) align(4) callconv(.c) void;
        \\const BoxTwo = struct { a: u8 align(2) = 1, b: u8 = 2, };
        \\const BoxTwoPlain = struct { a: u8 align(2), b: u8 };
        \\const BoxMany = struct { a: u8, b: u8, c: u8, };
        \\const BoxManyPlain = struct { a: u8, b: u8, c: u8 };
        \\const BoxArg = packed struct(u32) { a: u16, b: u16, };
        \\const BoxArgPlain = packed struct(u32) { a: u16, b: u16 };
        \\const TaggedTwo = union(enum) { a: u8, b: u16, };
        \\const TaggedTwoPlain = union(enum) { a: u8, b: u16 };
        \\const TaggedMany = union(enum) { a: u8, b: u16, c: u32, };
        \\const TaggedManyPlain = union(enum) { a: u8, b: u16, c: u32 };
        \\const TaggedEnum = union(enum(u8)) { a: u8, b: u16, };
        \\const TaggedEnumPlain = union(enum(u8)) { a: u8, b: u16 };
        \\const FrameAny = anyframe;
        \\const FrameTyped = anyframe->u8;
        \\fn kitchenSink(x: u32, y: u32, opt: ?u32, eu: ErrSet!u32, slice: [:0]u8) anyerror!void {
        \\    var local_full: u32 align(4) = x;
        \\    var a: u32 = 1;
        \\    var b: u32 = 2;
        \\    a, b = .{ b, a };
        \\    a += b;
        \\    a -= b;
        \\    a *= b;
        \\    a /= b;
        \\    a %= b;
        \\    a +%= b;
        \\    a -%= b;
        \\    a *%= b;
        \\    a +|= b;
        \\    a -|= b;
        \\    a *|= b;
        \\    a &= b;
        \\    a |= b;
        \\    a ^= b;
        \\    a <<= 1;
        \\    a <<|= 1;
        \\    a >>= 1;
        \\    defer a = 0;
        \\    errdefer a = 0;
        \\    const unary_mix = .{ -a, -%a, ~a, !true, &a, opt.?, slice[0.. :0], slice[0..1 :0] };
        \\    const slice_mix = .{ slice[0..], slice[0..1], slice[0], (&a).*, slice.len };
        \\    const bin_mix = .{
        \\        a + b, a - b, a +% b, a -% b, a +| b, a -| b, a * b, a / b, a % b,
        \\        a *% b, a *| b, a & b, a | b, a ^ b, a << 1, a <<| 1, a >> 1,
        \\        a == b, a != b, a < b, a <= b, a > b, a >= b, true and false, true or false,
        \\        ErrSet || error{Gamma}, "ab" ++ "cd", opt orelse 0, eu catch 0, (a),
        \\    };
        \\    const inits = .{
        \\        BoxTwo{ .a = 1 }, BoxTwo{ .a = 1, }, BoxTwo{ .a = 1, .b = 2 },
        \\        BoxTwo{ .a = 1, .b = 2, }, .{ .a = 1, .b = 2 }, .{ .a = 1, .b = 2, },
        \\        .{ .a = 1, .b = 2, .c = 3 }, .{ .a = 1, .b = 2, .c = 3, },
        \\        [1]u8{1}, [1]u8{ 1, }, [3]u8{ 1, 2, 3 }, [3]u8{ 1, 2, 3, },
        \\        .{ 1, 2 }, .{ 1, 2, }, .{ 1, 2, 3 }, .{ 1, 2, 3, },
        \\    };
        \\    _ = .{
        \\        local_full, unary_mix, slice_mix, bin_mix, inits,
        \\        @min(a, b), @min(a, b, ), @max(a, b, 3), @max(a, b, 3, ), 'c', .tag,
        \\    };
        \\    _ = comptime blk: {
        \\        break :blk try eu;
        \\    };
        \\    {
        \\        a = 1;
        \\        b = 2;
        \\        {}
        \\    }
        \\    {
        \\        a = 1;
        \\        {}
        \\    }
        \\    if (x == y) a = 1 else a = 2;
        \\    if (x == 0) a = 3;
        \\    while (a > 0) : (a -= 1) {
        \\        if (a == 2) continue;
        \\        break;
        \\    } else a = 0;
        \\    while (a > 0) : (a -= 1) {}
        \\    while (a > 0) {}
        \\    for (0..3, slice) |idx, ch| {
        \\        _ = .{ idx, ch };
        \\    } else {}
        \\    for (0..2) |idx| _ = idx;
        \\    const sw = switch (a) {
        \\        0 => 1,
        \\        1...3, 4 => 2,
        \\        inline else => 3,
        \\    };
        \\    _ = switch (a) {
        \\        inline 0 => 1,
        \\        inline 1, 2 => 2,
        \\        else => 3
        \\    };
        \\    const out = asm volatile ("nop"
        \\        : [ret] "=r" (-> u32)
        \\        : [inp] "r" (sw)
        \\        : .{ .memory = true }
        \\    );
        \\    asm ("nop");
        \\    _ = .{ out, foo(1), foo(1, ), foo(1, 2, 3), foo(1, 2, 3, ) };
        \\    suspend {}
        \\    resume a;
        \\    _ = nosuspend foo(1);
        \\    if (false) unreachable;
        \\    return;
        \\}
        \\fn foo(a: anytype) void {
        \\    _ = a;
        \\}
        \\test "named" {
        \\    _ = bare;
        \\}
        \\test {
        \\    _ = aligned;
        \\}
    ;

    var tree = try Ast.parse(allocator, corpus, .{});
    defer tree.deinit(allocator);
    try testing.expectEqual(@as(usize, 0), tree.errors.len);

    var ctx: AstContext = .{};
    defer ctx.deinit(allocator);
    try ctx.source.appendSlice(allocator, tree.source);
    const tok_tags = tree.tokens.items(.tag);
    const tok_starts = tree.tokens.items(.start);
    try testing.expect(tok_tags.len > 0 and tok_tags[tok_tags.len - 1] == .eof);
    for (tok_tags[0 .. tok_tags.len - 1], tok_starts[0 .. tok_tags.len - 1]) |tag, start| {
        try ctx.tokens.append(allocator, .{ .tag = tag, .start = start });
    }
    const node_tags = tree.nodes.items(.tag);
    const main_tokens = tree.nodes.items(.main_token);
    const node_data = tree.nodes.items(.data);
    var seen_tags: std.EnumSet(Ast.Node.Tag) = .empty;
    for (node_tags, main_tokens, node_data) |tag, main_tok, data| {
        try ctx.nodes.append(allocator, .{ .tag = tag, .main_token = main_tok, .data = data });
        seen_tags.insert(tag);
    }
    try ctx.extra_data.appendSlice(allocator, tree.extra_data);
    for (tree.rootDecls()) |decl_node| {
        try ctx.declarations.append(allocator, @backingInt(decl_node));
    }

    try testing.expectEqual(std.meta.tags(Ast.Node.Tag).len, seen_tags.count());
    try Validation.validateAstInvariants(&ctx);
}

test "Diagnostic formatting, escaping, and codeFromError cover every domain" {
    const allocator = testing.allocator;

    var empty_diag = try Diagnostics.Diagnostic.init(
        allocator,
        .invalid_ast_invariant,
        "",
        "corrupt tree",
    );
    defer empty_diag.deinit(allocator);
    const empty_rendered = try empty_diag.formatAlloc(allocator);
    defer allocator.free(empty_rendered);
    try testing.expectEqualStrings("[invalid_ast_invariant] <root>: corrupt tree", empty_rendered);

    var rich_diag = try Diagnostics.Diagnostic.init(
        allocator,
        .invalid_identifier,
        "declaration(\"bad\\\"name\") -> member(\"init\") -> members[1] -> field(\"val\") -> " ++
            "fields[2] -> parameters[3] -> statements[4] -> arguments[5] -> elements[6] -> " ++
            "inputs[7] -> captures[8] -> error_set[9] -> prongs[10] -> items[11] -> binary.right",
        "bad token",
    );
    defer rich_diag.deinit(allocator);
    const full_rendered = try rich_diag.formatAlloc(allocator);
    defer allocator.free(full_rendered);
    try testing.expectEqualStrings(
        "[invalid_identifier] declaration(\"bad\\\"name\") -> member(\"init\") -> " ++
            "members[1] -> field(\"val\") -> fields[2] -> parameters[3] -> statements[4] -> " ++
            "arguments[5] -> elements[6] -> inputs[7] -> captures[8] -> error_set[9] -> " ++
            "prongs[10] -> items[11] -> binary.right: bad token",
        full_rendered,
    );

    inline for (@typeInfo(zast.Error).error_set.error_names.?) |err_name| {
        _ = Diagnostics.codeFromError(@field(zast.Error, err_name));
    }
}

fn allocationScenario(backing_allocator: std.mem.Allocator) !void {
    var failing_state = testing.FailingAllocator.init(
        backing_allocator,
        .{ .resize_fail_index = 0 },
    );
    const allocator = failing_state.allocator();

    const leaf: Expression = .{ .identifier = "x" };
    const shared: Expression = .{ .binary = .{ .operator = .add, .left = &leaf, .right = &leaf } };
    const ok_fn: FunctionDeclaration = .{
        .parameters = &.{.{ .name = "x", .type_spec = .{ .explicit = .{ .identifier = "u32" } } }},
        .return_type = .{ .identifier = "u32" },
        .body = .{ .statements = &.{.{ .return_value = shared }} },
    };

    var ctx = try AstContext.init(allocator);
    defer ctx.deinit(allocator);
    var diag: ?Diagnostics.Diagnostic = null;
    defer if (diag) |*item| item.deinit(allocator);

    const bad_decl: Declaration = .{ .value = .{ .identifier = "bad id" } };
    if (ctx.emitCheckedWithOptions(allocator, bad_decl, "broken", .public, .{}, &diag)) |_| {
        return error.TestUnexpectedSuccess;
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidIdentifier => {
            const text = try diag.?.formatAlloc(allocator);
            allocator.free(text);
            diag.?.deinit(allocator);
            diag = null;
        },
        else => return err,
    }

    try ctx.emitCheckedWithOptions(allocator, &ok_fn, "double", .public, .{}, &diag);
    var owned = try ctx.finishOwned(allocator);
    defer owned.deinit(allocator);
    const rendered = try owned.renderAlloc(allocator);
    defer allocator.free(rendered);
    try testing.expect(rendered.len > 0);
}

test "validation, diagnostic construction, and emitCheckedWithOptions survive OOM sweeps" {
    try testing.checkAllAllocationFailures(testing.allocator, allocationScenario, .{});
}
