//! Finalized trees retain their storage after the emitting context is released.
//!
//! ## Coverage
//!
//! - Empty and populated files on both legacy `.{}` + `finish` and checked
//!   `init` + `emitChecked`/`emitRoot` + `finishOwned` paths.
//! - Root and `.eof` validation (`MissingRootNode`, `InvalidRootNode`, `InvalidLifecycle`).
//! - Fail-closed lifecycle poisoning after failed `emitChecked`/`emitRoot` or `finishOwned`,
//!   plus repeat-finalization and post-finalization rejections.
//! - Missing token spelling checks without buffer mutation.
//! - Isolated `u32` and sentinel overflow bounds (`checkedEnd`, `checkedSourceEnd`,
//!   and `Emitter.lineToken` checked sequential addition).
//! - `ChildNodes` sentinel fill on mid-child failure and sequential child emission.
//! - Centralized error-set exports (`zast.IndexError`, `ContextError`, `DescriptorError`,
//!   `IdentifierError`, `LiteralError`, `ValidationError`, `EmitError`, `Error`).
//! - Unified `emitRoot`, `emitChecked`, `emitChild`, `finishOwned`, and `finish` facade.
//! - Separate and unified `OwnedAst` cleanup at every injected allocation failure.
//!
//! ## Allocation setup
//!
//! Allocation scenarios run via `helpers.checkAllocationFailures`, which sets
//! `resize_fail_index = 0` to disable allocator resizing and force owned-slice
//! fallbacks for deterministic allocation-failure coverage.
//!
//! Run `zig build test` from `zast`.

const std = @import("std");
const zast = @import("zast");
const dsl = @import("dsl.zig");
const helpers = @import("helpers.zig");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const Token = std.zig.Token;
const AstContext = zast.AstContext;
const Expr = zast.Expression;
const Vis = zast.Declaration.Visibility;

const answer_decl: zast.Declaration = .{ .value = Expr.int(42) };

// Emits one token and node before failing to test mid-emission context poisoning.
const FailingEmitter = struct {
    pub fn emit(_: @This(), alloc: Allocator, ctx: *AstContext, _: []const u8, _: Vis) !void {
        const out = ctx.emitter(alloc);
        _ = try out.addNode(.identifier, try out.token(.keyword_const, null), undefined);
        return error.InjectedFailure;
    }
};

fn expectPoisonedOrFinalized(
    alloc: Allocator,
    ctx: *AstContext,
    want: AstContext.LifecycleState,
) !void {
    const out = ctx.emitter(alloc);
    const tok_before = ctx.tokens.len;
    const extra_before = ctx.extra_data.items.len;
    const block: zast.Block = .{ .statements = &.{dsl.retStmt(null)} };
    try testing.expectEqual(want, ctx.state);
    inline for (.{
        ctx.finishOwned(alloc),
        ctx.finish(alloc),
        ctx.emitChecked(alloc, answer_decl, "answer", .public),
        ctx.emitRoot(alloc, .@"test", zast.Declaration.Test{}, .{}),
        ctx.emitRoot(alloc, .doc, "doc line", .{}),
        out.addNode(.identifier, 0, undefined),
        out.token(.semicolon, null),
        out.lineToken(.doc_comment, "/// ", "doc"),
        out.addExtra(&.{1}),
        out.addDeclaration(@fromBackingInt(1)),
        ctx.emitChild(alloc, .node, block),
    }) |res| try testing.expectError(error.InvalidLifecycle, res);
    try testing.expectEqual(tok_before, ctx.tokens.len);
    try testing.expectEqual(extra_before, ctx.extra_data.items.len);
    try testing.expectEqual(want, ctx.state);
}

fn verifyTreeAndSource(alloc: Allocator, tree: *const Ast, src: [:0]const u8, decl: bool) !void {
    try testing.expectEqual(@as(usize, @intFromBool(decl)), tree.rootDecls().len);
    try testing.expectEqual(.eof, tree.tokens.items(.tag)[tree.tokens.len - 1]);
    try testing.expectEqual(@as(u8, 0), src[src.len]);
    if (decl) return helpers.expectConstructedAst(alloc, tree, "pub const answer = 42;\n");
    const rendered = try tree.renderAlloc(alloc);
    defer alloc.free(rendered);
    try testing.expectEqualStrings("", rendered);
}

