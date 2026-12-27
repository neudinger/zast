//! Preflight descriptor-graph validation, structured diagnostics, and AST invariants.
//!
//! ## Coverage
//!
//! - Shared expression and call-argument DAGs (`unique_nodes`, `max_depth_seen`,
//!   `estimated_emitted_nodes`) and exponential 40-level diamond blowup rejection
//!   (`NodeBudgetExceeded`) in O(|V| + |E|) time.
//! - Direct, indirect, slice, block, statement, `IfExpression`, and `While`
//!   continue-expression cycle rejection (`CycleDetected`) with exact pinned paths.
//! - Depth limits on linear chains and deeper second references to shared
//!   subgraphs (`DepthLimitExceeded`).
//! - Token spelling checks across identifiers, bindings, parameters, captures,
//!   builtins, literals, doc comments, multiline strings, test names, and
//!   `validate_token_spellings = false` opt-out.
//! - Structural descriptor rules (`UnsupportedPointerQualifier`,
//!   `UnexpectedEnumFieldType`, `DescriptorError` incl. W6 qualifiers & BUG-1/BUG-2).
//! - Opaque descriptor handling under `.allow_trusted` vs `.reject`.
//! - `AstContext.emitRoot` / `emitChecked` untouched-context guarantees on preflight
//!   failure vs `.failed` poisoning on mid-emission failure.
//! - `Validation.validateAstInvariants` and `AstContext.finishOwned` rejecting
//!   every structural buffer corruption mode before `renderAlloc`, plus full
//!   163-tag Zig `0.17.0` parsed corpus parity.
//! - `Validation.Diagnostics` formatting, escaping, `codeFromError`, `errorDetail`,
//!   and deterministic OOM sweeps.

const std = @import("std");
const zast = @import("zast");
const dsl = @import("dsl.zig");
const helpers = @import("helpers.zig");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const AstContext = zast.AstContext;
const Block = zast.Block;
const Container = zast.Container;
const ControlFlow = zast.ControlFlow;
const Declaration = zast.Declaration;
const Diagnostics = zast.Diagnostics;
const Expression = zast.Expression;
const FunctionDeclaration = zast.FunctionDeclaration;
const Validation = zast.Validation;
const rejVal = helpers.expectValidationRejected;
const rejValOpts = helpers.expectValidationRejectedOpts;
const rejBoth = helpers.expectRejectedBoth;

const CustomRootEmitter = struct {
    fail_after_write: bool = false,

    pub fn emit(
        self: @This(),
        alloc: Allocator,
        ctx: *AstContext,
        name: []const u8,
        vis: Declaration.Visibility,
    ) !void {
        if (self.fail_after_write) {
            const out = ctx.emitter(alloc);
            _ = try out.addNode(.identifier, try out.token(.keyword_const, null), undefined);
            return error.CustomEmitBoom;
        }
        const decl: Declaration = .{ .value = dsl.intLit("7") };
        try helpers.emitUncheckedDecl(alloc, ctx, decl, name, vis);
    }
};

fn expectDeclFail(
    target: Validation.Target,
    name: []const u8,
    opts: Validation.Options,
    err: anyerror,
    code: Diagnostics.Code,
    path: []const u8,
) !void {
    var named = opts;
    named.declaration_name = name;
    try rejValOpts(target, named, err, code, path);
}

fn expectEmitRootFail(
    ctx: *AstContext,
    desc: anytype,
    name: []const u8,
    vis: Declaration.Visibility,
    err: anyerror,
    code: Diagnostics.Code,
    path: []const u8,
) !void {
    const alloc = testing.allocator;
    var diag: ?Validation.Diagnostic = null;
    defer if (diag) |*item| item.deinit(alloc);
    const item = .{ .descriptor = desc, .name = name, .visibility = vis };
    try testing.expectError(err, ctx.emitRoot(alloc, .decl, item, .{ .diagnostic = &diag }));
    const info = diag orelse return error.TestExpectedDiagnostic;
    try testing.expectEqual(code, info.code);
    try testing.expect(info.detail.len > 0);
    try testing.expectEqualStrings(path, info.path);
}

test "shared pointer and call-slice DAGs report exact unique, depth, and expanded metrics" {
    const alloc = testing.allocator;
    const leaf = dsl.ident("wire");
    const mid: Expression = .{ .binary = .{ .operator = .add, .left = &leaf, .right = &leaf } };
    const top: Expression = .{ .binary = .{ .operator = .mul, .left = &mid, .right = &mid } };

    var diag: ?Validation.Diagnostic = null;
    defer if (diag) |*item| item.deinit(alloc);
    const report = try Validation.validate(alloc, .{ .expression = &top }, .{}, &diag);
    try testing.expectEqual(@as(?Validation.Diagnostic, null), diag);
    try testing.expectEqual(@as(usize, 3), report.unique_nodes);
    try testing.expectEqual(@as(usize, 2), report.max_depth_seen);
    try testing.expectEqual(@as(usize, 7), report.estimated_emitted_nodes);
    try testing.expectEqual(@as(usize, 0), report.opaque_nodes_seen);

    const decl: Declaration = .{ .value = top };
    const decl_rep = try Validation.validate(alloc, .{ .declaration = &decl }, .{}, null);
    try testing.expectEqual(@as(usize, 8), decl_rep.estimated_emitted_nodes);

    const callee = dsl.ident("mix");
    const shared_args = [_]Expression{ mid, leaf };
    const call_node: Expression = .{ .call = .{ .callee = &callee, .arguments = &shared_args } };
    const combined: Expression = .{ .binary = .{
        .operator = .add,
        .left = &call_node,
        .right = &call_node,
    } };
    const slice_rep = try Validation.validate(alloc, .{ .expression = &combined }, .{}, null);
    try testing.expectEqual(@as(usize, 6), slice_rep.unique_nodes);
    try testing.expectEqual(@as(usize, 3), slice_rep.max_depth_seen);
    try testing.expectEqual(@as(usize, 13), slice_rep.estimated_emitted_nodes);

    // P2 regression: single-counted metrics on break/continue/block/switch & clean switch paths.
    const else_one = [_]ControlFlow.SwitchProng{.{ .items = null, .body = dsl.exprBody(dsl.one) }};
    for ([_]struct { Expression, usize, usize, usize }{
        .{ .{ .@"break" = dsl.ref(Block.Jump{ .label = "ok_blk" }) }, 1, 0, 1 },
        .{ .{ .@"continue" = dsl.ref(Block.Jump{ .label = "ok_blk" }) }, 1, 0, 1 },
        .{ .{ .block = dsl.ref(Block{}) }, 1, 0, 1 },
        .{ .{ .@"switch" = dsl.ref(ControlFlow.Switch{
            .condition = dsl.ref(dsl.ident("tag")),
            .prongs = &else_one,
        }) }, 4, 2, 4 },
    }) |case| {
        const rep = try Validation.validate(alloc, .{ .expression = &case[0] }, .{}, null);
        try testing.expectEqual(case[1], rep.unique_nodes);
        try testing.expectEqual(case[2], rep.max_depth_seen);
        try testing.expectEqual(case[3], rep.estimated_emitted_nodes);
    }
    const bad_sw_cond: ControlFlow.Switch = .{
        .condition = dsl.ref(dsl.ident("bad id")),
        .prongs = &else_one,
    };
    const bad_sw_lbl: ControlFlow.Switch = .{
        .label = "bad lbl",
        .condition = dsl.ref(dsl.ident("tag")),
        .prongs = &else_one,
    };
    const bad_cont: Block.Jump = .{ .value = dsl.ident("bad id") };
    for ([_]struct { Expression, []const u8 }{
        .{ .{ .@"switch" = &bad_sw_cond }, "switch -> condition" },
        .{ .{ .@"switch" = &bad_sw_lbl }, "switch -> label" },
        .{ .{ .@"break" = dsl.ref(Block.Jump{ .label = "bad lbl" }) }, "break -> label" },
        .{ .{ .@"continue" = &bad_cont }, "continue -> value" },
    }) |case| {
        const tgt: Validation.Target = .{ .expression = &case[0] };
        try rejVal(tgt, error.InvalidIdentifier, .invalid_identifier, case[1]);
    }
}

