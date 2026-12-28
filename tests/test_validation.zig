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
const Ctrl = zast.ControlFlow;
const Decl = zast.Declaration;
const Diag = zast.Diagnostics;
const Expr = zast.Expression;
const FnDecl = zast.FunctionDeclaration;
const Val = zast.Validation;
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
        vis: Decl.Visibility,
    ) !void {
        if (self.fail_after_write) {
            const out = ctx.emitter(alloc);
            _ = try out.addNode(.identifier, try out.token(.keyword_const, null), undefined);
            return error.CustomEmitBoom;
        }
        try helpers.emitUncheckedDecl(alloc, ctx, Decl{ .value = Expr.int(7) }, name, vis);
    }
};

fn expectDeclFail(
    target: Val.Target,
    name: []const u8,
    opts: Val.Options,
    err: anyerror,
    code: Diag.Code,
    path: []const u8,
) !void {
    var named = opts;
    named.declaration_name = name;
    try rejValOpts(target, named, err, code, path);
}

fn expectMetrics(rep: Val.Report, unique: usize, depth: usize, est: usize) !void {
    try testing.expectEqual(unique, rep.unique_nodes);
    try testing.expectEqual(depth, rep.max_depth_seen);
    try testing.expectEqual(est, rep.estimated_emitted_nodes);
}

test "shared pointer and call-slice DAGs report exact unique, depth, and expanded metrics" {
    const alloc = testing.allocator;
    const leaf = Expr.ident("wire");
    const mid: Expr = .{ .binary = .{ .operator = .add, .left = &leaf, .right = &leaf } };
    const top: Expr = .{ .binary = .{ .operator = .mul, .left = &mid, .right = &mid } };

    var diag: ?Val.Diagnostic = null;
    defer if (diag) |*item| item.deinit(alloc);
    const report = try Val.validate(alloc, .{ .expression = &top }, .{}, &diag);
    try testing.expectEqual(@as(?Val.Diagnostic, null), diag);
    try expectMetrics(report, 3, 2, 7);
    try testing.expectEqual(@as(usize, 0), report.opaque_nodes_seen);

    const decl: Decl = .{ .value = top };
    const decl_rep = try Val.validate(alloc, .{ .declaration = &decl }, .{}, null);
    try testing.expectEqual(@as(usize, 8), decl_rep.estimated_emitted_nodes);

    const callee = Expr.ident("mix");
    const shared_args = [_]Expr{ mid, leaf };
    const call_node: Expr = .{ .call = .{ .callee = &callee, .arguments = &shared_args } };
    const combined: Expr = .{
        .binary = .{ .operator = .add, .left = &call_node, .right = &call_node },
    };
    try expectMetrics(try Val.validate(alloc, .{ .expression = &combined }, .{}, null), 6, 3, 13);

    // P2 regression: single-counted metrics on break/continue/block/switch & clean switch paths.
    const else_one = [_]Ctrl.SwitchProng{.{ .items = null, .body = dsl.exprBody(dsl.one) }};
    const ok_sw: Ctrl.Switch = .{ .condition = Expr.identPtr("tag"), .prongs = &else_one };
    for ([_]struct { Expr, usize, usize, usize }{
        .{ .{ .@"break" = dsl.ref(Block.Jump{ .label = "ok_blk" }) }, 1, 0, 1 },
        .{ .{ .@"continue" = dsl.ref(Block.Jump{ .label = "ok_blk" }) }, 1, 0, 1 },
        .{ .{ .block = dsl.ref(Block{}) }, 1, 0, 1 },
        .{ .{ .@"switch" = &ok_sw }, 4, 2, 4 },
    }) |case| try expectMetrics(
        try Val.validate(alloc, .{ .expression = &case[0] }, .{}, null),
        case[1],
        case[2],
        case[3],
    );
    const bad_ident: Expr = .{ .identifier = "bad id" };
    const bad_sw_cond: Ctrl.Switch = .{ .condition = &bad_ident, .prongs = &else_one };
    const bad_sw_lbl: Ctrl.Switch = .{
        .label = "bad lbl",
        .condition = Expr.identPtr("tag"),
        .prongs = &else_one,
    };
    const bad_cont: Block.Jump = .{ .value = bad_ident };
    for ([_]struct { Expr, []const u8 }{
        .{ .{ .@"switch" = &bad_sw_cond }, "switch -> condition" },
        .{ .{ .@"switch" = &bad_sw_lbl }, "switch -> label" },
        .{ .{ .@"break" = dsl.ref(Block.Jump{ .label = "bad lbl" }) }, "break -> label" },
        .{ .{ .@"continue" = &bad_cont }, "continue -> value" },
    }) |case| {
        const tgt: Val.Target = .{ .expression = &case[0] };
        try rejVal(tgt, error.InvalidIdentifier, .invalid_identifier, case[1]);
    }
}

test "40-level exponential pointer and slice diamond DAGs fail with NodeBudgetExceeded" {
    const alloc = testing.allocator;
    var ptr_chain: [41]Expr = undefined;
    ptr_chain[0] = Expr.ident("seed");
    for (1..ptr_chain.len) |idx| ptr_chain[idx] = .{ .binary = .{
        .operator = .add,
        .left = &ptr_chain[idx - 1],
        .right = &ptr_chain[idx - 1],
    } };

    const callee = Expr.ident("step");
    var slice_args: [40][2]Expr = undefined;
    var slice_chain: [41]Expr = undefined;
    slice_chain[0] = Expr.ident("seed");
    for (1..slice_chain.len) |idx| {
        const prev = slice_chain[idx - 1];
        slice_args[idx - 1] = .{ prev, prev };
        slice_chain[idx] = .{ .call = .{ .callee = &callee, .arguments = &slice_args[idx - 1] } };
    }
    for ([_]*const Expr{ &ptr_chain[40], &slice_chain[40] }) |root_expr| {
        var diag: ?Val.Diagnostic = null;
        defer if (diag) |*item| item.deinit(alloc);
        try testing.expectError(
            error.NodeBudgetExceeded,
            Val.validate(alloc, .{ .expression = root_expr }, .{}, &diag),
        );
        try testing.expectEqual(Diag.Code.node_budget_exceeded, diag.?.code);
        try testing.expect(diag.?.path.len > 0);
    }
}