fn finishAllocationScenario(alloc: Allocator, checked: bool, has_decl: bool) !void {
    var owned: AstContext.OwnedAst = finished_blk: {
        var ctx = if (checked) try AstContext.init(alloc) else AstContext{};
        defer ctx.deinit(alloc);
        if (!checked) _ = try ctx.emitter(alloc).addNode(.root, 0, undefined);
        if (has_decl) {
            if (checked)
                try ctx.emitChecked(alloc, answer_decl, "answer", .public)
            else
                try helpers.emitUncheckedDecl(alloc, &ctx, answer_decl, "answer", .public);
        }
        if (checked) break :finished_blk try ctx.finishOwned(alloc);
        const tree = try ctx.finish(alloc);
        break :finished_blk .{ .tree = tree, .source = tree.source };
    };
    defer owned.deinit(alloc);
    try verifyTreeAndSource(alloc, &owned.tree, owned.source, has_decl);
}

test "legacy finish and checked finishOwned handle empty/populated trees and OOM sweeps" {
    for ([_]bool{ false, true }) |checked| for ([_]bool{ false, true }) |has_decl|
        try helpers.checkAllocationFailures(finishAllocationScenario, .{ checked, has_decl });
}

test "root, duplicate root, declaration root, and trailing eof guards" {
    const alloc = testing.allocator;

    var empty_ctx: AstContext = .{};
    defer empty_ctx.deinit(alloc);
    inline for (.{
        empty_ctx.emitChecked(alloc, answer_decl, "answer", .public),
        empty_ctx.finishOwned(alloc),
        empty_ctx.finish(alloc),
    }) |res| try testing.expectError(error.MissingRootNode, res);
    try testing.expectEqual(AstContext.LifecycleState.building, empty_ctx.state);

    var non_root: AstContext = .{};
    defer non_root.deinit(alloc);
    _ = try non_root.emitter(alloc).addNode(.identifier, 0, undefined);
    inline for (.{
        non_root.emitChecked(alloc, answer_decl, "answer", .public),
        non_root.finishOwned(alloc),
    }) |res| try testing.expectError(error.InvalidRootNode, res);

    var ready_ctx = try AstContext.init(alloc);
    defer ready_ctx.deinit(alloc);
    const out = ready_ctx.emitter(alloc);
    try testing.expectError(error.InvalidRootNode, out.addNode(.root, 0, undefined));
    try testing.expectError(error.InvalidRootNode, out.addDeclaration(.root));

    _ = try out.token(.eof, "");
    inline for (.{
        out.token(.eof, ""),
        ready_ctx.emitChecked(alloc, answer_decl, "answer", .public),
        ready_ctx.finishOwned(alloc),
    }) |res| try testing.expectError(error.InvalidLifecycle, res);
}

test "repeat finalization and failed emitChecked/finishOwned enforce lifecycle state" {
    const alloc = testing.allocator;

    var fin_ctx = try AstContext.init(alloc);
    defer fin_ctx.deinit(alloc);
    try fin_ctx.emitChecked(alloc, answer_decl, "answer", .public);
    var owned = try fin_ctx.finishOwned(alloc);
    defer owned.deinit(alloc);
    try expectPoisonedOrFinalized(alloc, &fin_ctx, .finalized);

    var pre_ctx = try AstContext.init(alloc);
    defer pre_ctx.deinit(alloc);
    const bad_enum: zast.Container = .{
        .kind = .{ .@"enum" = .{ .backing_type = null, .non_exhaustive = true } },
    };
    const bad_res = pre_ctx.emitChecked(alloc, bad_enum, "Status", .public);
    try testing.expectError(error.MissingBackingType, bad_res);
    try testing.expectEqual(AstContext.LifecycleState.building, pre_ctx.state);
    try helpers.expectUntouchedContext(&pre_ctx);
    try pre_ctx.emitChecked(alloc, answer_decl, "answer", .public);
    var recovered = try pre_ctx.finishOwned(alloc);
    defer recovered.deinit(alloc);
    try verifyTreeAndSource(alloc, &recovered.tree, recovered.source, true);

    var part_ctx = try AstContext.init(alloc);
    defer part_ctx.deinit(alloc);
    const fail_res = part_ctx.emitChecked(alloc, FailingEmitter{}, "broken", .private);
    try testing.expectError(error.InjectedFailure, fail_res);
    try testing.expect(part_ctx.nodes.len > 1);
    try expectPoisonedOrFinalized(alloc, &part_ctx, .failed);

    var oom_ctx = try AstContext.init(alloc);
    defer oom_ctx.deinit(alloc);
    try oom_ctx.emitChecked(alloc, answer_decl, "answer", .public);
    var zero = helpers.ZeroAlloc.init(alloc);
    try testing.expectError(error.OutOfMemory, oom_ctx.finishOwned(zero.allocator()));
    try expectPoisonedOrFinalized(alloc, &oom_ctx, .failed);
}