test "40-level exponential pointer and slice diamond DAGs fail with NodeBudgetExceeded" {
    const alloc = testing.allocator;
    var ptr_chain: [41]Expression = undefined;
    ptr_chain[0] = dsl.ident("seed");
    for (1..ptr_chain.len) |idx| ptr_chain[idx] = .{ .binary = .{
        .operator = .add,
        .left = &ptr_chain[idx - 1],
        .right = &ptr_chain[idx - 1],
    } };

    const callee = dsl.ident("step");
    var slice_args: [40][2]Expression = undefined;
    var slice_chain: [41]Expression = undefined;
    slice_chain[0] = dsl.ident("seed");
    for (1..slice_chain.len) |idx| {
        const prev = slice_chain[idx - 1];
        slice_args[idx - 1] = .{ prev, prev };
        slice_chain[idx] = .{ .call = .{ .callee = &callee, .arguments = &slice_args[idx - 1] } };
    }
    for ([_]*const Expression{ &ptr_chain[40], &slice_chain[40] }) |root_expr| {
        var diag: ?Validation.Diagnostic = null;
        defer if (diag) |*item| item.deinit(alloc);
        try testing.expectError(
            error.NodeBudgetExceeded,
            Validation.validate(alloc, .{ .expression = root_expr }, .{}, &diag),
        );
        try testing.expectEqual(Diagnostics.Code.node_budget_exceeded, diag.?.code);
        try testing.expect(diag.?.path.len > 0);
    }
}

test "direct, indirect, slice, block, statement, and control-flow cycles fail with CycleDetected" {
    const alloc = testing.allocator;
    const leaf = dsl.ident("leaf");
    const flag = dsl.ident("flag");

    var self_cycle = dsl.ident("placeholder");
    self_cycle = .{ .unary = .{ .operator = .negation, .operand = &self_cycle } };
    var node_a = dsl.ident("placeholder");
    var node_b = dsl.ident("placeholder");
    var node_c: Expression = .{ .unary = .{ .operator = .bool_not, .operand = &node_a } };
    node_b = .{ .binary = .{ .operator = .add, .left = &leaf, .right = &node_c } };
    node_a = .{ .binary = .{ .operator = .mul, .left = &node_b, .right = &leaf } };

    const callee = dsl.ident("recurse");
    var cyclic_args = [_]Expression{dsl.ident("placeholder")};
    cyclic_args[0] = .{ .call = .{ .callee = &callee, .arguments = &cyclic_args } };

    var cyclic_block: Block = .{};
    const block_stmts = [_]Block.Statement{.{ .expression = .{ .block = &cyclic_block } }};
    cyclic_block.statements = &block_stmts;

    var cyclic_stmt = dsl.contStmt(null, null);
    const cyclic_if_stmt: ControlFlow.If = .{
        .condition = &flag,
        .then_body = .{ .block = .{} },
        .else_branch = .{ .body = .{ .statement = &cyclic_stmt } },
    };
    cyclic_stmt = .{ .@"if" = &cyclic_if_stmt };
    const wrapper: Block = .{ .statements = &.{cyclic_stmt} };

    var cyclic_if: ControlFlow.IfExpression = .{
        .condition = &flag,
        .then_expression = &leaf,
        .else_expression = &leaf,
    };
    const if_val: Expression = .{ .@"if" = &cyclic_if };
    cyclic_if.else_expression = &if_val;

    var cyclic_cont: ControlFlow.ContinueExpression = .{ .expression = leaf };
    const while_blk: Block = .{ .statements = &.{.{ .@"while" = &.{
        .condition = &flag,
        .continue_expression = &cyclic_cont,
        .body = .{ .block = .{} },
    } }} };
    const ok_while = try Validation.validate(alloc, .{ .block = &while_blk }, .{}, null);
    try testing.expectEqual(@as(usize, 5), ok_while.estimated_emitted_nodes);
    cyclic_cont = .{ .expression = self_cycle };

    for ([_]struct { Validation.Target, []const u8 }{
        .{ .{ .expression = &self_cycle }, "unary.operand" },
        .{ .{ .expression = &node_a }, "binary.left -> binary.right -> unary.operand" },
        .{ .{ .expression = &cyclic_args[0] }, "arguments[0]" },
        .{ .{ .block = &cyclic_block }, "statements[0] -> block" },
        .{ .{ .block = &wrapper }, "statements[0] -> if.else_body" },
        .{ .{ .expression = &if_val }, "if.else_expression" },
        .{
            .{ .block = &while_blk },
            "statements[0] -> while.continue_expression -> unary.operand -> unary.operand",
        },
    }) |case| try rejVal(case[0], error.CycleDetected, .cycle_detected, case[1]);
}

test "linear chains and deeper shared-subgraph references enforce max_depth" {
    var chain: [5]Expression = undefined;
    chain[0] = dsl.ident("base");
    for (1..chain.len) |idx|
        chain[idx] = .{ .unary = .{ .operator = .negation, .operand = &chain[idx - 1] } };
    const ok_rep = try Validation.validate(
        testing.allocator,
        .{ .expression = &chain[4] },
        .{ .max_depth = 4 },
        null,
    );
    try testing.expectEqual(@as(usize, 4), ok_rep.max_depth_seen);
    try rejValOpts(
        .{ .expression = &chain[4] },
        .{ .max_depth = 3 },
        error.DepthLimitExceeded,
        .depth_limit_exceeded,
        "unary.operand -> unary.operand -> unary.operand -> unary.operand",
    );

    const deeper_wrap: Expression = .{ .grouped = &chain[2] };
    const root_expr: Expression = .{ .binary = .{
        .operator = .add,
        .left = &chain[2],
        .right = &deeper_wrap,
    } };
    try rejValOpts(
        .{ .expression = &root_expr },
        .{ .max_depth = 3 },
        error.DepthLimitExceeded,
        .depth_limit_exceeded,
        "binary.right -> grouped",
    );
}