test "direct, indirect, slice, block, statement, and control-flow cycles fail with CycleDetected" {
    const alloc = testing.allocator;
    const leaf = Expr.ident("leaf");
    const flag = Expr.ident("flag");

    var self_cycle = Expr.ident("placeholder");
    self_cycle = .{ .unary = .{ .operator = .negation, .operand = &self_cycle } };
    var node_a = Expr.ident("placeholder");
    var node_b = Expr.ident("placeholder");
    var node_c: Expr = .{ .unary = .{ .operator = .bool_not, .operand = &node_a } };
    node_b = .{ .binary = .{ .operator = .add, .left = &leaf, .right = &node_c } };
    node_a = .{ .binary = .{ .operator = .mul, .left = &node_b, .right = &leaf } };

    const callee = Expr.ident("recurse");
    var cyclic_args = [_]Expr{Expr.ident("placeholder")};
    cyclic_args[0] = .{ .call = .{ .callee = &callee, .arguments = &cyclic_args } };

    var cyclic_block: Block = .{};
    const block_stmts = [_]Block.Statement{.{ .expression = .{ .block = &cyclic_block } }};
    cyclic_block.statements = &block_stmts;

    var cyclic_stmt = dsl.contStmt(null, null);
    const cyclic_if_stmt: Ctrl.If = .{
        .condition = &flag,
        .then_body = .{ .block = .{} },
        .else_branch = .{ .body = .{ .statement = &cyclic_stmt } },
    };
    cyclic_stmt = .{ .@"if" = &cyclic_if_stmt };
    const wrapper: Block = .{ .statements = &.{cyclic_stmt} };

    var cyclic_if: Ctrl.IfExpression = .{
        .condition = &flag,
        .then_expression = &leaf,
        .else_expression = &leaf,
    };
    const if_val: Expr = .{ .@"if" = &cyclic_if };
    cyclic_if.else_expression = &if_val;

    var cyclic_cont: Ctrl.ContinueExpression = .{ .expression = leaf };
    const while_blk: Block = .{ .statements = &.{.{ .@"while" = &.{
        .condition = &flag,
        .continue_expression = &cyclic_cont,
        .body = .{ .block = .{} },
    } }} };
    const ok_while = try Val.validate(alloc, .{ .block = &while_blk }, .{}, null);
    try testing.expectEqual(@as(usize, 5), ok_while.estimated_emitted_nodes);
    cyclic_cont = .{ .expression = self_cycle };

    for ([_]struct { Val.Target, []const u8 }{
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
    var chain: [5]Expr = undefined;
    chain[0] = Expr.ident("base");
    for (1..chain.len) |idx|
        chain[idx] = .{ .unary = .{ .operator = .negation, .operand = &chain[idx - 1] } };
    const ok_rep = try Val.validate(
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

    const deeper_wrap: Expr = .{ .grouped = &chain[2] };
    const root_expr: Expr = .{
        .binary = .{ .operator = .add, .left = &chain[2], .right = &deeper_wrap },
    };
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
    const valid_decl: Decl = .{ .value = dsl.one };
    for ([_]struct { []const u8, anyerror, []const u8 }{
        .{ "", error.EmptyIdentifier, "declaration(\"\")" },
        .{ "foo bar", error.InvalidIdentifier, "declaration(\"foo bar\")" },
        .{ "const", error.InvalidIdentifier, "declaration(\"const\")" },
        .{ "_", error.InvalidIdentifier, "declaration(\"_\")" },
        .{ "u32", error.InvalidIdentifier, "declaration(\"u32\")" },
    }) |entry| {
        const tgt: Val.Target = .{ .declaration = &valid_decl };
        try expectDeclFail(tgt, entry[0], .{}, entry[1], .invalid_identifier, entry[2]);
    }

    const good_id = Expr.ident("ok");
    const bad_id: Expr = .{ .identifier = "bad id" };
    const bad_ptr_sent: Expr.PointerType = .{
        .child_type = &good_id,
        .kind = .{ .slice = &bad_id },
    };
    const bad_slice: Expr.Postfix.Slice = .{ .start = &bad_id };
    const bad_init: Expr.Initializer = .{ .type_expression = &bad_id };
    const bad_if: Ctrl.IfExpression = .{
        .condition = &good_id,
        .then_expression = &bad_id,
        .else_expression = &good_id,
    };
    const no_spell: Val.Options = .{ .validate_token_spellings = false };
    const slice_expr: Expr = .{
        .postfix = .{ .base = &good_id, .operation = .{ .slice = &bad_slice } },
    };
    for ([_]struct { Expr, []const u8 }{
        .{ .{ .identifier = "a + 1" }, "<root>" },
        .{ .{ .enum_literal = "const" }, "<root>" },
        .{ dsl.field(good_id, "bad field"), "postfix.field" },
        .{ dsl.deref(bad_id), "postfix.base" },
        .{ dsl.index(good_id, bad_id), "postfix.index" },
        .{ slice_expr, "slice.start" },
        .{ .{ .pointer_type = &bad_ptr_sent }, "pointer_type.kind" },
        .{ .{ .initializer = &bad_init }, "initializer.type_expression" },
        .{ .{ .@"if" = &bad_if }, "if.then_expression" },
        .{ .{ .builtin_call = .{ .name = "import" } }, "builtin_call.name" },
        .{ .{ .error_set_type = &.{ "ValidErr", "bad err" } }, "error_set[1]" },
    }) |entry| {
        errdefer std.debug.print("bad expr path: {s}\n", .{entry[1]});
        const target: Val.Target = .{ .expression = &entry[0] };
        try rejVal(target, error.InvalidIdentifier, .invalid_identifier, entry[1]);
        _ = try Val.validate(alloc, target, no_spell, null);
    }
    for ([_]Expr{
        .{ .integer_literal = "12xyz" }, .{ .integer_literal = "01" },
        .{ .integer_literal = "1.5" },   .{ .string_literal = "\"unterminated" },
        .{ .char_literal = "'\xc3'" },
    }) |expr| {
        const target: Val.Target = .{ .expression = &expr };
        try rejVal(target, error.InvalidLiteral, .invalid_literal, "<root>");
        _ = try Val.validate(alloc, target, no_spell, null);
    }

    const cond = Expr.ident("maybe");
    const bad_label_blk: Block = .{ .label = "bad label" };
    const bad_ret_blk: Block = .{ .statements = &.{dsl.retStmt(bad_id)} };
    const bad_for_blk: Block = .{ .statements = &.{dsl.forStmt(
        &.{.{ .expression = cond }},
        &.{dsl.cap("u32", false)},
        .{ .block = .{} },
        null,
    )} };
    const bad_param_fn: FnDecl = .{ .parameters = &.{dsl.param("u32", dsl.u32_ty)} };
    for ([_]struct { Val.Target, Diag.Code, []const u8 }{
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
    _ = try Val.validate(alloc, .{ .block = &ok_for_blk }, .{}, null);

    const sum = dsl.bin(.add, good_id, .{ .identifier = "foo bar" });
    const func: FnDecl = .{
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

    const u8_ptr = Expr.identPtr("u8");
    const bad_c_ptr = dsl.ptrType(.{ .child_type = u8_ptr, .kind = .c, .is_allowzero = true });
    try rejVal(
        .{ .expression = &bad_c_ptr },
        error.UnsupportedPointerQualifier,
        .unsupported_descriptor,
        "pointer_type.is_allowzero",
    );
    for ([_]Expr{
        dsl.ptrType(.{ .child_type = u8_ptr, .kind = .c, .is_const = true }),
        dsl.ptrType(.{ .child_type = u8_ptr, .kind = .{ .many = null }, .is_allowzero = true }),
    }) |ok_ptr| _ = try Val.validate(alloc, .{ .expression = &ok_ptr }, .{}, null);

    // Container structural errors + struct NonContiguousFields (union/enum covered in test_container).
    const bad_enum_ty = dsl.enumOf(dsl.u8_ty, &.{dsl.fieldMem("bad", dsl.u8_ty, null)});
    const bad_enum_val = dsl.enumOf(null, &.{dsl.fieldMem("ok", null, dsl.one)});
    const bad_union = dsl.unionOf(.untagged, &.{dsl.tagMem("empty")});
    const split_struct = dsl.structOf(&.{
        dsl.fieldMem("first", dsl.u8_ty, null),
        dsl.declMem("flag", .private, &.{ .value = Expr.ident("true") }),
        dsl.fieldMem("late", dsl.u8_ty, null),
    });
    for ([_]struct { Container, anyerror, []const u8 }{
        .{ bad_enum_ty, error.UnexpectedEnumFieldType, "fields[0]" },
        .{ bad_enum_val, error.MissingBackingType, "fields[0]" },
        .{ bad_union, error.MissingFieldType, "field(\"empty\")" },
        .{ split_struct, error.NonContiguousFields, "members[2]" },
    }) |case| {
        const tgt: Val.Target = .{ .container = &case[0] };
        try rejBoth(tgt, case[0], "BadBox", case[1], .invalid_descriptor, case[2]);
    }

    // Member order parity between raw emitRoot and Validation.validate.
    const broken_fn: FnDecl = .{ .parameters = &.{dsl.param(null, dsl.u8_ty)} };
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
    const bad_if_stmt = dsl.ifStmt(Expr.ident("cond"), .{ .statement = &local_decl }, null);
    const empty_for = dsl.forStmt(&.{}, &.{}, .{ .block = .{} }, null);
    for ([_]struct { Block.Statement, anyerror, []const u8 }{
        .{ bad_if_stmt, error.InvalidBranchStatement, "statements[0] -> if.then_body" },
        .{ empty_for, error.EmptyForInputs, "statements[0] -> for.inputs" },
    }) |case| {
        const blk: Block = .{ .statements = &.{case[0]} };
        try rejVal(.{ .block = &blk }, case[1], .invalid_descriptor, case[2]);
    }
}

test "W6 validation rejects bad docs, tests, decl/fn/field qualifiers, and literals" {
    const alloc = testing.allocator;
    const inv_decl = error.InvalidDeclaration;
    const bad_lit = error.InvalidLiteral;
    const inv_desc = Diag.Code.invalid_descriptor;

    // T1.1: Doc comments reject control bytes, local declarations, and anonymous function types.
    for ([_][]const u8{
        "bad\rline", "bad\tline", "bad\x00line", "bad\x07line", "bad\x7fline",
    }) |bad_doc| {
        try helpers.expectDocRejected(bad_doc, bad_lit, .invalid_literal, "doc_comment");

        const bad_decl: Decl = .{ .doc_comment = bad_doc, .value = dsl.one };
        const bad_box: Container = .{ .doc_comment = bad_doc, .kind = .{ .@"struct" = .{} } };
        const bad_fld = dsl.structOf(&.{.{ .field = .{
            .doc_comment = bad_doc,
            .name = "value",
            .type_expression = dsl.u32_ty,
        } }});
        const bad_fn: FnDecl = .{ .doc_comment = bad_doc };
        try helpers.expectCheckedRejected(bad_decl, "bad", bad_lit);
        for ([_]struct { Val.Target, []const u8 }{
            .{ .{ .declaration = &bad_decl }, "doc_comment" },
            .{ .{ .container = &bad_box }, "doc_comment" },
            .{ .{ .container = &bad_fld }, "field(\"value\") -> doc_comment" },
            .{ .{ .function = &bad_fn }, "doc_comment" },
        }) |case| try rejVal(case[0], bad_lit, .invalid_literal, case[1]);
    }

    // Global-only qualifiers are unrepresentable on Declaration.Local at compile time,
    // and local-only `is_comptime` is unrepresentable on global Declaration.
    comptime {
        std.debug.assert(!@hasField(Decl, "is_comptime"));
        for ([_][]const u8{
            "doc_comment", "modifier", "is_threadlocal", "addrspace", "linksection",
        }) |global_only| std.debug.assert(!@hasField(Decl.Local, global_only));
    }

    const doc_sig: FnDecl = .{
        .doc_comment = "not allowed on fn type",
        .return_type = dsl.void_ty,
    };
    const fn_doc_alias: Decl = .{ .value = .{ .function_type = &doc_sig } };
    try rejBoth(
        .{ .declaration = &fn_doc_alias },
        fn_doc_alias,
        "BadFnDoc",
        error.InvalidFunctionModifier,
        inv_desc,
        "value -> doc_comment",
    );

    // T1.2: Declaration.Test validation (labeled blocks, bad string/identifier names).
    const labeled_test: Decl.Test = .{
        .name = .{ .string = "\"labeled\"" },
        .body = .{ .label = "bad_lbl" },
    };
    const rejTest = helpers.expectCheckedTestRejected;
    try rejTest(labeled_test, inv_decl, inv_desc, "body.label");
    {
        var raw_ctx = try AstContext.init(alloc);
        defer raw_ctx.deinit(alloc);
        const res = raw_ctx.emitRoot(alloc, .@"test", labeled_test, .{ .validation = null });
        try testing.expectError(inv_decl, res);
    }
    for ([_][]const u8{ "unquoted", "\"unterminated", "\"\"", "\"a\\x00b\"", "123" }) |bad_str|
        try rejTest(.{ .name = .{ .string = bad_str } }, bad_lit, .invalid_literal, "name");
    const empty_test: Decl.Test = .{ .name = .{ .identifier = "" } };
    try rejTest(empty_test, error.EmptyIdentifier, .invalid_identifier, "name");
    for ([_][]const u8{ "_", "u32", "const", "a-b", "a + b" }) |bad_name| {
        const bad_t: Decl.Test = .{ .name = .{ .identifier = bad_name } };
        try rejTest(bad_t, error.InvalidIdentifier, .invalid_identifier, "name");
    }
    for ([_]Decl.Test.Name{ .{ .identifier = "@\"_\"" }, .{ .identifier = "@\"u32\"" } }) |name| {
        const decl: Decl.Test = .{ .name = name };
        _ = try Val.validate(alloc, .{ .@"test" = &decl }, .{}, null);
    }

    // T1.3: Declaration qualifiers (root, local, extern lib literals).
    try testing.expectEqual(inv_desc, Diag.codeFromError(inv_decl));
    try testing.expect(Diag.errorDetail(inv_decl).len > 0);
    const ext_none: Decl.Modifier = .{ .@"extern" = null };
    const ext_with_val: Decl = .{
        .kind = .variable,
        .modifier = ext_none,
        .type_expression = Expr.ident("i32"),
        .value = dsl.one,
    };
    for ([_]struct { Decl, []const u8 }{
        .{ ext_with_val, "value" },
        .{ .{ .kind = .variable, .modifier = ext_none }, "type_expression" },
        .{ .{ .kind = .constant, .type_expression = dsl.u32_ty }, "value" },
        .{ .{ .kind = .variable, .modifier = .@"export", .type_expression = dsl.u32_ty }, "value" },
        .{ .{ .kind = .constant, .is_threadlocal = true, .value = dsl.zero }, "is_threadlocal" },
    }) |case| {
        const tgt: Val.Target = .{ .declaration = &case[0] };
        try rejBoth(tgt, case[0], "bad_decl", inv_decl, inv_desc, case[1]);
    }
    const u32_ptr = Expr.identPtr("u32");
    const one_ptr = Expr.intPtr(1);
    const inv_comp = error.InvalidComptimeDeclaration;
    const inv_id_err = error.InvalidIdentifier;
    const inv_id_code = Diag.Code.invalid_identifier;
    const loc_cases = [_]struct { Decl.Local, anyerror, Diag.Code, []const u8 }{
        .{ .{ .name = "local", .type_expression = u32_ptr }, inv_decl, inv_desc, "value" },
        .{
            .{ .name = "local", .kind = .variable, .is_comptime = true },
            inv_decl,
            inv_desc,
            "value",
        },
        .{
            .{ .name = "local", .is_comptime = true, .value = one_ptr },
            inv_comp,
            inv_desc,
            "is_comptime",
        },
        .{ .{ .name = "_", .value = one_ptr }, inv_id_err, inv_id_code, "declaration.name" },
    };
    for (loc_cases) |case| {
        const wrap_fn: FnDecl = .{ .body = .{ .statements = &.{.{ .declaration = case[0] }} } };
        const path = try std.fmt.allocPrint(alloc, "body -> statements[0] -> {s}", .{case[3]});
        defer alloc.free(path);
        const target: Val.Target = .{ .function = &wrap_fn };
        if (case[2] == inv_desc)
            try rejBoth(target, wrap_fn, "badFn", case[1], case[2], path)
        else
            try rejVal(target, case[1], case[2], path);
    }
    for ([_][]const u8{ "unquoted", "\"\"", "\"a\\x00b\"" }) |bad_lib| {
        const bad_ext: Decl = .{
            .kind = .variable,
            .modifier = .{ .@"extern" = bad_lib },
            .type_expression = Expr.ident("c_int"),
        };
        const tgt: Val.Target = .{ .declaration = &bad_ext };
        try rejBoth(tgt, bad_ext, "bad_ext", bad_lit, .invalid_literal, "modifier.extern");
    }

    // T1.4: multiline_string_literal and error_value validation.
    const empty_ml: Expr = .{ .multiline_string_literal = &.{} };
    const ml_decl: Decl = .{ .value = empty_ml };
    const ml_tgt: Val.Target = .{ .expression = &empty_ml };
    try rejBoth(ml_tgt, ml_decl, "empty_ml", bad_lit, .invalid_literal, "<root>");
    try helpers.expectChildRejected(.node, empty_ml, error.InvalidAstInvariant);
    for ([_][]const u8{
        "line\nbreak", "line\rcarriage", "line\ttab", "line\x00nul", "line\x7fdel",
    }) |bad_line| {
        const expr: Expr = .{ .multiline_string_literal = &.{ "valid", bad_line } };
        const tgt: Val.Target = .{ .expression = &expr };
        try rejVal(tgt, bad_lit, .invalid_literal, "multiline_string_literal[1]");
    }
    for ([_]struct { []const u8, anyerror }{
        .{ "", error.EmptyIdentifier },      .{ "const", error.InvalidIdentifier },
        .{ "a-b", error.InvalidIdentifier }, .{ "a + b", error.InvalidIdentifier },
    }) |case| {
        const expr: Expr = .{ .error_value = case[0] };
        try rejVal(.{ .expression = &expr }, case[1], .invalid_identifier, "<root>");
    }

    // T2.3: Field comptime & align qualifier validation (authoritative copy; deduped from test_container).
    try testing.expectEqual(inv_desc, Diag.codeFromError(error.InvalidFieldQualifier));
    try testing.expect(Diag.errorDetail(error.InvalidFieldQualifier).len > 0);
    const qField = struct {
        fn make(
            is_comp: bool,
            name: []const u8,
            typ: ?Expr,
            align_p: ?*const Expr,
            val: ?Expr,
        ) Container.Member {
            return .{ .field = .{
                .is_comptime = is_comp,
                .name = name,
                .type_expression = typ,
                .alignment = align_p,
                .value = val,
            } };
        }
    }.make;
    const checkQual = struct {
        fn run(label: []const u8, kind: Container.Kind, mem: Container.Member) !void {
            errdefer std.debug.print("field qualifier case: {s}\n", .{label});
            const box: Container = .{ .kind = kind, .members = &.{mem} };
            var buf: [32]u8 = undefined;
            const path = try std.fmt.bufPrint(&buf, "field(\"{s}\")", .{mem.field.name});
            const err = error.InvalidFieldQualifier;
            try rejBoth(.{ .container = &box }, box, "BadFieldQual", err, inv_desc, path);
        }
    }.run;
    const align4 = Expr.intPtr(4);
    const enum_k: Container.Kind = .{ .@"enum" = .{} };
    const union_k: Container.Kind = .{ .@"union" = .inferred };
    const struct_k: Container.Kind = .{ .@"struct" = .{} };
    const packed_k: Container.Kind = .{ .@"struct" = .{ .layout = .@"packed" } };
    const extern_k: Container.Kind = .{ .@"struct" = .{ .layout = .@"extern" } };
    try checkQual("enum comptime", enum_k, qField(true, "first", null, null, null));
    try checkQual("union comptime", union_k, qField(true, "slot", dsl.u32_ty, null, null));
    try checkQual("enum align", enum_k, qField(false, "first", null, align4, null));
    try checkQual("union untyped align", union_k, qField(false, "empty", null, align4, null));
    try checkQual("struct comptime", struct_k, qField(true, "tag", dsl.u8_ty, null, null));
    try checkQual("packed comptime", packed_k, qField(true, "tag", dsl.u8_ty, null, dsl.one));
    try checkQual("extern comptime", extern_k, qField(true, "tag", dsl.u8_ty, null, dsl.one));
    try checkQual("packed struct align", packed_k, qField(false, "bits", dsl.u8_ty, align4, null));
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
    const opaque_expr = Expr.fromType(&opaque_type);
    const elems = [_]Expr{ opaque_expr, opaque_expr };
    const pair: Expr = .{ .initializer = &.{ .entries = .{ .elements = &elems } } };
    const rej_opts: Val.Options = .{ .opaque_policy = .reject };
    const opq_err = error.OpaqueDescriptorUnchecked;

    const trusted = try Val.validate(alloc, .{ .expression = &pair }, .{}, null);
    try testing.expectEqual(@as(usize, 2), trusted.opaque_nodes_seen);
    try rejValOpts(
        .{ .expression = &pair },
        rej_opts,
        opq_err,
        .opaque_descriptor_unchecked,
        "elements[0]",
    );

    const custom_opts: Val.Options = .{ .declaration_name = "customValue" };
    const trusted_root = try Val.validate(alloc, .opaque_custom, custom_opts, null);
    try testing.expectEqual(@as(usize, 1), trusted_root.opaque_nodes_seen);
    try expectDeclFail(
        .opaque_custom,
        "customValue",
        rej_opts,
        opq_err,
        .opaque_descriptor_unchecked,
        "declaration(\"customValue\")",
    );
}

test "container and function_type expressions validate cycles, structure, and memo keys" {
    const alloc = testing.allocator;

    var cyclic_struct = dsl.structOf(&.{});
    const cyc_field = dsl.fieldMem("self", .{ .container = &cyclic_struct }, null);
    const cyclic_field = [_]Container.Member{cyc_field};
    cyclic_struct.members = &cyclic_field;
    const cyc_res = Val.validate(alloc, .{ .container = &cyclic_struct }, .{}, null);
    try testing.expectError(error.CycleDetected, cyc_res);

    var cyclic_fn: FnDecl = .{};
    cyclic_fn.return_type = .{ .function_type = &cyclic_fn };
    const cyclic_fn_expr: Expr = .{ .function_type = &cyclic_fn };
    const cyc_fn_res = Val.validate(alloc, .{ .expression = &cyclic_fn_expr }, .{}, null);
    try testing.expectError(error.CycleDetected, cyc_fn_res);

    var ctx = try AstContext.init(alloc);
    defer ctx.deinit(alloc);
    const bad_fn_ty: FnDecl = .{ .modifier = .@"inline", .return_type = dsl.void_ty };
    const bad_spell_box = dsl.structOf(&.{dsl.fieldMem("bad name", dsl.u32_ty, null)});
    const bad_type_box = dsl.structOf(&.{dsl.tagMem("value")});
    const bad_enum_box = dsl.enumOf(null, &.{dsl.fieldMem("alpha", dsl.u8_ty, null)});
    for ([_]struct { Expr, []const u8, anyerror }{
        .{ .{ .container = &bad_spell_box }, "BadSpell", error.InvalidIdentifier },
        .{ .{ .container = &bad_type_box }, "MissingType", error.MissingFieldType },
        .{ .{ .container = &bad_enum_box }, "BadEnum", error.UnexpectedEnumFieldType },
        .{ .{ .function_type = &bad_fn_ty }, "BadFnType", error.InvalidFunctionModifier },
    }) |case| {
        const decl: Decl = .{ .value = case[0] };
        try testing.expectError(case[2], ctx.emitChecked(alloc, decl, case[1], .public));
    }
    try testing.expectEqual(AstContext.LifecycleState.building, ctx.state);
    try helpers.expectUntouchedContext(&ctx);

    const fn_bad_body: FnDecl = .{
        .parameters = &.{dsl.param(null, dsl.u32_ty)},
        .return_type = dsl.u32_ty,
        .body = .{ .statements = &.{dsl.retStmt(.{ .identifier = "bad ident" })} },
    };
    const fn_ty_decl: Decl = .{ .value = .{ .function_type = &fn_bad_body } };
    const rej_opts: Val.Options = .{ .opaque_policy = .reject };
    const report = try Val.validate(alloc, .{ .declaration = &fn_ty_decl }, rej_opts, null);
    try testing.expectEqual(@as(usize, 0), report.opaque_nodes_seen);

    const dual_box = dsl.structOf(&.{
        dsl.declMem("Callback", .private, &.{ .value = .{ .function_type = &fn_bad_body } }),
        dsl.fnMem("impl", &fn_bad_body, .private),
    });
    const dual_res = Val.validate(alloc, .{ .container = &dual_box }, .{}, null);
    try testing.expectError(error.MissingParameterName, dual_res);
}

test "checked emitRoot preserves context on preflight failure and poisons on emit failure" {
    const alloc = testing.allocator;
    const good_decl: Decl = .{ .value = Expr.int(42) };
    const Vis = Decl.Visibility;

    var no_root: AstContext = .{};
    defer no_root.deinit(alloc);
    try helpers.expectEmitRootRejected(
        &no_root,
        .decl,
        .{ .descriptor = good_decl, .name = "answer", .visibility = Vis.public },
        .{},
        error.MissingRootNode,
        .invalid_lifecycle,
        "declaration(\"answer\")",
    );
    try testing.expectEqual(AstContext.LifecycleState.building, no_root.state);

    var ctx = try AstContext.init(alloc);
    defer ctx.deinit(alloc);
    var cyclic = Expr.ident("placeholder");
    cyclic = .{ .unary = .{ .operator = .negation, .operand = &cyclic } };
    try helpers.expectEmitRootRejected(
        &ctx,
        .decl,
        .{ .descriptor = Decl{ .value = cyclic }, .name = "badCycle", .visibility = Vis.public },
        .{},
        error.CycleDetected,
        .cycle_detected,
        "declaration(\"badCycle\") -> value -> unary.operand -> unary.operand",
    );
    try helpers.expectUntouchedContext(&ctx);

    var diag: ?Val.Diagnostic = null;
    defer if (diag) |*item| item.deinit(alloc);
    const ok_item = .{ .descriptor = good_decl, .name = "answer", .visibility = .public };
    try ctx.emitRoot(alloc, .decl, ok_item, .{ .diagnostic = &diag });
    try testing.expectEqual(@as(?Val.Diagnostic, null), diag);
    const rendered = try ctx.finishRenderAlloc(alloc);
    defer alloc.free(rendered);
    try testing.expectEqualStrings("pub const answer = 42;\n", rendered);

    var failing_ctx = try AstContext.init(alloc);
    defer failing_ctx.deinit(alloc);
    const boom_item = .{
        .descriptor = CustomRootEmitter{ .fail_after_write = true },
        .name = "broken",
        .visibility = Vis.private,
    };
    try helpers.expectEmitRootRejected(
        &failing_ctx,
        .decl,
        boom_item,
        .{},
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
    try testing.expectError(error.MissingRootNode, Val.validateAstInvariants(&empty));
    _ = try empty.emitter(alloc).addNode(.identifier, 0, undefined);
    try testing.expectError(error.InvalidRootNode, Val.validateAstInvariants(&empty));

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
        ast_self_cycle,
        ast_two_cycle_reachable,
        ast_token_tag_mismatch,
        ast_error_value_oob,
        ast_root_decl_bad_tag,
        ast_invalid_token_tag,
        ast_struct_init_underflow,
        ast_tok_at_eof_offset,
        fn_decl_bad_proto,
        test_decl_bad_name_tag,
        while_cont_tok1,
        switch_case_tok0,
        switch_case_inline_tok1,
        ptr_align_underflow,
        ptr_stray_tok,
        fn_proto_no_lparen,
        fn_proto_align_underflow,
        fn_proto_bang_underflow,
        catch_rhs_tok0,
        field_access_tok0,
        break_label_tok0,
        error_set_rbrace_tok0,
        empty_subrange_block,
        empty_block_two_semi,
        nested_container_bad_member,
        expr_slot_has_test_decl,
    };
    const decl_helper = struct {
        fn prefix(out: AstContext.Emitter) !Ast.TokenIndex {
            const kw_const = try out.token(.keyword_const, null);
            _ = try out.token(.identifier, "val");
            _ = try out.token(.equal, null);
            return kw_const;
        }
        fn wrap(
            out: AstContext.Emitter,
            kw_const: Ast.TokenIndex,
            init_node: Ast.Node.Index,
        ) !void {
            const decl_node = try out.addNode(.simple_var_decl, kw_const, .{
                .opt_node_and_opt_node = .{ .none, init_node.toOptional() },
            });
            try out.addDeclaration(decl_node);
        }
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
                const lhs = try ctx.emitChild(alloc, .node, Expr.ident("maybe"));
                _ = try out.addNode(.@"orelse", try out.token(.keyword_orelse, null), .{
                    .node_and_node = .{ lhs, @fromBackingInt(99) },
                });
            },
            .zero_destructure => {
                const rhs = try ctx.emitChild(alloc, .node, Expr.ident("pair"));
                _ = try out.addNode(.assign_destructure, try out.token(.equal, null), .{
                    .extra_and_node = .{ try out.addExtra(&.{0}), rhs },
                });
            },
            .oob_switch_subrange => {
                const cond = try ctx.emitChild(alloc, .node, Expr.ident("tag"));
                _ = try out.addNode(.@"switch", try out.token(.keyword_switch, null), .{
                    .node_and_extra = .{ cond, try out.addExtra(&.{ 10, 20 }) },
                });
            },
            .ast_self_cycle => {
                const kw_const = try decl_helper.prefix(out);
                const lparen = try out.token(.l_paren, null);
                const rparen = try out.token(.r_paren, null);
                _ = try out.token(.semicolon, null);
                const loop_node = try out.addNode(.grouped_expression, lparen, .{
                    .node_and_token = .{ @fromBackingInt(1), rparen },
                });
                try decl_helper.wrap(out, kw_const, loop_node);
            },
            .ast_two_cycle_reachable => {
                const kw_const = try decl_helper.prefix(out);
                const lp_one = try out.token(.l_paren, null);
                const lp_two = try out.token(.l_paren, null);
                const rp_two = try out.token(.r_paren, null);
                const rp_one = try out.token(.r_paren, null);
                _ = try out.token(.semicolon, null);
                const node_one = try out.addNode(.grouped_expression, lp_one, .{
                    .node_and_token = .{ @fromBackingInt(2), rp_one },
                });
                _ = try out.addNode(.grouped_expression, lp_two, .{
                    .node_and_token = .{ node_one, rp_two },
                });
                try decl_helper.wrap(out, kw_const, node_one);
            },
            .ast_token_tag_mismatch => {
                const tok = try out.token(.identifier, "val");
                _ = try out.token(.identifier, "next");
                const decl_node = try out.addNode(.simple_var_decl, tok, .{
                    .opt_node_and_opt_node = .{ .none, .none },
                });
                try out.addDeclaration(decl_node);
            },
            .ast_error_value_oob => {
                const kw_const = try decl_helper.prefix(out);
                const err_tok = try out.token(.keyword_error, null);
                const err_node = try out.addNode(.error_value, err_tok, undefined);
                try decl_helper.wrap(out, kw_const, err_node);
            },
            .ast_root_decl_bad_tag => {
                const num_tok = try out.token(.number_literal, "42");
                try out.addDeclaration(try out.addNode(.number_literal, num_tok, undefined));
            },
            .ast_invalid_token_tag => {
                const kw_const = try decl_helper.prefix(out);
                const bad_tok = try out.token(.invalid, "@@@");
                _ = try out.token(.semicolon, null);
                try decl_helper.wrap(
                    out,
                    kw_const,
                    try out.addNode(.number_literal, bad_tok, undefined),
                );
            },
            .ast_struct_init_underflow => {
                const num_tok = try out.token(.number_literal, "1");
                const kw_const = try decl_helper.prefix(out);
                _ = try out.token(.period, null);
                const lbrace = try out.token(.l_brace, null);
                _ = try out.token(.r_brace, null);
                _ = try out.token(.semicolon, null);
                const val_node = try out.addNode(.number_literal, num_tok, undefined);
                const init_node = try out.addNode(.struct_init_dot_two, lbrace, .{
                    .opt_node_and_opt_node = .{ val_node.toOptional(), .none },
                });
                try decl_helper.wrap(out, kw_const, init_node);
            },
            .ast_tok_at_eof_offset => {
                const kw_const = try decl_helper.prefix(out);
                const end_off: Ast.ByteOffset = @intCast(ctx.source.items.len);
                const bad_tok: Ast.TokenIndex = @intCast(ctx.tokens.len);
                try ctx.tokens.append(alloc, .{ .tag = .identifier, .start = end_off });
                try decl_helper.wrap(
                    out,
                    kw_const,
                    try out.addNode(.identifier, bad_tok, undefined),
                );
            },
            .fn_decl_bad_proto => {
                const fn_tok = try out.token(.keyword_fn, null);
                const lbrace = try out.token(.l_brace, null);
                _ = try out.token(.r_brace, null);
                const id_tok = try out.token(.identifier, "bad_fn");
                const bad_proto = try out.addNode(.identifier, id_tok, undefined);
                const body_node = try out.addNode(.block_two, lbrace, .{
                    .opt_node_and_opt_node = .{ .none, .none },
                });
                try out.addDeclaration(try out.addNode(.fn_decl, fn_tok, .{
                    .node_and_node = .{ bad_proto, body_node },
                }));
            },
            .test_decl_bad_name_tag => {
                const test_tok = try out.token(.keyword_test, null);
                const bad_name = try out.token(.number_literal, "1");
                const lbrace = try out.token(.l_brace, null);
                _ = try out.token(.r_brace, null);
                const body_node = try out.addNode(.block_two, lbrace, .{
                    .opt_node_and_opt_node = .{ .none, .none },
                });
                try out.addDeclaration(try out.addNode(.test_decl, test_tok, .{
                    .opt_token_and_node = .{ .fromToken(bad_name), body_node },
                }));
            },
            .while_cont_tok1 => {
                _ = try out.token(.l_paren, null);
                const cont_tok = try out.token(.identifier, "step");
                const kw_while = try out.token(.keyword_while, null);
                const cond_tok = try out.token(.identifier, "cond");
                const lbrace = try out.token(.l_brace, null);
                _ = try out.token(.r_brace, null);
                const cond_node = try out.addNode(.identifier, cond_tok, undefined);
                const cont_node = try out.addNode(.identifier, cont_tok, undefined);
                const blk_node = try out.addNode(.block_two, lbrace, .{
                    .opt_node_and_opt_node = .{ .none, .none },
                });
                const extra = try out.addExtraStruct(Ast.Node.WhileCont{
                    .cont_expr = cont_node,
                    .then_expr = blk_node,
                });
                _ = try out.addNode(.while_cont, kw_while, .{
                    .node_and_extra = .{ cond_node, extra },
                });
            },
            .switch_case_tok0, .switch_case_inline_tok1 => {
                if (kind == .switch_case_inline_tok1) _ = try out.token(.keyword_else, null);
                const arrow = try out.token(.equal_angle_bracket_right, null);
                const num = try out.token(.number_literal, "1");
                const val_node = try out.addNode(.number_literal, num, undefined);
                const case_tag: Ast.Node.Tag = if (kind == .switch_case_tok0)
                    .switch_case_one
                else
                    .switch_case_inline_one;
                _ = try out.addNode(case_tag, arrow, .{
                    .opt_node_and_node = .{ .none, val_node },
                });
            },
            .ptr_align_underflow, .ptr_stray_tok => {
                const align_tok = try out.token(.number_literal, "4");
                const star = try out.token(.asterisk, null);
                if (kind == .ptr_stray_tok) _ = try out.token(.plus, null);
                const child_tok = try out.token(.identifier, "u8");
                const align_opt: Ast.Node.OptionalIndex = if (kind == .ptr_align_underflow)
                    (try out.addNode(.number_literal, align_tok, undefined)).toOptional()
                else
                    .none;
                const child_node = try out.addNode(.identifier, child_tok, undefined);
                _ = try out.addNode(.ptr_type_aligned, star, .{
                    .opt_node_and_node = .{ align_opt, child_node },
                });
            },
            .fn_proto_no_lparen, .fn_proto_align_underflow, .fn_proto_bang_underflow => {
                const first_tok = if (kind == .fn_proto_bang_underflow)
                    try out.token(.bang, null)
                else
                    try out.token(.number_literal, "4");
                const ret_early = if (kind == .fn_proto_bang_underflow)
                    try out.token(.identifier, "void")
                else
                    0;
                const kw_fn = try out.token(.keyword_fn, null);
                if (kind != .fn_proto_no_lparen) {
                    _ = try out.token(.l_paren, null);
                    _ = try out.token(.r_paren, null);
                }
                const ret_tok = if (kind == .fn_proto_bang_underflow)
                    ret_early
                else
                    try out.token(.identifier, "void");
                const ret_node = try out.addNode(.identifier, ret_tok, undefined);
                if (kind == .fn_proto_align_underflow) {
                    const align_node = try out.addNode(.number_literal, first_tok, undefined);
                    const extra = try out.addExtraStruct(Ast.Node.FnProtoOne{
                        .param = .none,
                        .align_expr = align_node.toOptional(),
                        .addrspace_expr = .none,
                        .section_expr = .none,
                        .callconv_expr = .none,
                    });
                    try out.addDeclaration(try out.addNode(.fn_proto_one, kw_fn, .{
                        .extra_and_opt_node = .{ extra, ret_node.toOptional() },
                    }));
                } else {
                    try out.addDeclaration(try out.addNode(.fn_proto_simple, kw_fn, .{
                        .opt_node_and_opt_node = .{ .none, ret_node.toOptional() },
                    }));
                }
            },
            .catch_rhs_tok0 => {
                const rhs_tok = try out.token(.number_literal, "0");
                const lhs_tok = try out.token(.identifier, "res");
                const kw_catch = try out.token(.keyword_catch, null);
                const lhs = try out.addNode(.identifier, lhs_tok, undefined);
                const rhs = try out.addNode(.number_literal, rhs_tok, undefined);
                _ = try out.addNode(.@"catch", kw_catch, .{ .node_and_node = .{ lhs, rhs } });
            },
            .field_access_tok0 => {
                const name_tok = try out.token(.identifier, "fld");
                const base_tok = try out.token(.identifier, "obj");
                const dot_tok = try out.token(.period, null);
                const base = try out.addNode(.identifier, base_tok, undefined);
                _ = try out.addNode(.field_access, dot_tok, .{
                    .node_and_token = .{ base, name_tok },
                });
            },
            .break_label_tok0 => {
                const lbl_tok = try out.token(.identifier, "lbl");
                const kw_break = try out.token(.keyword_break, null);
                _ = try out.addNode(.@"break", kw_break, .{
                    .opt_token_and_opt_node = .{ .fromToken(lbl_tok), .none },
                });
            },
            .error_set_rbrace_tok0 => {
                const lbrace = try out.token(.l_brace, null);
                const kw_err = try out.token(.keyword_error, null);
                _ = try out.addNode(.error_set_decl, kw_err, .{
                    .token_and_token = .{ lbrace, lbrace },
                });
            },
            .empty_subrange_block => {
                const lbrace = try out.token(.l_brace, null);
                _ = try out.addNode(.block, lbrace, .{
                    .extra_range = .{ .start = @fromBackingInt(0), .end = @fromBackingInt(0) },
                });
            },
            .empty_block_two_semi => {
                const lbrace = try out.token(.l_brace, null);
                _ = try out.addNode(.block_two_semicolon, lbrace, .{
                    .opt_node_and_opt_node = .{ .none, .none },
                });
            },
            .nested_container_bad_member => {
                const kw_struct = try out.token(.keyword_struct, null);
                const num_tok = try out.token(.number_literal, "1");
                const num_node = try out.addNode(.number_literal, num_tok, undefined);
                _ = try out.addNode(.container_decl_two, kw_struct, .{
                    .opt_node_and_opt_node = .{ num_node.toOptional(), .none },
                });
            },
            .expr_slot_has_test_decl => {
                const kw_const = try decl_helper.prefix(out);
                const kw_test = try out.token(.keyword_test, null);
                const lbrace = try out.token(.l_brace, null);
                _ = try out.token(.r_brace, null);
                const blk_node = try out.addNode(.block_two, lbrace, .{
                    .opt_node_and_opt_node = .{ .none, .none },
                });
                const test_node = try out.addNode(.test_decl, kw_test, .{
                    .opt_token_and_node = .{ .none, blk_node },
                });
                try decl_helper.wrap(out, kw_const, test_node);
            },
        }
        try testing.expectError(error.InvalidAstInvariant, Val.validateAstInvariants(&ctx));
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
            const lhs = try ctx.emitChild(mem, .node, Expr.ident("maybe"));
            const tok = try out.token(.keyword_orelse, null);
            const rhs = try ctx.emitChild(mem, .node, Expr.ident("fallback"));
            return out.addNode(.@"orelse", tok, .{ .node_and_node = .{ lhs, rhs } });
        }
    };

    const unreach: UnreachableEmitter = .{};
    const orelse_emit: OrelseEmitter = .{};
    for ([_]struct { Expr, []const u8 }{
        .{ Expr.fromType(&unreach), "pub const value = unreachable;\n" },
        .{ Expr.fromType(&orelse_emit), "pub const value = maybe orelse fallback;\n" },
    }) |case| {
        const decl: Decl = .{ .value = case[0] };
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
    try Val.validateAstInvariants(&ctx);
}

test "Validation.Diagnostics formatting, escaping, aliases, and errorDetail cover every domain" {
    const alloc = testing.allocator;
    try comptime testing.expect(Val.Diagnostics == zast.Diagnostics);
    try comptime testing.expect(Val.Diagnostic == Diag.Diagnostic);
    try comptime testing.expect(Val.Code == Diag.Code);

    try testing.expectEqualStrings(
        "opaque Expression.fromType descriptor cannot be validated under reject policy",
        Diag.errorDetail(error.OpaqueDescriptorUnchecked),
    );
    try testing.expectEqualStrings(
        "container fields must be one contiguous group",
        Diag.errorDetail(error.NonContiguousFields),
    );

    const rich_path =
        "declaration(\"bad\\\"name\") -> member(\"init\") -> members[1] -> field(\"val\") -> " ++
        "fields[2] -> parameters[3] -> statements[4] -> arguments[5] -> elements[6] -> " ++
        "inputs[7] -> captures[8] -> error_set[9] -> prongs[10] -> items[11] -> binary.right";
    for ([_]struct { Val.Code, []const u8, []const u8, []const u8 }{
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
        var diag = try Val.Diagnostic.init(alloc, case[0], case[1], case[2]);
        defer diag.deinit(alloc);
        const rendered = try diag.formatAlloc(alloc);
        defer alloc.free(rendered);
        try testing.expectEqualStrings(case[3], rendered);
    }

    inline for (@typeInfo(zast.Error).error_set.error_names.?) |err_name| {
        const err_val = @field(zast.Error, err_name);
        _ = Diag.codeFromError(err_val);
        try testing.expect(Diag.errorDetail(err_val).len > 0);
    }
}

fn allocationScenario(alloc: Allocator) !void {
    const leaf = Expr.ident("val");
    const shared: Expr = .{ .binary = .{ .operator = .add, .left = &leaf, .right = &leaf } };
    const ok_fn: FnDecl = .{
        .parameters = &.{dsl.param("val", dsl.u32_ty)},
        .return_type = dsl.u32_ty,
        .body = .{ .statements = &.{.{ .expression = .{ .@"return" = &shared } }} },
    };

    var ctx = try AstContext.init(alloc);
    defer ctx.deinit(alloc);
    var diag: ?Val.Diagnostic = null;
    defer if (diag) |*item| item.deinit(alloc);

    const bad_item = .{
        .descriptor = Decl{ .value = .{ .identifier = "bad id" } },
        .name = "broken",
        .visibility = .public,
    };
    if (ctx.emitRoot(alloc, .decl, bad_item, .{ .diagnostic = &diag })) |_| {
        return error.TestUnexpectedSuccess;
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidIdentifier => {
            alloc.free(try diag.?.formatAlloc(alloc));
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

test "Validation enforces byte budgets on diamond DAGs and rejects pointer-discard captures" {
    const alloc = testing.allocator;

    // 1. 19-node depth-18 diamond DAG with a 4 KiB string leaf exceeds default 64 MiB byte budget.
    var big_lit: [4098]u8 = undefined;
    big_lit[0] = '"';
    @memset(big_lit[1 .. big_lit.len - 1], 'a');
    big_lit[big_lit.len - 1] = '"';
    var levels: [19]Expr = undefined;
    levels[0] = .{ .string_literal = &big_lit };
    for (1..levels.len) |idx| levels[idx] = .{ .binary = .{
        .operator = .array_cat,
        .left = &levels[idx - 1],
        .right = &levels[idx - 1],
    } };
    const diamond_path = "binary.left -> binary.left -> binary.left -> binary.left -> binary.right";
    try rejValOpts(
        .{ .expression = &levels[18] },
        .{},
        error.ByteBudgetExceeded,
        .byte_budget_exceeded,
        diamond_path,
    );
    // Byte budget still applies even when spelling checks are disabled.
    try rejValOpts(
        .{ .expression = &levels[18] },
        .{ .validate_token_spellings = false },
        error.ByteBudgetExceeded,
        .byte_budget_exceeded,
        diamond_path,
    );
    // Smaller sub-DAG fits and reports accurate estimated_emitted_bytes.
    const small_rep = try Val.validate(alloc, .{ .expression = &levels[2] }, .{}, null);
    try testing.expect(small_rep.estimated_emitted_bytes >= 4 * big_lit.len);

    // Custom tight byte cap catches multiline strings, error sets, and doc comments.
    const tight: Val.Options = .{ .max_emitted_bytes = 24 };
    const big_multi: Expr = .{ .multiline_string_literal = &.{ "0123456789abcdef", "0123456789" } };
    try rejValOpts(
        .{ .expression = &big_multi },
        tight,
        error.ByteBudgetExceeded,
        .byte_budget_exceeded,
        "<root>",
    );
    const big_doc: Decl = .{
        .doc_comment = "012345678901234567890123456789",
        .value = Expr.int(0),
    };
    try rejValOpts(
        .{ .declaration = &big_doc },
        tight,
        error.ByteBudgetExceeded,
        .byte_budget_exceeded,
        "<root>",
    );

    // Unnamed anytype parameters also count toward max_emitted_bytes (flat and diamond DAG).
    const anytype_params: [32]FnDecl.Parameter = @splat(.{
        .name = null,
        .type_spec = .@"anytype",
    });
    const anytype_fn: FnDecl = .{ .parameters = &anytype_params, .return_type = dsl.void_ty };
    const anytype_expr: Expr = .{ .function_type = &anytype_fn };
    try rejValOpts(
        .{ .expression = &anytype_expr },
        tight,
        error.ByteBudgetExceeded,
        .byte_budget_exceeded,
        "parameters[2]",
    );

    // 2. Pointer capture on discard `|*_|` (and `@"\x5f"`/`@"\u{5f}"`) rejected across all forms.
    const ptr_discard: Ctrl.Capture = .{ .name = "_", .by_pointer = true };
    const esc_discard: Ctrl.Capture = .{ .name = "@\"\\x5f\"", .by_pointer = true };
    const flag_ptr = Expr.identPtr("flag");
    const if_esc: Ctrl.If = .{
        .condition = flag_ptr,
        .payload_capture = esc_discard,
        .then_body = .{ .block = .{} },
    };
    const if_esc_blk: Block = .{ .statements = &.{.{ .@"if" = &if_esc }} };
    try rejValOpts(
        .{ .block = &if_esc_blk },
        .{},
        error.InvalidIdentifier,
        .invalid_capture,
        "statements[0] -> if.payload_capture",
    );
    const if_stmt: Ctrl.If = .{
        .condition = flag_ptr,
        .payload_capture = ptr_discard,
        .then_body = .{ .block = .{} },
    };
    const if_blk: Block = .{ .statements = &.{.{ .@"if" = &if_stmt }} };
    const if_expr: Ctrl.IfExpression = .{
        .condition = flag_ptr,
        .payload_capture = ptr_discard,
        .then_expression = Expr.intPtr(1),
        .else_expression = Expr.intPtr(0),
    };
    const while_stmt: Ctrl.While = .{
        .condition = flag_ptr,
        .payload_capture = ptr_discard,
        .body = .{ .block = .{} },
    };
    const while_blk: Block = .{ .statements = &.{.{ .@"while" = &while_stmt }} };
    const for_stmt: Ctrl.For = .{
        .inputs = &.{.{ .expression = Expr.ident("items") }},
        .captures = &.{ptr_discard},
        .body = .{ .block = .{} },
    };
    const for_blk: Block = .{ .statements = &.{.{ .@"for" = &for_stmt }} };
    const sw_expr: Ctrl.Switch = .{
        .condition = flag_ptr,
        .prongs = &.{.{ .items = null, .capture = ptr_discard, .body = .{ .block = .{} } }},
    };
    const sw_val: Expr = .{ .@"switch" = &sw_expr };
    const if_val: Expr = .{ .@"if" = &if_expr };

    for ([_]struct { Val.Target, []const u8 }{
        .{ .{ .block = &if_blk }, "statements[0] -> if.payload_capture" },
        .{ .{ .expression = &if_val }, "if.payload_capture" },
        .{ .{ .block = &while_blk }, "statements[0] -> while.payload_capture" },
        .{ .{ .block = &for_blk }, "statements[0] -> captures[0]" },
        .{ .{ .expression = &sw_val }, "switch -> prongs[0] -> capture" },
    }) |case| {
        for ([_]bool{ true, false }) |check_spellings| try rejValOpts(
            case[0],
            .{ .validate_token_spellings = check_spellings },
            error.InvalidIdentifier,
            .invalid_capture,
            case[1],
        );
    }
}

test "AstInvariants rejects var_decl/asm in expr, bad fn params, for pipe, bad error set" {
    const alloc = testing.allocator;

    // 1. `*_var_decl` nested in an expression slot (init_node of outer var_decl).
    {
        var ctx = try AstContext.init(alloc);
        defer ctx.deinit(alloc);
        const out = ctx.emitter(alloc);
        const outer_const = try out.token(.keyword_const, null);
        _ = try out.token(.identifier, "outer");
        _ = try out.syntax(.equal);
        const inner_const = try out.token(.keyword_const, null);
        _ = try out.token(.identifier, "inner");
        _ = try out.syntax(.equal);
        const num = try out.token(.number_literal, "1");
        try out.syntax(.semicolon);
        const lit = try out.addNode(.number_literal, num, undefined);
        const inner = try out.addNode(.simple_var_decl, inner_const, .{
            .opt_node_and_opt_node = .{ .none, lit.toOptional() },
        });
        const outer = try out.addNode(.simple_var_decl, outer_const, .{
            .opt_node_and_opt_node = .{ .none, inner.toOptional() },
        });
        try out.addDeclaration(outer);
        try testing.expectError(error.InvalidAstInvariant, Val.validateAstInvariants(&ctx));
    }

    // 2. `.asm_input` nested in an expression slot.
    {
        var ctx = try AstContext.init(alloc);
        defer ctx.deinit(alloc);
        const out = ctx.emitter(alloc);
        const k_const = try out.token(.keyword_const, null);
        _ = try out.token(.identifier, "bad");
        _ = try out.syntax(.equal);
        _ = try out.syntax(.l_bracket);
        const name = try out.token(.identifier, "a");
        _ = try out.token(.string_literal, "\"r\"");
        const val_tok = try out.token(.identifier, "x");
        const rparen = try out.token(.r_paren, null);
        try out.syntax(.semicolon);
        const val_node = try out.addNode(.identifier, val_tok, undefined);
        const asm_in = try out.addNode(.asm_input, name, .{
            .node_and_token = .{ val_node, rparen },
        });
        const decl_node = try out.addNode(.simple_var_decl, k_const, .{
            .opt_node_and_opt_node = .{ .none, asm_in.toOptional() },
        });
        try out.addDeclaration(decl_node);
        try testing.expectError(error.InvalidAstInvariant, Val.validateAstInvariants(&ctx));
    }

    // 3. `.fn_proto_simple` whose parameter node has firstToken <= lparen.
    {
        var ctx = try AstContext.init(alloc);
        defer ctx.deinit(alloc);
        const out = ctx.emitter(alloc);
        const early_id = try out.token(.identifier, "u32");
        const k_const = try out.token(.keyword_const, null);
        _ = try out.token(.identifier, "Fn");
        _ = try out.syntax(.equal);
        const k_fn = try out.token(.keyword_fn, null);
        _ = try out.syntax(.l_paren);
        _ = try out.syntax(.r_paren);
        const ret_tok = try out.token(.identifier, "void");
        try out.syntax(.semicolon);
        const early_node = try out.addNode(.identifier, early_id, undefined);
        const ret_node = try out.addNode(.identifier, ret_tok, undefined);
        const proto = try out.addNode(.fn_proto_simple, k_fn, .{
            .opt_node_and_opt_node = .{ early_node.toOptional(), ret_node.toOptional() },
        });
        const decl_node = try out.addNode(.simple_var_decl, k_const, .{
            .opt_node_and_opt_node = .{ .none, proto.toOptional() },
        });
        try out.addDeclaration(decl_node);
        try testing.expectError(error.InvalidAstInvariant, Val.validateAstInvariants(&ctx));
    }

    // 4. `.for_simple` missing capture `.pipe` token.
    {
        var ctx = try AstContext.init(alloc);
        defer ctx.deinit(alloc);
        const out = ctx.emitter(alloc);
        const k_const = try out.token(.keyword_const, null);
        _ = try out.token(.identifier, "bad_for");
        _ = try out.syntax(.equal);
        const k_for = try out.token(.keyword_for, null);
        _ = try out.syntax(.l_paren);
        const in_tok = try out.token(.identifier, "items");
        _ = try out.syntax(.r_paren);
        _ = try out.token(.identifier, "x");
        const lbrace = try out.token(.l_brace, null);
        _ = try out.syntax(.r_brace);
        try out.syntax(.semicolon);
        const in_node = try out.addNode(.identifier, in_tok, undefined);
        const blk_node = try out.addNode(.block_two, lbrace, .{
            .opt_node_and_opt_node = .{ .none, .none },
        });
        const for_node = try out.addNode(.for_simple, k_for, .{
            .node_and_node = .{ in_node, blk_node },
        });
        const decl_node = try out.addNode(.simple_var_decl, k_const, .{
            .opt_node_and_opt_node = .{ .none, for_node.toOptional() },
        });
        try out.addDeclaration(decl_node);
        try testing.expectError(error.InvalidAstInvariant, Val.validateAstInvariants(&ctx));
    }

    // 5. `.error_set_decl` with non-identifier token inside `{ ... }`.
    {
        var ctx = try AstContext.init(alloc);
        defer ctx.deinit(alloc);
        const out = ctx.emitter(alloc);
        const k_const = try out.token(.keyword_const, null);
        _ = try out.token(.identifier, "BadErr");
        _ = try out.syntax(.equal);
        const k_err = try out.token(.keyword_error, null);
        const lbrace = try out.token(.l_brace, null);
        _ = try out.token(.number_literal, "1");
        const rbrace = try out.token(.r_brace, null);
        try out.syntax(.semicolon);
        const err_set = try out.addNode(.error_set_decl, k_err, .{
            .token_and_token = .{ lbrace, rbrace },
        });
        const decl_node = try out.addNode(.simple_var_decl, k_const, .{
            .opt_node_and_opt_node = .{ .none, err_set.toOptional() },
        });
        try out.addDeclaration(decl_node);
        try testing.expectError(error.InvalidAstInvariant, Val.validateAstInvariants(&ctx));
    }
}

test "Validation strict_unicode rejects bad UTF-8 and Bidi and checks block comments" {
    const alloc = testing.allocator;
    const strict: Val.Options = .{ .strict_unicode = true };

    // Valid UTF-8 passes under strict_unicode.
    const good_str: Expr = .{ .string_literal = "\"caf\xc3\xa9\"" };
    _ = try Val.validate(alloc, .{ .expression = &good_str }, strict, null);

    // Invalid UTF-8 and Trojan-Source Bidi controls rejected under strict_unicode (default allows).
    const bad_utf8_str: Expr = .{ .string_literal = "\"\xff\"" };
    const bidi_str: Expr = .{ .string_literal = "\"safe\xe2\x80\xae\"" };
    const bidi_ident: Expr = .{ .identifier = "@\"bad\xe2\x81\xa6\"" };
    const bidi_multi: Expr = .{ .multiline_string_literal = &.{"ok\xd8\x9c"} };
    const bidi_err_set: Expr = .{ .error_set_type = &.{"@\"Err\xe2\x80\xae\""} };
    const bidi_doc: Decl = .{ .doc_comment = "doc\xe2\x80\xae", .value = Expr.int(0) };
    const bidi_ext: Decl = .{
        .modifier = .{ .@"extern" = "\"lib\xe2\x80\xae\"" },
        .type_expression = dsl.u32_ty,
    };
    const bidi_test_str: Decl.Test = .{ .name = .{ .string = "\"t\xe2\x80\xae\"" } };
    const bidi_test_id: Decl.Test = .{ .name = .{ .identifier = "@\"t\xe2\x80\xae\"" } };
    const bidi_cmt_blk: Block = .{ .statements = &.{.{ .comment = "note\xe2\x80\xae" }} };

    _ = try Val.validate(alloc, .{ .expression = &bad_utf8_str }, .{}, null);
    _ = try Val.validate(alloc, .{ .expression = &bidi_str }, .{}, null);

    for ([_]struct { Val.Target, anyerror, Val.Code, []const u8 }{
        .{ .{ .expression = &bad_utf8_str }, error.InvalidLiteral, .invalid_literal, "<root>" },
        .{ .{ .expression = &bidi_str }, error.InvalidLiteral, .invalid_literal, "<root>" },
        .{
            .{ .expression = &bidi_ident },
            error.InvalidIdentifier,
            .invalid_identifier,
            "<root>",
        },
        .{
            .{ .expression = &bidi_multi },
            error.InvalidLiteral,
            .invalid_literal,
            "multiline_string_literal[0]",
        },
        .{
            .{ .expression = &bidi_err_set },
            error.InvalidIdentifier,
            .invalid_identifier,
            "error_set[0]",
        },
        .{ .{ .declaration = &bidi_doc }, error.InvalidLiteral, .invalid_literal, "doc_comment" },
        .{
            .{ .declaration = &bidi_ext },
            error.InvalidLiteral,
            .invalid_literal,
            "modifier.extern",
        },
        .{ .{ .@"test" = &bidi_test_str }, error.InvalidLiteral, .invalid_literal, "name" },
        .{ .{ .@"test" = &bidi_test_id }, error.InvalidIdentifier, .invalid_identifier, "name" },
        .{
            .{ .block = &bidi_cmt_blk },
            error.InvalidLiteral,
            .invalid_literal,
            "statements[0] -> comment",
        },
    }) |case| try rejValOpts(case[0], strict, case[1], case[2], case[3]);

    // Checked `emitRoot(.doc, ...)` honors `strict_unicode` only when spellings are enabled.
    var ctx = try AstContext.init(alloc);
    defer ctx.deinit(alloc);
    var diag: ?Val.Diagnostic = null;
    defer if (diag) |*item| item.deinit(alloc);
    try testing.expectError(
        error.InvalidLiteral,
        ctx.emitRoot(alloc, .doc, "header\xe2\x80\xae", .{
            .validation = strict,
            .diagnostic = &diag,
        }),
    );
    try testing.expectEqualStrings("doc_comment", diag.?.path);
    try ctx.emitRoot(alloc, .doc, "header\xe2\x80\xae", .{
        .validation = .{ .validate_token_spellings = false, .strict_unicode = true },
    });

    // Block comments enforce byte budget and line-text rules.
    const bad_cmt_blk: Block = .{ .statements = &.{.{ .comment = "bad\x01" }} };
    try rejValOpts(
        .{ .block = &bad_cmt_blk },
        .{},
        error.InvalidLiteral,
        .invalid_literal,
        "statements[0] -> comment",
    );
    const big_cmt_blk: Block = .{
        .statements = &.{.{ .comment = "012345678901234567890123456789" }},
    };
    try rejValOpts(
        .{ .block = &big_cmt_blk },
        .{ .max_emitted_bytes = 20 },
        error.ByteBudgetExceeded,
        .byte_budget_exceeded,
        "statements[0]",
    );
}

test "AstInvariants rejects lastToken OOB, fn/asm mismatches, and truncated tails" {
    const alloc = testing.allocator;
    const CaseFn = *const fn (Allocator, *AstContext) anyerror!void;

    const cases = [_]CaseFn{
        // B1: `for_simple` referencing invalid empty `container_decl_two` at higher node index.
        struct {
            fn build(mem: Allocator, ctx: *AstContext) !void {
                const out = ctx.emitter(mem);
                const k_const = try out.token(.keyword_const, null);
                _ = try out.token(.identifier, "val");
                try out.syntax(.equal);
                const k_for = try out.token(.keyword_for, null);
                try out.syntax(.l_paren);
                const k_struct = try out.token(.keyword_struct, null);
                const for_node = try out.addNode(.for_simple, k_for, .{
                    .node_and_node = .{ @fromBackingInt(2), @fromBackingInt(3) },
                });
                _ = try out.addNode(.container_decl_two, k_struct, .{
                    .opt_node_and_opt_node = .{ .none, .none },
                });
                _ = try out.addNode(.identifier, k_struct, undefined);
                const decl_node = try out.addNode(.simple_var_decl, k_const, .{
                    .opt_node_and_opt_node = .{ .none, for_node.toOptional() },
                });
                try out.addDeclaration(decl_node);
            }
        }.build,
        // B2: `fn_proto_simple` with unbacked ident token inside `()` when `params.len == 0`.
        struct {
            fn build(mem: Allocator, ctx: *AstContext) !void {
                const out = ctx.emitter(mem);
                const k_const = try out.token(.keyword_const, null);
                _ = try out.token(.identifier, "Fn");
                try out.syntax(.equal);
                const k_fn = try out.token(.keyword_fn, null);
                try out.syntax(.l_paren);
                _ = try out.token(.identifier, "u32");
                try out.syntax(.r_paren);
                const ret_tok = try out.token(.identifier, "void");
                try out.syntax(.semicolon);
                const ret_node = try out.addNode(.identifier, ret_tok, undefined);
                const proto = try out.addNode(.fn_proto_simple, k_fn, .{
                    .opt_node_and_opt_node = .{ .none, ret_node.toOptional() },
                });
                const decl_node = try out.addNode(.simple_var_decl, k_const, .{
                    .opt_node_and_opt_node = .{ .none, proto.toOptional() },
                });
                try out.addDeclaration(decl_node);
            }
        }.build,
        // B2: `fn_proto` with `comptime` directly before `)` skipping `rparen`.
        struct {
            fn build(mem: Allocator, ctx: *AstContext) !void {
                const out = ctx.emitter(mem);
                const k_const = try out.token(.keyword_const, null);
                _ = try out.token(.identifier, "Fn");
                try out.syntax(.equal);
                const k_fn = try out.token(.keyword_fn, null);
                try out.syntax(.l_paren);
                try out.syntax(.keyword_comptime);
                try out.syntax(.r_paren);
                const ret_tok = try out.token(.identifier, "void");
                try out.syntax(.semicolon);
                const ret_node = try out.addNode(.identifier, ret_tok, undefined);
                const extra = try out.addExtraStruct(Ast.Node.FnProto{
                    .params_start = @fromBackingInt(0),
                    .params_end = @fromBackingInt(0),
                    .align_expr = .none,
                    .addrspace_expr = .none,
                    .section_expr = .none,
                    .callconv_expr = .none,
                });
                const proto = try out.addNode(.fn_proto, k_fn, .{
                    .extra_and_opt_node = .{ extra, ret_node.toOptional() },
                });
                const decl_node = try out.addNode(.simple_var_decl, k_const, .{
                    .opt_node_and_opt_node = .{ .none, proto.toOptional() },
                });
                try out.addDeclaration(decl_node);
            }
        }.build,
        // B2: `asm` with `asm_input` ordered before `asm_output`.
        struct {
            fn build(mem: Allocator, ctx: *AstContext) !void {
                const out = ctx.emitter(mem);
                const k_const = try out.token(.keyword_const, null);
                _ = try out.token(.identifier, "val");
                try out.syntax(.equal);
                const k_asm = try out.token(.keyword_asm, null);
                try out.syntax(.l_paren);
                const tmpl = try out.token(.string_literal, "\"nop\"");
                try out.syntax(.colon);
                try out.syntax(.colon);
                try out.syntax(.l_bracket);
                const in_name = try out.token(.identifier, "inp");
                try out.syntax(.r_bracket);
                _ = try out.token(.string_literal, "\"r\"");
                try out.syntax(.l_paren);
                const in_val = try out.token(.identifier, "arg");
                const in_rp = try out.token(.r_paren, null);
                try out.syntax(.comma);
                try out.syntax(.l_bracket);
                const out_name = try out.token(.identifier, "out");
                try out.syntax(.r_bracket);
                _ = try out.token(.string_literal, "\"=r\"");
                try out.syntax(.l_paren);
                _ = try out.token(.identifier, "res");
                const out_rp = try out.token(.r_paren, null);
                const rparen = try out.token(.r_paren, null);
                try out.syntax(.semicolon);
                const tmpl_node = try out.addNode(.string_literal, tmpl, undefined);
                const in_node = try out.addNode(.identifier, in_val, undefined);
                const asm_in = try out.addNode(.asm_input, in_name, .{
                    .node_and_token = .{ in_node, in_rp },
                });
                const asm_out = try out.addNode(.asm_output, out_name, .{
                    .opt_node_and_token = .{ .none, out_rp },
                });
                const start = try out.addExtra(&.{ @backingInt(asm_in), @backingInt(asm_out) });
                const extra = try out.addExtraStruct(Ast.Node.Asm{
                    .items_start = start,
                    .items_end = @fromBackingInt(@backingInt(start) + 2),
                    .clobbers = .none,
                    .rparen = rparen,
                });
                const asm_node = try out.addNode(.@"asm", k_asm, .{
                    .node_and_extra = .{ tmpl_node, extra },
                });
                const decl_node = try out.addNode(.simple_var_decl, k_const, .{
                    .opt_node_and_opt_node = .{ .none, asm_node.toOptional() },
                });
                try out.addDeclaration(decl_node);
            }
        }.build,
        // B2: `asm_output` with `.arrow` token and `.none` type expression.
        struct {
            fn build(mem: Allocator, ctx: *AstContext) !void {
                const out = ctx.emitter(mem);
                const k_const = try out.token(.keyword_const, null);
                _ = try out.token(.identifier, "val");
                try out.syntax(.equal);
                const k_asm = try out.token(.keyword_asm, null);
                try out.syntax(.l_paren);
                const tmpl = try out.token(.string_literal, "\"nop\"");
                try out.syntax(.colon);
                try out.syntax(.l_bracket);
                const out_name = try out.token(.identifier, "out");
                try out.syntax(.r_bracket);
                _ = try out.token(.string_literal, "\"=r\"");
                try out.syntax(.l_paren);
                try out.syntax(.arrow);
                const out_rp = try out.token(.r_paren, null);
                const rparen = try out.token(.r_paren, null);
                try out.syntax(.semicolon);
                const tmpl_node = try out.addNode(.string_literal, tmpl, undefined);
                const asm_out = try out.addNode(.asm_output, out_name, .{
                    .opt_node_and_token = .{ .none, out_rp },
                });
                const start = try out.addExtra(&.{@backingInt(asm_out)});
                const extra = try out.addExtraStruct(Ast.Node.Asm{
                    .items_start = start,
                    .items_end = @fromBackingInt(@backingInt(start) + 1),
                    .clobbers = .none,
                    .rparen = rparen,
                });
                const asm_node = try out.addNode(.@"asm", k_asm, .{
                    .node_and_extra = .{ tmpl_node, extra },
                });
                const decl_node = try out.addNode(.simple_var_decl, k_const, .{
                    .opt_node_and_opt_node = .{ .none, asm_node.toOptional() },
                });
                try out.addDeclaration(decl_node);
            }
        }.build,
        // B2: `asm` with empty items and clobbers at token 0 (`firstToken < 3`).
        struct {
            fn build(mem: Allocator, ctx: *AstContext) !void {
                const out = ctx.emitter(mem);
                const clob_tok = try out.token(.identifier, "clob");
                const k_const = try out.token(.keyword_const, null);
                _ = try out.token(.identifier, "val");
                try out.syntax(.equal);
                const k_asm = try out.token(.keyword_asm, null);
                try out.syntax(.l_paren);
                const tmpl = try out.token(.string_literal, "\"nop\"");
                const rparen = try out.token(.r_paren, null);
                try out.syntax(.semicolon);
                const clob_node = try out.addNode(.identifier, clob_tok, undefined);
                const tmpl_node = try out.addNode(.string_literal, tmpl, undefined);
                const extra = try out.addExtraStruct(Ast.Node.Asm{
                    .items_start = @fromBackingInt(0),
                    .items_end = @fromBackingInt(0),
                    .clobbers = clob_node.toOptional(),
                    .rparen = rparen,
                });
                const asm_node = try out.addNode(.@"asm", k_asm, .{
                    .node_and_extra = .{ tmpl_node, extra },
                });
                const decl_node = try out.addNode(.simple_var_decl, k_const, .{
                    .opt_node_and_opt_node = .{ .none, asm_node.toOptional() },
                });
                try out.addDeclaration(decl_node);
            }
        }.build,
        // B2: empty `container_decl_arg` truncated at EOF.
        struct {
            fn build(mem: Allocator, ctx: *AstContext) !void {
                const out = ctx.emitter(mem);
                const k_const = try out.token(.keyword_const, null);
                _ = try out.token(.identifier, "Tag");
                try out.syntax(.equal);
                const k_enum = try out.token(.keyword_enum, null);
                try out.syntax(.l_paren);
                const arg_tok = try out.token(.identifier, "u8");
                const arg_node = try out.addNode(.identifier, arg_tok, undefined);
                const extra = try out.addExtraStruct(Ast.Node.SubRange{
                    .start = @fromBackingInt(0),
                    .end = @fromBackingInt(0),
                });
                const cont = try out.addNode(.container_decl_arg, k_enum, .{
                    .node_and_extra = .{ arg_node, extra },
                });
                const decl_node = try out.addNode(.simple_var_decl, k_const, .{
                    .opt_node_and_opt_node = .{ .none, cont.toOptional() },
                });
                try out.addDeclaration(decl_node);
            }
        }.build,
        // B2: non-empty `tagged_union_two` with main token at EOF.
        struct {
            fn build(mem: Allocator, ctx: *AstContext) !void {
                const out = ctx.emitter(mem);
                const k_const = try out.token(.keyword_const, null);
                _ = try out.token(.identifier, "Tag");
                try out.syntax(.equal);
                const fld_tok = try out.token(.identifier, "arm");
                const uni_tok = try out.token(.keyword_union, null);
                const fld_node = try out.addNode(.container_field_init, fld_tok, .{
                    .node_and_opt_node = .{ @fromBackingInt(2), .none },
                });
                _ = try out.addNode(.identifier, fld_tok, undefined);
                const uni_node = try out.addNode(.tagged_union_two, uni_tok, .{
                    .opt_node_and_opt_node = .{ fld_node.toOptional(), .none },
                });
                const decl_node = try out.addNode(.simple_var_decl, k_const, .{
                    .opt_node_and_opt_node = .{ .none, uni_node.toOptional() },
                });
                try out.addDeclaration(decl_node);
            }
        }.build,
        // B2: `while_simple` with condition ending at EOF.
        struct {
            fn build(mem: Allocator, ctx: *AstContext) !void {
                const out = ctx.emitter(mem);
                const k_const = try out.token(.keyword_const, null);
                _ = try out.token(.identifier, "val");
                try out.syntax(.equal);
                const k_while = try out.token(.keyword_while, null);
                try out.syntax(.l_paren);
                const body_tok = try out.token(.identifier, "body");
                const cond_tok = try out.token(.identifier, "cond");
                const body_node = try out.addNode(.identifier, body_tok, undefined);
                const cond_node = try out.addNode(.identifier, cond_tok, undefined);
                const while_node = try out.addNode(.while_simple, k_while, .{
                    .node_and_node = .{ cond_node, body_node },
                });
                const decl_node = try out.addNode(.simple_var_decl, k_const, .{
                    .opt_node_and_opt_node = .{ .none, while_node.toOptional() },
                });
                try out.addDeclaration(decl_node);
            }
        }.build,
        // B2: `for` with `has_else` and `then_expr` ending at EOF.
        struct {
            fn build(mem: Allocator, ctx: *AstContext) !void {
                const out = ctx.emitter(mem);
                const k_const = try out.token(.keyword_const, null);
                _ = try out.token(.identifier, "val");
                try out.syntax(.equal);
                const k_for = try out.token(.keyword_for, null);
                try out.syntax(.l_paren);
                const inp_tok = try out.token(.identifier, "items");
                try out.syntax(.r_paren);
                try out.syntax(.pipe);
                _ = try out.token(.identifier, "elem");
                try out.syntax(.pipe);
                const else_tok = try out.token(.identifier, "alt");
                const then_tok = try out.token(.identifier, "body");
                const inp_node = try out.addNode(.identifier, inp_tok, undefined);
                const then_node = try out.addNode(.identifier, then_tok, undefined);
                const else_node = try out.addNode(.identifier, else_tok, undefined);
                const extra = try out.addExtra(&.{
                    @backingInt(inp_node), @backingInt(then_node), @backingInt(else_node),
                });
                const for_node = try out.addNode(.@"for", k_for, .{
                    .@"for" = .{ extra, .{ .inputs = 1, .has_else = true } },
                });
                const decl_node = try out.addNode(.simple_var_decl, k_const, .{
                    .opt_node_and_opt_node = .{ .none, for_node.toOptional() },
                });
                try out.addDeclaration(decl_node);
            }
        }.build,
        // B2: `switch_case_one` with `=>` arrow token at EOF.
        struct {
            fn build(mem: Allocator, ctx: *AstContext) !void {
                const out = ctx.emitter(mem);
                const k_const = try out.token(.keyword_const, null);
                _ = try out.token(.identifier, "val");
                try out.syntax(.equal);
                const k_sw = try out.token(.keyword_switch, null);
                try out.syntax(.l_paren);
                const cond_tok = try out.token(.identifier, "tag");
                try out.syntax(.r_paren);
                try out.syntax(.l_brace);
                const target_tok = try out.token(.number_literal, "1");
                try out.syntax(.r_brace);
                try out.syntax(.keyword_else);
                const arrow_tok = try out.token(.equal_angle_bracket_right, null);
                const cond_node = try out.addNode(.identifier, cond_tok, undefined);
                const target_node = try out.addNode(.number_literal, target_tok, undefined);
                const case_node = try out.addNode(.switch_case_one, arrow_tok, .{
                    .opt_node_and_node = .{ .none, target_node },
                });
                const start = try out.addExtra(&.{@backingInt(case_node)});
                const extra = try out.addExtraStruct(Ast.Node.SubRange{
                    .start = start,
                    .end = @fromBackingInt(@intCast(ctx.extra_data.items.len)),
                });
                const sw_node = try out.addNode(.@"switch", k_sw, .{
                    .node_and_extra = .{ cond_node, extra },
                });
                const decl_node = try out.addNode(.simple_var_decl, k_const, .{
                    .opt_node_and_opt_node = .{ .none, sw_node.toOptional() },
                });
                try out.addDeclaration(decl_node);
            }
        }.build,
        // B2: `builtin_call_two` (`@ptrCast`) and `assign_destructure` (`=`) at EOF.
        struct {
            fn build(mem: Allocator, ctx: *AstContext) !void {
                const out = ctx.emitter(mem);
                const k_const = try out.token(.keyword_const, null);
                _ = try out.token(.identifier, "val");
                try out.syntax(.equal);
                const arg_tok = try out.token(.identifier, "ptr");
                const bi_tok = try out.token(.builtin, "@ptrCast");
                const arg_node = try out.addNode(.identifier, arg_tok, undefined);
                const call_node = try out.addNode(.builtin_call_two, bi_tok, .{
                    .opt_node_and_opt_node = .{ arg_node.toOptional(), .none },
                });
                const decl_node = try out.addNode(.simple_var_decl, k_const, .{
                    .opt_node_and_opt_node = .{ .none, call_node.toOptional() },
                });
                try out.addDeclaration(decl_node);
            }
        }.build,
        struct {
            fn build(mem: Allocator, ctx: *AstContext) !void {
                const out = ctx.emitter(mem);
                const k_const = try out.token(.keyword_const, null);
                _ = try out.token(.identifier, "val");
                try out.syntax(.equal);
                const lhs_tok = try out.token(.identifier, "lhs");
                const rhs_tok = try out.token(.identifier, "rhs");
                const eq_tok = try out.token(.equal, null);
                const lhs_node = try out.addNode(.identifier, lhs_tok, undefined);
                const rhs_node = try out.addNode(.identifier, rhs_tok, undefined);
                const extra = try out.addExtra(&.{ 1, @backingInt(lhs_node) });
                const destr = try out.addNode(.assign_destructure, eq_tok, .{
                    .extra_and_node = .{ extra, rhs_node },
                });
                const decl_node = try out.addNode(.simple_var_decl, k_const, .{
                    .opt_node_and_opt_node = .{ .none, destr.toOptional() },
                });
                try out.addDeclaration(decl_node);
            }
        }.build,
    };

    for (cases) |build_case| {
        var ctx = try AstContext.init(alloc);
        defer ctx.deinit(alloc);
        try build_case(alloc, &ctx);
        try testing.expectError(error.InvalidAstInvariant, Val.validateAstInvariants(&ctx));
    }
}