test "token rejects missing spelling for dynamic tags without mutating buffers" {
    const alloc = testing.allocator;
    var ctx = try AstContext.init(alloc);
    defer ctx.deinit(alloc);
    for ([_]Token.Tag{ .identifier, .number_literal }) |tag|
        try testing.expectError(error.MissingTokenSpelling, ctx.emitter(alloc).token(tag, null));
    try helpers.expectUntouchedContext(&ctx);
}

test "checkedEnd, checkedSourceEnd, and lineToken enforce u32 and sentinel bounds" {
    const alloc = testing.allocator;
    inline for (.{
        .{ Ast.NodeList, AstContext.max_node_count, @backingInt(Ast.Node.OptionalIndex.none) },
        .{ Ast.TokenList, AstContext.max_token_count, @backingInt(Ast.OptionalTokenIndex.none) },
    }) |entry| comptime {
        const List, const limit: u32, const sent: u32 = entry;
        const elem_bytes = List.capacityInBytes(1);
        std.debug.assert(limit > 0 and limit <= sent);
        if (@sizeOf(usize) >= 8) std.debug.assert(limit == sent);
        _ = std.math.mul(usize, List.growCapacity(limit), elem_bytes) catch unreachable;
        if (limit < sent) {
            const over = List.growCapacity(@as(usize, limit) + 1);
            std.debug.assert(std.math.mul(usize, over, elem_bytes) == error.Overflow);
        }
    };

    for ([_]u32{
        AstContext.max_node_count, AstContext.max_token_count, AstContext.max_extra_words,
    }) |limit| {
        try testing.expectEqual(limit, try AstContext.checkedEnd(limit - 1, 1, limit));
        try testing.expectError(error.IndexOverflow, AstContext.checkedEnd(limit, 1, limit));
        const max_res = AstContext.checkedEnd(std.math.maxInt(usize), 1, limit);
        try testing.expectError(error.IndexOverflow, max_res);
    }

    const max_bytes = AstContext.max_source_bytes;
    for ([_]struct { usize, usize, Token.Tag, ?u32 }{
        .{ max_bytes - 1, 0, .eof, max_bytes },
        .{ max_bytes, 0, .eof, null },
        .{ max_bytes - 5, 3, .identifier, max_bytes },
        .{ max_bytes - 4, 3, .identifier, null },
        .{ 1, std.math.maxInt(usize), .identifier, null },
    }) |case| {
        const res = AstContext.checkedSourceEnd(case[0], case[1], case[2]);
        if (case[3]) |want|
            try testing.expectEqual(want, try res)
        else
            try testing.expectError(error.IndexOverflow, res);
    }

    // BUG-4 regression: Emitter.lineToken checks lead_nl + prefix.len and body.len sequentially.
    var ctx = try AstContext.init(alloc);
    defer ctx.deinit(alloc);
    const out = ctx.emitter(alloc);
    try testing.expectEqual(@as(?Token.Tag, null), out.lastTokenTag());
    _ = try out.token(.keyword_const, null);
    try testing.expectEqual(@as(?Token.Tag, .keyword_const), out.lastTokenTag());
    const tok_before = ctx.tokens.len;
    const src_before = ctx.source.items.len;

    const anchor: u8 = 0;
    const anchor_ptr: [*]const u8 = @ptrCast(&anchor);
    const huge_usize = anchor_ptr[0..std.math.maxInt(usize)];
    const huge_u32 = anchor_ptr[0..max_bytes];
    for ([_][2][]const u8{
        .{ huge_usize, "body" }, .{ huge_u32, "body" },
        .{ "/// ", huge_usize }, .{ "/// ", huge_u32 },
    }) |pair|
        try testing.expectError(error.IndexOverflow, out.lineToken(.doc_comment, pair[0], pair[1]));
    try testing.expectEqual(tok_before, ctx.tokens.len);
    try testing.expectEqual(src_before, ctx.source.items.len);

    _ = try out.lineToken(.doc_comment, "/// ", "first");
    try testing.expectEqual(@as(?Token.Tag, .doc_comment), out.lastTokenTag());
    _ = try out.lineToken(.doc_comment, "/// ", "second");
    try testing.expectEqualStrings("const \n/// first\n/// second\n", ctx.source.items);
}