test "token spelling checks report exact pinned paths and support opt-out" {
    const alloc = testing.allocator;
    const valid_decl: Declaration = .{ .value = dsl.one };
    for ([_]struct { []const u8, anyerror, []const u8 }{
        .{ "", error.EmptyIdentifier, "declaration(\"\")" },
        .{ "foo bar", error.InvalidIdentifier, "declaration(\"foo bar\")" },
        .{ "const", error.InvalidIdentifier, "declaration(\"const\")" },
        .{ "_", error.InvalidIdentifier, "declaration(\"_\")" },
        .{ "u32", error.InvalidIdentifier, "declaration(\"u32\")" },
    }) |entry| {
        const tgt: Validation.Target = .{ .declaration = &valid_decl };
        try expectDeclFail(tgt, entry[0], .{}, entry[1], .invalid_identifier, entry[2]);
    }

    const good_id = dsl.ident("ok");
    const bad_id = dsl.ident("bad id");
    const bad_ptr_sent: Expression.PointerType = .{
        .child_type = &good_id,
        .kind = .{ .slice = &bad_id },
    };
    const bad_slice: Expression.Postfix.Slice = .{ .start = &bad_id };
    const bad_init: Expression.Initializer = .{ .type_expression = &bad_id };
    const bad_if: ControlFlow.IfExpression = .{
        .condition = &good_id,
        .then_expression = &bad_id,
        .else_expression = &good_id,
    };
    const no_spell: Validation.Options = .{ .validate_token_spellings = false };
    for ([_]struct { Expression, []const u8 }{
        .{ .{ .identifier = "a + 1" }, "<root>" },
        .{ .{ .enum_literal = "const" }, "<root>" },
        .{ dsl.field(good_id, "bad field"), "postfix.field" },
        .{ dsl.deref(bad_id), "postfix.base" },
        .{ dsl.index(good_id, bad_id), "postfix.index" },
        .{
            .{ .postfix = .{ .base = &good_id, .operation = .{ .slice = &bad_slice } } },
            "slice.start",
        },
        .{ .{ .pointer_type = &bad_ptr_sent }, "pointer_type.kind" },
        .{ .{ .initializer = &bad_init }, "initializer.type_expression" },
        .{ .{ .@"if" = &bad_if }, "if.then_expression" },
        .{ .{ .builtin_call = .{ .name = "import" } }, "builtin_call.name" },
        .{ .{ .error_set_type = &.{ "ValidErr", "bad err" } }, "error_set[1]" },
    }) |entry| {
        errdefer std.debug.print("bad expr path: {s}\n", .{entry[1]});
        const target: Validation.Target = .{ .expression = &entry[0] };
        try rejVal(target, error.InvalidIdentifier, .invalid_identifier, entry[1]);
        _ = try Validation.validate(alloc, target, no_spell, null);
    }
    for ([_]Expression{
        .{ .integer_literal = "12xyz" }, .{ .integer_literal = "01" },
        .{ .integer_literal = "1.5" },   .{ .string_literal = "\"unterminated" },
        .{ .char_literal = "'\xc3'" },
    }) |expr| {
        const target: Validation.Target = .{ .expression = &expr };
        try rejVal(target, error.InvalidLiteral, .invalid_literal, "<root>");
        _ = try Validation.validate(alloc, target, no_spell, null);
    }

    const cond = dsl.ident("maybe");
    const bad_label_blk: Block = .{ .label = "bad label" };
    const bad_ret_blk: Block = .{ .statements = &.{dsl.retStmt(bad_id)} };
    const bad_for_blk: Block = .{ .statements = &.{dsl.forStmt(
        &.{.{ .expression = cond }},
        &.{dsl.cap("u32", false)},
        .{ .block = .{} },
        null,
    )} };
    const bad_param_fn: FunctionDeclaration = .{ .parameters = &.{dsl.param("u32", dsl.u32_ty)} };
    for ([_]struct { Validation.Target, Diagnostics.Code, []const u8 }{
        .{ .{ .block = &bad_label_blk }, .invalid_identifier, "label" },
        .{ .{ .block = &bad_ret_blk }, .invalid_identifier, "statements[0] -> return" },
        .{ .{ .block = &bad_for_blk }, .invalid_capture, "statements[0] -> captures[0]" },
        .{ .{ .function = &bad_param_fn }, .invalid_identifier, "parameters[0]" },
    }) |case| try rejVal(case[0], error.InvalidIdentifier, case[1], case[2]);

    const ok_for_blk: Block = .{ .statements = &.{dsl.forStmt(
        &.{.{ .expression = cond }},
        &.{dsl.cap("_", false)},
        .{ .block = .{} },
        null,
    )} };
    _ = try Validation.validate(alloc, .{ .block = &ok_for_blk }, .{}, null);

    const sum = dsl.bin(.add, good_id, dsl.ident("foo bar"));
    const func: FunctionDeclaration = .{
        .parameters = &.{dsl.param("_", dsl.u32_ty)},
        .body = .{ .statements = &.{dsl.setStmt(good_id, sum)} },
    };
    try expectDeclFail(
        .{ .function = &func },
        "evaluateTransition",
        .{},
        error.InvalidIdentifier,
        .invalid_identifier,
        "declaration(\"evaluateTransition\") -> body -> statements[0] -> " ++
            "assignment.value -> binary.right",
    );
}

test "structural validation covers pointers, containers, functions, control flow, and BUG-2" {
    const alloc = testing.allocator;

    const bad_c_ptr = dsl.ptrType(.{
        .child_type = dsl.ref(dsl.u8_ty),
        .kind = .c,
        .is_allowzero = true,
    });
    try rejVal(
        .{ .expression = &bad_c_ptr },
        error.UnsupportedPointerQualifier,
        .unsupported_descriptor,
        "pointer_type.is_allowzero",
    );
    for ([_]Expression{
        dsl.ptrType(.{ .child_type = dsl.ref(dsl.u8_ty), .kind = .c, .is_const = true }),
        dsl.ptrType(.{
            .child_type = dsl.ref(dsl.u8_ty),
            .kind = .{ .many = null },
            .is_allowzero = true,
        }),
    }) |ok_ptr| _ = try Validation.validate(alloc, .{ .expression = &ok_ptr }, .{}, null);

    // Container structural errors + struct NonContiguousFields (union/enum covered in test_container).
    for ([_]struct { Container, anyerror, []const u8 }{
        .{
            dsl.enumOf(dsl.u8_ty, &.{dsl.fieldMem("bad", dsl.u8_ty, null)}),
            error.UnexpectedEnumFieldType,
            "fields[0]",
        },
        .{
            dsl.enumOf(null, &.{dsl.fieldMem("ok", null, dsl.one)}),
            error.MissingBackingType,
            "fields[0]",
        },
        .{
            dsl.unionOf(.untagged, &.{dsl.tagMem("empty")}),
            error.MissingFieldType,
            "field(\"empty\")",
        },
        .{ dsl.structOf(&.{
            dsl.fieldMem("first", dsl.u8_ty, null),
            dsl.declMem("flag", .private, &.{ .value = dsl.ident("true") }),
            dsl.fieldMem("late", dsl.u8_ty, null),
        }), error.NonContiguousFields, "members[2]" },
    }) |case| {
        const tgt: Validation.Target = .{ .container = &case[0] };
        try rejBoth(tgt, case[0], "BadBox", case[1], .invalid_descriptor, case[2]);
    }

    // Member order parity between raw emitRoot and Validation.validate.
    const broken_fn: FunctionDeclaration = .{ .parameters = &.{dsl.param(null, dsl.u8_ty)} };
    const mixed = dsl.structOf(&.{
        dsl.fnMem("broken", &broken_fn, .private),
        dsl.tagMem("missing"),
    });
    var raw_ctx = try AstContext.init(alloc);
    defer raw_ctx.deinit(alloc);
    try testing.expectError(
        error.MissingParameterName,
        helpers.emitUncheckedDecl(alloc, &raw_ctx, mixed, "Mixed", .public),
    );
    try helpers.expectUntouchedContext(&raw_ctx);
    try rejVal(
        .{ .container = &mixed },
        error.MissingParameterName,
        .invalid_descriptor,
        "member(\"broken\") -> parameters[0]",
    );

    const local_decl = comptime dsl.constDecl("tmp", null, dsl.one);
    for ([_]struct { Block.Statement, anyerror, []const u8 }{
        .{
            dsl.ifStmt(dsl.ident("cond"), .{ .statement = &local_decl }, null),
            error.InvalidBranchStatement,
            "statements[0] -> if.then_body",
        },
        .{
            dsl.forStmt(&.{}, &.{}, .{ .block = .{} }, null),
            error.EmptyForInputs,
            "statements[0] -> for.inputs",
        },
    }) |case| {
        const blk: Block = .{ .statements = &.{case[0]} };
        try rejVal(.{ .block = &blk }, case[1], .invalid_descriptor, case[2]);
    }
}