test "child slot reservations enforce sentinel fill and sequential emission" {
    const alloc = testing.allocator;
    const empty_slot: u32 = @backingInt(Ast.Node.OptionalIndex.none);

    var failed_ctx = try AstContext.init(alloc);
    defer failed_ctx.deinit(alloc);
    const FailingType = struct {
        pub fn emitType(_: *const @This(), _: Allocator, _: *AstContext) !Ast.Node.Index {
            return error.MissingFieldType;
        }
    };
    const failing_type: FailingType = .{};
    const failed_call: zast.Declaration = .{ .value = .{ .call = .{
        .callee = Expr.identPtr("combine"),
        .arguments = &.{ Expr.ident("first"), Expr.fromType(&failing_type), Expr.ident("third") },
    } } };
    const call_res = failed_ctx.emitChecked(alloc, failed_call, "broken", .private);
    try testing.expectError(error.MissingFieldType, call_res);
    try testing.expectEqual(@as(usize, 3), failed_ctx.extra_data.items.len);
    try testing.expect(failed_ctx.extra_data.items[0] != empty_slot);
    try testing.expectEqual(empty_slot, failed_ctx.extra_data.items[1]);
    try testing.expectEqual(empty_slot, failed_ctx.extra_data.items[2]);
    try expectPoisonedOrFinalized(alloc, &failed_ctx, .failed);

    const three_stmt_fn: zast.FunctionDeclaration = .{
        .parameters = &.{dsl.param("value", dsl.u32_ty)},
        .return_type = dsl.u32_ty,
        .body = .{ .statements = &.{
            dsl.constDecl("first", null, Expr.ident("value")),
            dsl.constDecl("second", null, Expr.ident("first")),
            dsl.retStmt(Expr.ident("second")),
        } },
    };
    try helpers.expectRenderedNamed(three_stmt_fn, "forward", .public,
        \\pub fn forward(value: u32) u32 {
        \\    const first = value;
        \\    const second = first;
        \\    return second;
        \\}
    );
}

fn ReturnErrorSet(comptime target_fn: anytype) type {
    return @typeInfo(@typeInfo(@TypeOf(target_fn)).@"fn".return_type.?).error_union.error_set;
}

fn expectErrorSetNames(comptime ErrorSet: type, expected_names: []const []const u8) !void {
    const actual_names = @typeInfo(ErrorSet).error_set.error_names.?;
    try testing.expectEqual(expected_names.len, actual_names.len);
    for (expected_names) |want| {
        var count: usize = 0;
        for (actual_names) |got| count += @intFromBool(std.mem.eql(u8, got, want));
        try testing.expectEqual(@as(usize, 1), count);
    }
}