test "W6 validation rejects bad docs, tests, decl/fn/field qualifiers, and literals" {
    const alloc = testing.allocator;
    const inv_decl = error.InvalidDeclaration;
    const bad_lit = error.InvalidLiteral;

    // T1.1: Doc comments reject control bytes, local declarations, and anonymous function types.
    for ([_][]const u8{
        "bad\rline", "bad\tline", "bad\x00line", "bad\x07line", "bad\x7fline",
    }) |bad_doc| {
        var ctx = try AstContext.init(alloc);
        defer ctx.deinit(alloc);
        var diag: ?Validation.Diagnostic = null;
        defer if (diag) |*item| item.deinit(alloc);
        try testing.expectError(
            error.InvalidLiteral,
            ctx.emitRoot(alloc, .doc, bad_doc, .{ .diagnostic = &diag }),
        );
        try testing.expectEqual(Diagnostics.Code.invalid_literal, diag.?.code);
        try testing.expectEqualStrings("doc_comment", diag.?.path);
        try testing.expectEqual(AstContext.LifecycleState.building, ctx.state);
        try helpers.expectUntouchedContext(&ctx);

        const bad_decl: Declaration = .{ .doc_comment = bad_doc, .value = dsl.one };
        const bad_box: Container = .{ .doc_comment = bad_doc, .kind = .{ .@"struct" = .{} } };
        const bad_fld = dsl.structOf(&.{.{ .field = .{
            .doc_comment = bad_doc,
            .name = "value",
            .type_expression = dsl.u32_ty,
        } }});
        const bad_fn: FunctionDeclaration = .{ .doc_comment = bad_doc };
        try helpers.expectCheckedRejected(bad_decl, "bad", error.InvalidLiteral);
        for ([_]struct { Validation.Target, []const u8 }{
            .{ .{ .declaration = &bad_decl }, "doc_comment" },
            .{ .{ .container = &bad_box }, "doc_comment" },
            .{ .{ .container = &bad_fld }, "field(\"value\") -> doc_comment" },
            .{ .{ .function = &bad_fn }, "doc_comment" },
        }) |case| try rejVal(case[0], error.InvalidLiteral, .invalid_literal, case[1]);
    }

    // Global-only qualifiers are unrepresentable on Declaration.Local at compile time,
    // and local-only `is_comptime` is unrepresentable on global Declaration.
    comptime {
        std.debug.assert(!@hasField(Declaration, "is_comptime"));
        for ([_][]const u8{
            "doc_comment", "modifier", "is_threadlocal", "addrspace", "linksection",
        }) |global_only| std.debug.assert(!@hasField(Declaration.Local, global_only));
    }

    const doc_sig: FunctionDeclaration = .{
        .doc_comment = "not allowed on fn type",
        .return_type = dsl.void_ty,
    };
    const fn_doc_alias: Declaration = .{ .value = .{ .function_type = &doc_sig } };
    try rejBoth(
        .{ .declaration = &fn_doc_alias },
        fn_doc_alias,
        "BadFnDoc",
        error.InvalidFunctionModifier,
        .invalid_descriptor,
        "value -> doc_comment",
    );

    // T1.2: Declaration.Test validation (labeled blocks, bad string/identifier names).
    const labeled_test: Declaration.Test = .{
        .name = .{ .string = "\"labeled\"" },
        .body = .{ .label = "bad_lbl" },
    };
    try helpers.expectCheckedTestRejected(
        labeled_test,
        error.InvalidDeclaration,
        .invalid_descriptor,
        "body.label",
    );
    {
        var raw_ctx = try AstContext.init(alloc);
        defer raw_ctx.deinit(alloc);
        try testing.expectError(
            error.InvalidDeclaration,
            raw_ctx.emitRoot(alloc, .@"test", labeled_test, .{ .validation = null }),
        );
    }
    for ([_]struct { Declaration.Test.Name, anyerror, Diagnostics.Code }{
        .{ .{ .string = "unquoted" }, error.InvalidLiteral, .invalid_literal },
        .{ .{ .string = "\"unterminated" }, error.InvalidLiteral, .invalid_literal },
        .{ .{ .string = "\"\"" }, error.InvalidLiteral, .invalid_literal },
        .{ .{ .string = "\"a\\x00b\"" }, error.InvalidLiteral, .invalid_literal },
        .{ .{ .string = "123" }, error.InvalidLiteral, .invalid_literal },
        .{ .{ .identifier = "" }, error.EmptyIdentifier, .invalid_identifier },
        .{ .{ .identifier = "_" }, error.InvalidIdentifier, .invalid_identifier },
        .{ .{ .identifier = "u32" }, error.InvalidIdentifier, .invalid_identifier },
        .{ .{ .identifier = "const" }, error.InvalidIdentifier, .invalid_identifier },
        .{ .{ .identifier = "a-b" }, error.InvalidIdentifier, .invalid_identifier },
        .{ .{ .identifier = "a + b" }, error.InvalidIdentifier, .invalid_identifier },
    }) |case| try helpers.expectCheckedTestRejected(.{ .name = case[0] }, case[1], case[2], "name");
    for ([_]Declaration.Test.Name{
        .{ .identifier = "@\"_\"" },
        .{ .identifier = "@\"u32\"" },
    }) |name| {
        const decl: Declaration.Test = .{ .name = name };
        _ = try Validation.validate(alloc, .{ .@"test" = &decl }, .{}, null);
    }

    // T1.3: Declaration qualifiers (root, local, extern lib literals).
    try testing.expectEqual(
        Diagnostics.Code.invalid_descriptor,
        Diagnostics.codeFromError(error.InvalidDeclaration),
    );
    try testing.expect(Diagnostics.errorDetail(error.InvalidDeclaration).len > 0);
    for ([_]struct { Declaration, []const u8 }{
        .{ .{
            .kind = .variable,
            .modifier = .{ .@"extern" = null },
            .type_expression = dsl.ident("i32"),
            .value = dsl.one,
        }, "value" },
        .{ .{ .kind = .variable, .modifier = .{ .@"extern" = null } }, "type_expression" },
        .{ .{ .kind = .constant, .type_expression = dsl.u32_ty }, "value" },
        .{ .{ .kind = .variable, .modifier = .@"export", .type_expression = dsl.u32_ty }, "value" },
        .{ .{ .kind = .constant, .is_threadlocal = true, .value = dsl.zero }, "is_threadlocal" },
    }) |case| {
        const target: Validation.Target = .{ .declaration = &case[0] };
        try rejBoth(target, case[0], "bad_decl", inv_decl, .invalid_descriptor, case[1]);
    }
    for ([_]struct { Declaration.Local, anyerror, Diagnostics.Code, []const u8 }{
        .{
            .{ .name = "local", .type_expression = Expression.identPtr("u32") },
            inv_decl,
            .invalid_descriptor,
            "value",
        },
        .{
            .{ .name = "local", .kind = .variable, .is_comptime = true },
            inv_decl,
            .invalid_descriptor,
            "value",
        },
        .{
            .{ .name = "local", .is_comptime = true, .value = Expression.intPtr(1) },
            error.InvalidComptimeDeclaration,
            .invalid_descriptor,
            "is_comptime",
        },
        .{
            .{ .name = "_", .value = Expression.intPtr(1) },
            error.InvalidIdentifier,
            .invalid_identifier,
            "declaration.name",
        },
    }) |case| {
        const wrap_fn: FunctionDeclaration = .{
            .body = .{ .statements = &.{.{ .declaration = case[0] }} },
        };
        const path = try std.fmt.allocPrint(alloc, "body -> statements[0] -> {s}", .{case[3]});
        defer alloc.free(path);
        const target: Validation.Target = .{ .function = &wrap_fn };
        if (case[2] == .invalid_descriptor)
            try rejBoth(target, wrap_fn, "badFn", case[1], case[2], path)
        else
            try rejVal(target, case[1], case[2], path);
    }
    for ([_][]const u8{ "unquoted", "\"\"", "\"a\\x00b\"" }) |bad_lib| {
        const bad_ext: Declaration = .{
            .kind = .variable,
            .modifier = .{ .@"extern" = bad_lib },
            .type_expression = dsl.ident("c_int"),
        };
        const target: Validation.Target = .{ .declaration = &bad_ext };
        try rejBoth(target, bad_ext, "bad_ext", bad_lit, .invalid_literal, "modifier.extern");
    }

    // T1.4: multiline_string_literal and error_value validation.
    const empty_ml: Expression = .{ .multiline_string_literal = &.{} };
    const empty_decl: Declaration = .{ .value = empty_ml };
    const empty_target: Validation.Target = .{ .expression = &empty_ml };
    try rejBoth(empty_target, empty_decl, "empty_ml", bad_lit, .invalid_literal, "<root>");
    {
        var raw_ctx = try AstContext.init(alloc);
        defer raw_ctx.deinit(alloc);
        const res = raw_ctx.emitChild(alloc, .node, empty_ml);
        try testing.expectError(error.InvalidAstInvariant, res);
    }
    for ([_][]const u8{
        "line\nbreak", "line\rcarriage", "line\ttab", "line\x00nul", "line\x7fdel",
    }) |bad_line| {
        const expr: Expression = .{ .multiline_string_literal = &.{ "valid", bad_line } };
        const ml_path = "multiline_string_literal[1]";
        try rejVal(.{ .expression = &expr }, error.InvalidLiteral, .invalid_literal, ml_path);
    }
    for ([_]struct { []const u8, anyerror }{
        .{ "", error.EmptyIdentifier },      .{ "const", error.InvalidIdentifier },
        .{ "a-b", error.InvalidIdentifier }, .{ "a + b", error.InvalidIdentifier },
    }) |case| {
        const expr: Expression = .{ .error_value = case[0] };
        try rejVal(.{ .expression = &expr }, case[1], .invalid_identifier, "<root>");
    }

    // T2.3: Field comptime & align qualifier validation (authoritative copy; deduped from test_container).
    try testing.expectEqual(
        Diagnostics.Code.invalid_descriptor,
        Diagnostics.codeFromError(error.InvalidFieldQualifier),
    );
    try testing.expect(Diagnostics.errorDetail(error.InvalidFieldQualifier).len > 0);
    for ([_]struct { []const u8, Container, []const u8 }{
        .{
            "enum comptime",
            dsl.enumOf(null, &.{.{ .field = .{ .is_comptime = true, .name = "first" } }}),
            "field(\"first\")",
        },
        .{ "union comptime", dsl.unionOf(.inferred, &.{.{ .field = .{
            .is_comptime = true,
            .name = "slot",
            .type_expression = dsl.u32_ty,
        } }}), "field(\"slot\")" },
        .{
            "enum align",
            dsl.enumOf(null, &.{.{
                .field = .{ .name = "first", .alignment = Expression.intPtr(4) },
            }}),
            "field(\"first\")",
        },
        .{
            "union untyped align",
            dsl.unionOf(.inferred, &.{.{
                .field = .{ .name = "empty", .alignment = Expression.intPtr(4) },
            }}),
            "field(\"empty\")",
        },
        .{
            "struct comptime without default",
            dsl.structOf(&.{.{ .field = .{
                .is_comptime = true,
                .name = "tag",
                .type_expression = dsl.u8_ty,
            } }}),
            "field(\"tag\")",
        },
        .{
            "packed struct comptime",
            dsl.packedStruct(null, &.{.{ .field = .{
                .is_comptime = true,
                .name = "tag",
                .type_expression = dsl.u8_ty,
                .value = dsl.one,
            } }}),
            "field(\"tag\")",
        },
        .{
            "extern struct comptime",
            .{ .kind = .{ .@"struct" = .{ .layout = .@"extern" } }, .members = &.{.{ .field = .{
                .is_comptime = true,
                .name = "tag",
                .type_expression = dsl.u8_ty,
                .value = dsl.one,
            } }} },
            "field(\"tag\")",
        },
        .{
            "packed struct align",
            dsl.packedStruct(null, &.{.{ .field = .{
                .name = "bits",
                .type_expression = dsl.u8_ty,
                .alignment = Expression.intPtr(4),
            } }}),
            "field(\"bits\")",
        },
    }) |case| {
        errdefer std.debug.print("field qualifier case: {s}\n", .{case[0]});
        const inv_qual = error.InvalidFieldQualifier;
        const target: Validation.Target = .{ .container = &case[1] };
        try rejBoth(target, case[1], "BadFieldQual", inv_qual, .invalid_descriptor, case[2]);
    }
}

test "opaque descriptors honor allow_trusted and reject policies" {
    const alloc = testing.allocator;
    const OpaqueType = struct {
        pub fn emitType(
            _: *const @This(),
            mem: Allocator,
            ctx: *AstContext,
        ) zast.EmitError!Ast.Node.Index {
            return ctx.emitChild(mem, .node, dsl.u8_ty);
        }
    };
    const opaque_type: OpaqueType = .{};
    const opaque_expr = Expression.fromType(&opaque_type);
    const pair: Expression = .{
        .initializer = &.{ .entries = .{ .elements = &.{ opaque_expr, opaque_expr } } },
    };

    const trusted = try Validation.validate(alloc, .{ .expression = &pair }, .{}, null);
    try testing.expectEqual(@as(usize, 2), trusted.opaque_nodes_seen);
    try rejValOpts(
        .{ .expression = &pair },
        .{ .opaque_policy = .reject },
        error.OpaqueDescriptorUnchecked,
        .opaque_descriptor_unchecked,
        "elements[0]",
    );

    const trusted_root = try Validation.validate(
        alloc,
        .opaque_custom,
        .{ .declaration_name = "customValue" },
        null,
    );
    try testing.expectEqual(@as(usize, 1), trusted_root.opaque_nodes_seen);
    try expectDeclFail(
        .opaque_custom,
        "customValue",
        .{ .opaque_policy = .reject },
        error.OpaqueDescriptorUnchecked,
        .opaque_descriptor_unchecked,
        "declaration(\"customValue\")",
    );
}

test "container and function_type expressions validate cycles, structure, and memo keys" {
    const alloc = testing.allocator;

    var cyclic_struct = dsl.structOf(&.{});
    const cyclic_field = [_]Container.Member{
        dsl.fieldMem("self", .{ .container = &cyclic_struct }, null),
    };
    cyclic_struct.members = &cyclic_field;
    try testing.expectError(
        error.CycleDetected,
        Validation.validate(alloc, .{ .container = &cyclic_struct }, .{}, null),
    );

    var cyclic_fn: FunctionDeclaration = .{};
    cyclic_fn.return_type = .{ .function_type = &cyclic_fn };
    const cyclic_fn_expr: Expression = .{ .function_type = &cyclic_fn };
    try testing.expectError(
        error.CycleDetected,
        Validation.validate(alloc, .{ .expression = &cyclic_fn_expr }, .{}, null),
    );

    var ctx = try AstContext.init(alloc);
    defer ctx.deinit(alloc);
    const bad_fn_ty: FunctionDeclaration = .{ .modifier = .@"inline", .return_type = dsl.void_ty };
    for ([_]struct { Expression, []const u8, anyerror }{
        .{
            .{ .container = dsl.ref(dsl.structOf(&.{dsl.fieldMem("bad name", dsl.u32_ty, null)})) },
            "BadSpell",
            error.InvalidIdentifier,
        },
        .{
            .{ .container = dsl.ref(dsl.structOf(&.{dsl.tagMem("value")})) },
            "MissingType",
            error.MissingFieldType,
        },
        .{
            .{ .container = dsl.ref(dsl.enumOf(null, &.{dsl.fieldMem("alpha", dsl.u8_ty, null)})) },
            "BadEnum",
            error.UnexpectedEnumFieldType,
        },
        .{ .{ .function_type = &bad_fn_ty }, "BadFnType", error.InvalidFunctionModifier },
    }) |case| try testing.expectError(
        case[2],
        ctx.emitChecked(alloc, Declaration{ .value = case[0] }, case[1], .public),
    );
    try testing.expectEqual(AstContext.LifecycleState.building, ctx.state);
    try helpers.expectUntouchedContext(&ctx);

    const fn_bad_body: FunctionDeclaration = .{
        .parameters = &.{dsl.param(null, dsl.u32_ty)},
        .return_type = dsl.u32_ty,
        .body = .{ .statements = &.{dsl.retStmt(dsl.ident("bad ident"))} },
    };
    const fn_ty_decl: Declaration = .{ .value = .{ .function_type = &fn_bad_body } };
    const report = try Validation.validate(
        alloc,
        .{ .declaration = &fn_ty_decl },
        .{ .opaque_policy = .reject },
        null,
    );
    try testing.expectEqual(@as(usize, 0), report.opaque_nodes_seen);

    const dual_box = dsl.structOf(&.{
        dsl.declMem("Callback", .private, &.{ .value = .{ .function_type = &fn_bad_body } }),
        dsl.fnMem("impl", &fn_bad_body, .private),
    });
    try testing.expectError(
        error.MissingParameterName,
        Validation.validate(alloc, .{ .container = &dual_box }, .{}, null),
    );
}