test "centralized error sets expose exact domain members and aliases" {
    inline for (.{
        .{ zast.AstContext.Error, zast.ContextError },
        .{ zast.Declaration.Error, zast.DescriptorError },
        .{ zast.FunctionDeclaration.Error, zast.DescriptorError },
        .{ zast.Container.Error, zast.DescriptorError },
        .{ zast.ControlFlow.Error, zast.DescriptorError },
        .{ zast.Identifier.Error, zast.IdentifierError },
        .{ zast.Literal.Error, zast.LiteralError },
        .{ zast.Validation.Error, zast.ValidationError },
        .{ zast.Diagnostics, zast.Validation.Diagnostics },
        .{ ReturnErrorSet(AstContext.checkedEnd), zast.IndexError },
        .{ ReturnErrorSet(AstContext.checkedSourceEnd), zast.IndexError },
        .{ ReturnErrorSet(zast.Validation.validateAstInvariants), zast.ContextError },
    }) |pair| try comptime testing.expect(pair[0] == pair[1]);

    const ctx_names = .{
        "IndexOverflow",    "MissingRootNode",      "InvalidRootNode",
        "InvalidLifecycle", "MissingTokenSpelling", "InvalidAstInvariant",
    };
    const desc_names = .{
        "InvalidComptimeDeclaration", "InvalidDeclaration",     "InvalidFieldQualifier",
        "MissingBackingType",         "MissingFieldType",       "NonContiguousFields",
        "UnexpectedBackingType",      "MissingParameterName",   "InvalidFunctionModifier",
        "UnexpectedFunctionBody",     "ParameterCountMismatch", "EmptyForInputs",
        "CaptureCountMismatch",       "InvalidBranchStatement", "InvalidSwitchProng",
        "EmptyOperandList",
    };
    const id_names = .{ "EmptyIdentifier", "InvalidIdentifier" };
    const lit_names = .{"InvalidLiteral"};
    const val_names = .{
        "CycleDetected",             "DepthLimitExceeded",
        "NodeBudgetExceeded",        "ByteBudgetExceeded",
        "OpaqueDescriptorUnchecked", "UnsupportedPointerQualifier",
        "UnexpectedEnumFieldType",
    };
    const all_names = ctx_names ++ desc_names ++ id_names ++ lit_names ++ val_names;
    inline for (.{
        .{ zast.IndexError, &.{"IndexOverflow"} },
        .{ zast.ContextError, &ctx_names },
        .{ zast.DescriptorError, &desc_names },
        .{ zast.IdentifierError, &id_names },
        .{ zast.LiteralError, &lit_names },
        .{ zast.ValidationError, &val_names },
        .{ zast.EmitError, &(.{"OutOfMemory"} ++ ctx_names ++ desc_names) },
        .{ zast.Error, &all_names },
    }) |case| try expectErrorSetNames(case[0], case[1]);
}

fn expectEmitChildConcrete(
    alloc: Allocator,
    ctx: *AstContext,
    comptime kind: anytype,
    items: anytype,
) !void {
    inline for (items) |item| {
        const res = ctx.emitChild(alloc, kind, item);
        const Err = @typeInfo(@TypeOf(res)).error_union.error_set;
        try comptime testing.expect(Err == zast.EmitError);
        _ = try res;
    }
}

test "AstContext emitRoot, emitChild, and finish emit values and pointers with concrete EmitError" {
    const alloc = testing.allocator;

    const CustomRoot = struct {
        value: []const u8,
        pub fn emit(
            self: @This(),
            mem: Allocator,
            ctx: *AstContext,
            name: []const u8,
            vis: Vis,
        ) !void {
            const item: zast.Declaration = .{ .value = .{ .integer_literal = self.value } };
            try helpers.emitUncheckedDecl(mem, ctx, item, name, vis);
        }
    };

    const decl: zast.Declaration = .{ .value = dsl.one };
    const struct_desc: zast.Container = .{
        .kind = .{ .@"struct" = .{} },
        .members = &.{dsl.fieldMem("value", dsl.u32_ty, null)},
    };
    const func_desc: zast.FunctionDeclaration = .{ .return_type = dsl.void_ty };
    const custom_root: CustomRoot = .{ .value = "7" };
    const sample_test: zast.Declaration.Test = .{ .name = .{ .string = "\"smoke\"" } };

    // 1. `emitRoot` (.doc, .decl unchecked & checked, .@"test") + legacy `finish`.
    {
        var ctx = try AstContext.init(alloc);
        defer ctx.deinit(alloc);
        try ctx.emitRoot(alloc, .doc, "Module overview.", .{});
        try helpers.emitUncheckedDecl(alloc, &ctx, decl, "val_decl", .public);
        try helpers.emitUncheckedDecl(alloc, &ctx, &decl, "ptr_decl", .private);
        inline for (.{
            .{ struct_desc, "ValStruct", Vis.public },
            .{ &struct_desc, "PtrStruct", Vis.private },
            .{ func_desc, "valFn", Vis.public },
            .{ &func_desc, "ptrFn", Vis.private },
            .{ custom_root, "val_custom", Vis.public },
            .{ &custom_root, "ptr_custom", Vis.private },
        }) |entry| try ctx.emitChecked(alloc, entry[0], entry[1], entry[2]);
        try ctx.emitRoot(alloc, .@"test", sample_test, .{});
        try ctx.emitRoot(alloc, .@"test", &sample_test, .{ .validation = null });

        var tree = try ctx.finish(alloc);
        const src = tree.source;
        defer alloc.free(src);
        defer tree.deinit(alloc);
        try helpers.expectConstructedAst(
            alloc,
            &tree,
            \\//! Module overview.
            \\pub const val_decl = 1;
            \\const ptr_decl = 1;
            \\pub const ValStruct = struct {
            \\    value: u32,
            \\};
            \\const PtrStruct = struct {
            \\    value: u32,
            \\};
            \\pub fn valFn() void {}
            \\fn ptrFn() void {}
            \\pub const val_custom = 7;
            \\const ptr_custom = 7;
            \\test "smoke" {}
            \\test "smoke" {}
            ,
        );
    }

    // 2. Checked `emitRoot(.doc, ...)` records path `"doc_comment"` and leaves context untouched.
    try helpers.expectDocRejected(
        "bad\tline",
        error.InvalidLiteral,
        .invalid_literal,
        "doc_comment",
    );

    // 3. `emitChild` (.member, .type_expr, .node) accepts values and pointers without root
    // registration, returning concrete `zast.EmitError!Ast.Node.Index`.
    {
        var ctx = try AstContext.init(alloc);
        defer ctx.deinit(alloc);
        try expectEmitChildConcrete(alloc, &ctx, .member, .{
            .{ .descriptor = decl, .name = "m_val", .visibility = Vis.public },
            .{ .descriptor = &decl, .name = "m_ptr", .visibility = Vis.private },
            .{ .descriptor = func_desc, .name = "f_val", .visibility = Vis.public },
            .{ .descriptor = &func_desc, .name = "f_ptr", .visibility = Vis.private },
        });
        const type_items = .{ dsl.u32_ty, &struct_desc, func_desc };
        try expectEmitChildConcrete(alloc, &ctx, .type_expr, type_items);
        const block: zast.Block = .{ .statements = &.{dsl.retStmt(null)} };
        const if_stmt: zast.ControlFlow.If = .{
            .condition = Expr.identPtr("ready"),
            .then_body = dsl.blockBody(&.{dsl.retStmt(null)}),
        };
        const fld: zast.Field = .{ .name = "item", .type_expression = dsl.u8_ty };
        const mem: zast.Container.Member = .{ .field = fld };
        try expectEmitChildConcrete(alloc, &ctx, .node, .{
            dsl.u32_ty,        &dsl.u32_ty, block, &block, if_stmt,     &if_stmt,
            fld,               &fld,        mem,   &mem,   sample_test, &sample_test,
            dsl.retStmt(null),
        });
        try testing.expectEqual(@as(usize, 0), ctx.declarations.items.len);
    }
}