test "checked emitRoot preserves context on preflight failure and poisons on emit failure" {
    const alloc = testing.allocator;
    const good_decl: Declaration = .{ .value = dsl.intLit("42") };

    var no_root: AstContext = .{};
    defer no_root.deinit(alloc);
    try expectEmitRootFail(
        &no_root,
        good_decl,
        "answer",
        .public,
        error.MissingRootNode,
        .invalid_lifecycle,
        "declaration(\"answer\")",
    );
    try testing.expectEqual(AstContext.LifecycleState.building, no_root.state);

    var ctx = try AstContext.init(alloc);
    defer ctx.deinit(alloc);
    var cyclic = dsl.ident("placeholder");
    cyclic = .{ .unary = .{ .operator = .negation, .operand = &cyclic } };
    try expectEmitRootFail(
        &ctx,
        Declaration{ .value = cyclic },
        "badCycle",
        .public,
        error.CycleDetected,
        .cycle_detected,
        "declaration(\"badCycle\") -> value -> unary.operand -> unary.operand",
    );
    try helpers.expectUntouchedContext(&ctx);

    var diag: ?Validation.Diagnostic = null;
    defer if (diag) |*item| item.deinit(alloc);
    const ok_item = .{ .descriptor = good_decl, .name = "answer", .visibility = .public };
    try ctx.emitRoot(alloc, .decl, ok_item, .{ .diagnostic = &diag });
    try testing.expectEqual(@as(?Validation.Diagnostic, null), diag);
    var owned = try ctx.finishOwned(alloc);
    defer owned.deinit(alloc);
    const rendered = try owned.renderAlloc(alloc);
    defer alloc.free(rendered);
    try testing.expectEqualStrings("pub const answer = 42;\n", rendered);

    var failing_ctx = try AstContext.init(alloc);
    defer failing_ctx.deinit(alloc);
    try expectEmitRootFail(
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
    try testing.expectError(error.InvalidLifecycle, failing_ctx.finishOwned(alloc));
}

test "validateAstInvariants and finishOwned reject corrupt AST buffers before renderAlloc" {
    const alloc = testing.allocator;

    var empty: AstContext = .{};
    defer empty.deinit(alloc);
    try testing.expectError(error.MissingRootNode, Validation.validateAstInvariants(&empty));
    _ = try empty.emitter(alloc).addNode(.identifier, 0, undefined);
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
        zero_destructure,
        oob_switch_subrange,
    };
    for (std.meta.tags(Corruption)) |kind| {
        var ctx = try AstContext.init(alloc);
        defer ctx.deinit(alloc);
        const out = ctx.emitter(alloc);
        switch (kind) {
            .root_main_token => ctx.nodes.items(.main_token)[0] = 1,
            .duplicate_root => {
                _ = try out.addNode(.identifier, try out.token(.identifier, "val"), undefined);
                ctx.nodes.items(.tag)[1] = .root;
            },
            .oob_main_token => _ = try out.addNode(.identifier, 99, undefined),
            .non_monotonic_tokens, .oob_token_start => {
                _ = try out.token(.identifier, "first");
                _ = try out.token(.identifier, "second");
                ctx.tokens.items(.start)[0] = 5;
                ctx.tokens.items(.start)[1] = if (kind == .non_monotonic_tokens) 2 else 999;
            },
            .stray_eof => {
                _ = try out.token(.identifier, "alpha");
                try out.syntax(.semicolon);
                ctx.tokens.items(.tag)[0] = .eof;
            },
            .oob_decl_index => try ctx.declarations.append(alloc, 5),
            .root_decl_index => try ctx.declarations.append(alloc, 0),
            .oob_child_node, .root_child_node => {
                const tok = try out.token(.minus, null);
                const bad: Ast.Node.Index = if (kind == .oob_child_node)
                    @fromBackingInt(42)
                else
                    .root;
                _ = try out.addNode(.negation, tok, .{ .node = bad });
            },
            .sentinel_slot => {
                const start = try out.addExtra(&.{@backingInt(Ast.Node.OptionalIndex.none)});
                _ = try out.addNode(.block, try out.token(.l_brace, null), .{ .extra_range = .{
                    .start = start,
                    .end = @fromBackingInt(@backingInt(start) + 1),
                } });
            },
            .zero_for_inputs, .oob_for_extra => {
                const inputs: u31 = if (kind == .zero_for_inputs) 0 else 2;
                _ = try out.addNode(.@"for", try out.token(.keyword_for, null), .{ .@"for" = .{
                    @fromBackingInt(0),
                    .{ .inputs = inputs, .has_else = kind == .oob_for_extra },
                } });
            },
            .oob_orelse_rhs => {
                const lhs = try ctx.emitChild(alloc, .node, dsl.ident("maybe"));
                _ = try out.addNode(.@"orelse", try out.token(.keyword_orelse, null), .{
                    .node_and_node = .{ lhs, @fromBackingInt(99) },
                });
            },
            .zero_destructure => {
                const rhs = try ctx.emitChild(alloc, .node, dsl.ident("pair"));
                _ = try out.addNode(.assign_destructure, try out.token(.equal, null), .{
                    .extra_and_node = .{ try out.addExtra(&.{0}), rhs },
                });
            },
            .oob_switch_subrange => {
                const cond = try ctx.emitChild(alloc, .node, dsl.ident("tag"));
                _ = try out.addNode(.@"switch", try out.token(.keyword_switch, null), .{
                    .node_and_extra = .{ cond, try out.addExtra(&.{ 10, 20 }) },
                });
            },
        }
        try testing.expectError(error.InvalidAstInvariant, Validation.validateAstInvariants(&ctx));
        try testing.expectError(error.InvalidAstInvariant, ctx.finishOwned(alloc));
        try testing.expectEqual(AstContext.LifecycleState.building, ctx.state);
    }
}

test "trusted custom fromType emitters using extra Zig AST tags pass finalization" {
    const alloc = testing.allocator;
    const UnreachableEmitter = struct {
        pub fn emitType(_: *const @This(), mem: Allocator, ctx: *AstContext) !Ast.Node.Index {
            const out = ctx.emitter(mem);
            const tok = try out.token(.keyword_unreachable, null);
            return out.addNode(.unreachable_literal, tok, undefined);
        }
    };
    const OrelseEmitter = struct {
        pub fn emitType(_: *const @This(), mem: Allocator, ctx: *AstContext) !Ast.Node.Index {
            const out = ctx.emitter(mem);
            const lhs = try ctx.emitChild(mem, .node, dsl.ident("maybe"));
            const tok = try out.token(.keyword_orelse, null);
            const rhs = try ctx.emitChild(mem, .node, dsl.ident("fallback"));
            return out.addNode(.@"orelse", tok, .{ .node_and_node = .{ lhs, rhs } });
        }
    };

    const unreach: UnreachableEmitter = .{};
    const orelse_emit: OrelseEmitter = .{};
    for ([_]struct { Expression, []const u8 }{
        .{ Expression.fromType(&unreach), "pub const value = unreachable;\n" },
        .{ Expression.fromType(&orelse_emit), "pub const value = maybe orelse fallback;\n" },
    }) |case| {
        const decl: Declaration = .{ .value = case[0] };
        const checked_out = try helpers.renderNamedDescription(alloc, decl, "value", .public);
        defer alloc.free(checked_out);
        try testing.expectEqualStrings(case[1], checked_out);

        var legacy = try AstContext.init(alloc);
        defer legacy.deinit(alloc);
        try helpers.emitUncheckedDecl(alloc, &legacy, decl, "value", .public);
        var tree = try legacy.finish(alloc);
        const src = tree.source;
        defer alloc.free(src);
        defer tree.deinit(alloc);
        const legacy_out = try tree.renderAlloc(alloc);
        defer alloc.free(legacy_out);
        try testing.expectEqualStrings(case[1], legacy_out);
    }
}