fn commentAndRenderScenario(alloc: Allocator) !void {
    var ctx = try AstContext.init(alloc);
    defer ctx.deinit(alloc);
    try ctx.emitComment(alloc, "Header line 1\n\n/ stays plain");
    try ctx.emitRoot(alloc, .doc, "File doc.", .{});
    try ctx.emitChecked(alloc, zast.Declaration{ .value = dsl.one }, "first", .public);
    try ctx.emitComment(alloc, "! also plain");
    try ctx.emitChecked(alloc, zast.Declaration{ .value = dsl.two }, "second", .public);
    try ctx.emitComment(alloc, "Trailing note.");
    const rendered = try ctx.finishRenderAlloc(alloc);
    defer alloc.free(rendered);
    try testing.expectEqualStrings(
        \\// Header line 1
        \\//
        \\// / stays plain
        \\//! File doc.
        \\pub const first = 1;
        \\// ! also plain
        \\pub const second = 2;
        \\// Trailing note.
        \\
    , rendered);
}

test "AstContext emitComment and finishRenderAlloc validate inputs, lifecycle, and OOM" {
    const alloc = testing.allocator;
    try commentAndRenderScenario(alloc);
    try helpers.checkAllocationFailures(commentAndRenderScenario, .{});

    var ctx = try AstContext.init(alloc);
    defer ctx.deinit(alloc);
    for ([_][]const u8{ "bad\rline", "bad\tline", "bad\x00line", "bad\x7fline" }) |invalid| {
        try testing.expectError(error.InvalidLiteral, ctx.emitComment(alloc, invalid));
        try helpers.expectUntouchedContext(&ctx);
    }
    const rendered = try ctx.finishRenderAlloc(alloc);
    defer alloc.free(rendered);
    try testing.expectEqualStrings("", rendered);
    try testing.expectEqual(AstContext.LifecycleState.finalized, ctx.state);
    try testing.expectError(error.InvalidLifecycle, ctx.emitComment(alloc, "after finish"));
    try testing.expectError(error.InvalidLifecycle, ctx.finishRenderAlloc(alloc));
}