test "validateAstInvariants accepts parsed Zig 0.17.0 corpus across AST node layouts" {
    const alloc = testing.allocator;
    const corpus: [:0]const u8 =
        \\const bare = 1; pub const aligned align(4) = 2;
        \\extern var global_var: u32 align(4) addrspace(.generic) linksection(".data") = 0;
        \\const ErrSet = error{ Alpha, Beta }; const err_val = error.Alpha;
        \\const multi_str =
        \\    \\line one
        \\    \\line two
        \\;
        \\const PtrAlign = *align(2) u8; const PtrBit = *align(4:0:8) addrspace(.generic) const u8;
        \\const PtrSent = [*:0]align(2) const u8;
        \\const PtrFull = [*:0]align(2) addrspace(.generic) const u8;
        \\const ArrSent = [2:0]u8; const FnSimple = fn (u8) void;
        \\const FnOne = fn (u8) align(4) callconv(.c) void; const FnMulti = fn (u8, u16) void;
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
        \\const FrameAny = anyframe; const FrameTyped = anyframe->u8;
        \\fn kitchenSink(x: u32, y: u32, opt: ?u32, eu: ErrSet!u32, slice: [:0]u8) anyerror!void {
        \\    var local_full: u32 align(4) = x; var a: u32 = 1; var b: u32 = 2; a, b = .{ b, a };
        \\    a += b; a -= b; a *= b; a /= b; a %= b; a +%= b; a -%= b; a *%= b; a +|= b;
        \\    a -|= b; a *|= b; a &= b; a |= b; a ^= b; a <<= 1; a <<|= 1; a >>= 1;
        \\    defer a = 0; errdefer a = 0;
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
        \\    _ = comptime blk: { break :blk try eu; };
        \\    { a = 1; b = 2; {} } { a = 1; {} }
        \\    if (x == y) a = 1 else a = 2; if (x == 0) a = 3;
        \\    while (a > 0) : (a -= 1) { if (a == 2) continue; break; } else a = 0;
        \\    while (a > 0) : (a -= 1) {} while (a > 0) {}
        \\    for (0..3, slice) |idx, ch| { _ = .{ idx, ch }; } else {}
        \\    for (0..2) |idx| _ = idx;
        \\    const sw = switch (a) { 0 => 1, 1...3, 4 => 2, inline else => 3, };
        \\    _ = switch (a) { inline 0 => 1, inline 1, 2 => 2, else => 3 };
        \\    const out = asm volatile ("nop"
        \\        : [ret] "=r" (-> u32) : [inp] "r" (sw) : .{ .memory = true });
        \\    asm ("nop");
        \\    _ = .{ out, foo(1), foo(1, ), foo(1, 2, 3), foo(1, 2, 3, ) };
        \\    suspend {} resume a; _ = nosuspend foo(1); if (false) unreachable; return;
        \\}
        \\fn foo(a: anytype) void { _ = a; } test "named" { _ = bare; } test { _ = aligned; }
    ;

    var tree = try Ast.parse(alloc, corpus, .{});
    defer tree.deinit(alloc);
    try testing.expectEqual(@as(usize, 0), tree.errors.len);

    var ctx: AstContext = .{};
    defer ctx.deinit(alloc);
    try ctx.source.appendSlice(alloc, tree.source);
    const tok_tags = tree.tokens.items(.tag);
    const tok_starts = tree.tokens.items(.start);
    try testing.expect(tok_tags.len > 0 and tok_tags[tok_tags.len - 1] == .eof);
    for (tok_tags[0 .. tok_tags.len - 1], tok_starts[0 .. tok_tags.len - 1]) |tag, start|
        try ctx.tokens.append(alloc, .{ .tag = tag, .start = start });
    var seen_tags: std.EnumSet(Ast.Node.Tag) = .empty;
    const node_tags = tree.nodes.items(.tag);
    const node_toks = tree.nodes.items(.main_token);
    const node_data = tree.nodes.items(.data);
    for (node_tags, node_toks, node_data) |tag, tok, data| {
        try ctx.nodes.append(alloc, .{ .tag = tag, .main_token = tok, .data = data });
        seen_tags.insert(tag);
    }
    try ctx.extra_data.appendSlice(alloc, tree.extra_data);
    for (tree.rootDecls()) |decl_node| try ctx.declarations.append(alloc, @backingInt(decl_node));
    try testing.expectEqual(std.meta.tags(Ast.Node.Tag).len, seen_tags.count());
    try Validation.validateAstInvariants(&ctx);
}

test "Validation.Diagnostics formatting, escaping, aliases, and errorDetail cover every domain" {
    const alloc = testing.allocator;
    try comptime testing.expect(Validation.Diagnostics == zast.Diagnostics);
    try comptime testing.expect(Validation.Diagnostic == Diagnostics.Diagnostic);
    try comptime testing.expect(Validation.Code == Diagnostics.Code);

    try testing.expectEqualStrings(
        "opaque Expression.fromType descriptor cannot be validated under reject policy",
        Diagnostics.errorDetail(error.OpaqueDescriptorUnchecked),
    );
    try testing.expectEqualStrings(
        "container fields must be one contiguous group",
        Diagnostics.errorDetail(error.NonContiguousFields),
    );

    const rich_path =
        "declaration(\"bad\\\"name\") -> member(\"init\") -> members[1] -> field(\"val\") -> " ++
        "fields[2] -> parameters[3] -> statements[4] -> arguments[5] -> elements[6] -> " ++
        "inputs[7] -> captures[8] -> error_set[9] -> prongs[10] -> items[11] -> binary.right";
    for ([_]struct { Validation.Code, []const u8, []const u8, []const u8 }{
        .{
            .invalid_ast_invariant,
            "",
            "corrupt tree",
            "[invalid_ast_invariant] <root>: corrupt tree",
        },
        .{
            .invalid_identifier,
            rich_path,
            "bad token",
            "[invalid_identifier] " ++ rich_path ++ ": bad token",
        },
    }) |case| {
        var diag = try Validation.Diagnostic.init(alloc, case[0], case[1], case[2]);
        defer diag.deinit(alloc);
        const rendered = try diag.formatAlloc(alloc);
        defer alloc.free(rendered);
        try testing.expectEqualStrings(case[3], rendered);
    }

    inline for (@typeInfo(zast.Error).error_set.error_names.?) |err_name| {
        const err_val = @field(zast.Error, err_name);
        _ = Diagnostics.codeFromError(err_val);
        try testing.expect(Diagnostics.errorDetail(err_val).len > 0);
    }
}

fn allocationScenario(alloc: Allocator) !void {
    const leaf = dsl.ident("val");
    const shared: Expression = .{ .binary = .{ .operator = .add, .left = &leaf, .right = &leaf } };
    const ok_fn: FunctionDeclaration = .{
        .parameters = &.{dsl.param("val", dsl.u32_ty)},
        .return_type = dsl.u32_ty,
        .body = .{ .statements = &.{.{ .expression = .{ .@"return" = &shared } }} },
    };

    var ctx = try AstContext.init(alloc);
    defer ctx.deinit(alloc);
    var diag: ?Validation.Diagnostic = null;
    defer if (diag) |*item| item.deinit(alloc);

    const bad_item = .{
        .descriptor = Declaration{ .value = .{ .identifier = "bad id" } },
        .name = "broken",
        .visibility = .public,
    };
    if (ctx.emitRoot(alloc, .decl, bad_item, .{ .diagnostic = &diag })) |_| {
        return error.TestUnexpectedSuccess;
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidIdentifier => {
            const text = try diag.?.formatAlloc(alloc);
            alloc.free(text);
            diag.?.deinit(alloc);
            diag = null;
        },
        else => return err,
    }

    const ok_item = .{ .descriptor = &ok_fn, .name = "double", .visibility = .public };
    try ctx.emitRoot(alloc, .decl, ok_item, .{ .diagnostic = &diag });
    try helpers.finishAndRender(alloc, &ctx);
}

test "validation, diagnostic construction, and checked emitRoot survive OOM sweeps" {
    try helpers.checkAllocationFailures(allocationScenario, .{});
}