fn ownedAstRenderScenario(alloc: Allocator) !void {
    var ctx = try AstContext.init(alloc);
    defer ctx.deinit(alloc);
    try ctx.emitRoot(alloc, .doc, "Streaming render test.", .{});
    try ctx.emitChecked(alloc, answer_decl, "answer", .public);
    var owned = try ctx.finishOwned(alloc);
    defer owned.deinit(alloc);

    const expected = try owned.renderAlloc(alloc);
    defer alloc.free(expected);

    var streamed: std.Io.Writer.Allocating = .init(alloc);
    defer streamed.deinit();
    owned.render(alloc, &streamed.writer) catch |err|
        return if (err == error.WriteFailed) error.OutOfMemory else err;
    try testing.expectEqualStrings(expected, streamed.written());

    var fixed_buf: [128]u8 = undefined;
    var fixed = std.Io.Writer.fixed(&fixed_buf);
    try owned.render(alloc, &fixed);
    try testing.expectEqualStrings(expected, fixed.buffered());

    var tiny_buf: [4]u8 = undefined;
    var tiny = std.Io.Writer.fixed(&tiny_buf);
    try testing.expectError(error.WriteFailed, owned.render(alloc, &tiny));
}

test "OwnedAst.render streams identical source to writers and survives OOM" {
    try ownedAstRenderScenario(testing.allocator);
    try helpers.checkAllocationFailures(ownedAstRenderScenario, .{});
}

test "checked emitRoot(.doc) rejects late container docs while allowing multiple leading docs" {
    const alloc = testing.allocator;

    // Leading comments + multiple leading .doc headers succeed.
    {
        var ctx = try AstContext.init(alloc);
        defer ctx.deinit(alloc);
        try ctx.emitComment(alloc, "Generated.");
        try ctx.emitRoot(alloc, .doc, "First doc line.", .{});
        try ctx.emitRoot(alloc, .doc, "Second doc line.", .{});
        try ctx.emitChecked(alloc, answer_decl, "answer", .public);
        const rendered = try ctx.finishRenderAlloc(alloc);
        defer alloc.free(rendered);
        try testing.expectEqualStrings(
            \\// Generated.
            \\//! First doc line.
            \\//! Second doc line.
            \\pub const answer = 42;
            \\
        , rendered);
    }

    // Late checked .doc after a declaration or non-doc token fails without poisoning state.
    for ([_]bool{ true, false }) |emit_decl| {
        var ctx = try AstContext.init(alloc);
        defer ctx.deinit(alloc);
        if (emit_decl) {
            try ctx.emitChecked(alloc, answer_decl, "answer", .public);
        } else {
            _ = try ctx.emitChild(alloc, .node, dsl.one);
        }
        const tok_before = ctx.tokens.len;
        const src_before = ctx.source.items.len;
        var diag: ?zast.Validation.Diagnostic = null;
        defer if (diag) |*item| item.deinit(alloc);
        try testing.expectError(
            error.InvalidLifecycle,
            ctx.emitRoot(alloc, .doc, "Late doc.", .{ .diagnostic = &diag }),
        );
        try testing.expectEqual(AstContext.LifecycleState.building, ctx.state);
        try testing.expectEqual(tok_before, ctx.tokens.len);
        try testing.expectEqual(src_before, ctx.source.items.len);
        try testing.expectEqual(zast.Diagnostics.Code.invalid_lifecycle, diag.?.code);
        try testing.expectEqualStrings("doc_comment", diag.?.path);
    }

    // Checked `.doc` also honors `Validation.Options.max_emitted_bytes`.
    {
        var ctx = try AstContext.init(alloc);
        defer ctx.deinit(alloc);
        var diag: ?zast.Validation.Diagnostic = null;
        defer if (diag) |*item| item.deinit(alloc);
        try testing.expectError(
            error.ByteBudgetExceeded,
            ctx.emitRoot(alloc, .doc, "01234567890123456789", .{
                .validation = .{ .max_emitted_bytes = 8 },
                .diagnostic = &diag,
            }),
        );
        try testing.expectEqual(AstContext.LifecycleState.building, ctx.state);
        try testing.expectEqual(zast.Diagnostics.Code.byte_budget_exceeded, diag.?.code);
        try testing.expectEqualStrings("doc_comment", diag.?.path);
    }
}
