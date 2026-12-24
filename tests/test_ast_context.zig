//! Finalized trees retain their storage after the emitting context is released.
//!
//! ## Coverage
//!
//! - Empty and populated files on both legacy `.{}` + `finish` and checked
//!   `init` + `emitChecked` + `finishOwned` paths.
//! - Root and `.eof` validation (`MissingRootNode`, `InvalidRootNode`, `InvalidLifecycle`).
//! - Fail-closed lifecycle poisoning after failed `emitChecked` or `finishOwned`,
//!   plus repeat-finalization and post-finalization rejections.
//! - Missing token spelling checks without buffer mutation.
//! - Isolated `u32` and sentinel overflow bounds (`checkedEnd`, `checkedSourceEnd`).
//! - `ChildNodes` sentinel fill on mid-child failure and sequential child emission.
//! - Centralized error-set exports (`zast.IndexError`, `ContextError`, `ContainerError`,
//!   `FunctionError`, `ControlFlowError`, `IdentifierError`, `LiteralError`,
//!   `ValidationError`, `DescriptorError`, `Error`).
//! - Separate and unified `OwnedAst` cleanup at every injected allocation failure.
//!
//! ## Allocation setup
//!
//! Allocation scenarios set `resize_fail_index = 0` to disable allocator
//! resizing and force owned-slice fallbacks. This makes allocation-failure
//! coverage deterministic without changing `AstContext` allocation behavior.
//!
//! Run `zig build test` from the `zast` directory.

const std = @import("std");
const testing = std.testing;
const zast = @import("zast");
const helpers = @import("helpers.zig");
const AstContext = zast.AstContext;

const answer_declaration: zast.Declaration = .{
    .value = .{ .integer_literal = "42" },
};

// Emits one token and node before failing to test mid-emission context poisoning.
const FailingEmitter = struct {
    pub fn emit(
        _: @This(),
        allocator: std.mem.Allocator,
        context: *AstContext,
        _: []const u8,
        _: zast.Declaration.Visibility,
    ) !void {
        const keyword_token = try context.token(allocator, .keyword_const, null);
        _ = try context.addNode(allocator, .identifier, keyword_token, undefined);
        return error.InjectedFailure;
    }
};

// Verifies a `.failed` or `.finalized` context rejects all mutating/finalizing calls.
fn expectPoisonedOrFinalized(
    allocator: std.mem.Allocator,
    context: *AstContext,
    expected_state: AstContext.LifecycleState,
) !void {
    const token_before = context.tokens.len;
    const extra_before = context.extra_data.items.len;
    const one_stmt_block: zast.Block = .{ .statements = &.{.{ .return_value = null }} };

    try testing.expectEqual(expected_state, context.state);
    try testing.expectError(error.InvalidLifecycle, context.finishOwned(allocator));
    try testing.expectError(error.InvalidLifecycle, context.finish(allocator));
    try testing.expectError(
        error.InvalidLifecycle,
        context.emitChecked(allocator, answer_declaration, "answer", .public),
    );
    try testing.expectError(
        error.InvalidLifecycle,
        context.addNode(allocator, .identifier, 0, undefined),
    );
    try testing.expectError(error.InvalidLifecycle, context.token(allocator, .semicolon, null));
    try testing.expectError(error.InvalidLifecycle, context.addExtra(allocator, &.{1}));
    try testing.expectError(
        error.InvalidLifecycle,
        context.addDeclaration(allocator, @fromBackingInt(1)),
    );
    try testing.expectError(error.InvalidLifecycle, context.emitNode(allocator, one_stmt_block));
    try testing.expectEqual(token_before, context.tokens.len);
    try testing.expectEqual(extra_before, context.extra_data.items.len);
    try testing.expectEqual(expected_state, context.state);
}

// Checks root count, `.eof`, NUL terminator, raw token parity, and formatted output.
fn verifyTreeAndSource(
    allocator: std.mem.Allocator,
    tree: *const std.zig.Ast,
    source: [:0]const u8,
    emit_declaration: bool,
) !void {
    try testing.expectEqual(@as(usize, @intFromBool(emit_declaration)), tree.rootDecls().len);
    try testing.expectEqual(.eof, tree.tokens.items(.tag)[tree.tokens.len - 1]);
    try testing.expectEqual(@as(u8, 0), source[source.len]);

    const expected: [:0]const u8 = if (emit_declaration) "pub const answer = 42;\n" else "";
    if (emit_declaration) {
        try helpers.expectConstructedAst(allocator, tree, expected);
    } else {
        const rendered = try tree.renderAlloc(allocator);
        defer allocator.free(rendered);
        try testing.expectEqualStrings(expected, rendered);
    }
}

// Exercises legacy `finish` or checked `finishOwned` under injected allocation failures.
fn finishAllocationScenario(
    backing_allocator: std.mem.Allocator,
    checked_api: bool,
    emit_declaration: bool,
) !void {
    // Force owned-slice fallbacks so every allocation can fail deterministically.
    var allocator_state = testing.FailingAllocator.init(
        backing_allocator,
        .{ .resize_fail_index = 0 },
    );
    const allocator = allocator_state.allocator();

    if (checked_api) {
        var owned = finished_blk: {
            var context = try AstContext.init(allocator);
            defer context.deinit(allocator);
            if (emit_declaration) {
                try context.emitChecked(allocator, answer_declaration, "answer", .public);
            }
            break :finished_blk try context.finishOwned(allocator);
        };
        defer owned.deinit(allocator);
        try verifyTreeAndSource(allocator, &owned.tree, owned.source, emit_declaration);
    } else {
        var tree = finished_blk: {
            var context: AstContext = .{};
            defer context.deinit(allocator);
            _ = try context.addNode(allocator, .root, 0, undefined);
            if (emit_declaration) {
                try context.emitDecl(allocator, answer_declaration, "answer", .public);
            }
            break :finished_blk try context.finish(allocator);
        };
        const source = tree.source;
        defer allocator.free(source);
        defer tree.deinit(allocator);
        try verifyTreeAndSource(allocator, &tree, source, emit_declaration);
    }
}

test "legacy finish and checked finishOwned handle empty/populated trees and OOM sweeps" {
    for ([_]bool{ false, true }) |checked_api| {
        for ([_]bool{ false, true }) |emit_declaration| {
            try testing.checkAllAllocationFailures(
                testing.allocator,
                finishAllocationScenario,
                .{ checked_api, emit_declaration },
            );
        }
    }
}

test "root, duplicate root, declaration root, and trailing eof guards" {
    const allocator = testing.allocator;

    var empty_context: AstContext = .{};
    defer empty_context.deinit(allocator);
    try testing.expectError(
        error.MissingRootNode,
        empty_context.emitChecked(allocator, answer_declaration, "answer", .public),
    );
    try testing.expectEqual(AstContext.LifecycleState.building, empty_context.state);
    try testing.expectError(error.MissingRootNode, empty_context.finishOwned(allocator));
    try testing.expectError(error.MissingRootNode, empty_context.finish(allocator));

    var non_root_context: AstContext = .{};
    defer non_root_context.deinit(allocator);
    _ = try non_root_context.addNode(allocator, .identifier, 0, undefined);
    try testing.expectError(
        error.InvalidRootNode,
        non_root_context.emitChecked(allocator, answer_declaration, "answer", .public),
    );
    try testing.expectError(error.InvalidRootNode, non_root_context.finishOwned(allocator));

    var ready_context = try AstContext.init(allocator);
    defer ready_context.deinit(allocator);
    try testing.expectError(
        error.InvalidRootNode,
        ready_context.addNode(allocator, .root, 0, undefined),
    );
    try testing.expectError(error.InvalidRootNode, ready_context.addDeclaration(allocator, .root));

    _ = try ready_context.token(allocator, .eof, "");
    try testing.expectError(error.InvalidLifecycle, ready_context.token(allocator, .eof, ""));
    try testing.expectError(
        error.InvalidLifecycle,
        ready_context.emitChecked(allocator, answer_declaration, "answer", .public),
    );
    try testing.expectError(error.InvalidLifecycle, ready_context.finishOwned(allocator));
}

test "repeat finalization and failed emitChecked/finishOwned enforce lifecycle state" {
    const allocator = testing.allocator;

    var finalized_context = try AstContext.init(allocator);
    defer finalized_context.deinit(allocator);
    try finalized_context.emitChecked(allocator, answer_declaration, "answer", .public);
    var owned = try finalized_context.finishOwned(allocator);
    defer owned.deinit(allocator);
    try expectPoisonedOrFinalized(allocator, &finalized_context, .finalized);

    var preflight_failed = try AstContext.init(allocator);
    defer preflight_failed.deinit(allocator);
    const invalid_enum: zast.Container = .{
        .kind = .{ .@"enum" = .{ .backing_type = null, .non_exhaustive = true } },
    };
    try testing.expectError(
        error.MissingBackingType,
        preflight_failed.emitChecked(allocator, invalid_enum, "Status", .public),
    );
    try testing.expectEqual(AstContext.LifecycleState.building, preflight_failed.state);
    try testing.expectEqual(@as(usize, 1), preflight_failed.nodes.len);
    try testing.expectEqual(@as(usize, 0), preflight_failed.tokens.len);
    try testing.expectEqual(@as(usize, 0), preflight_failed.source.items.len);
    try testing.expectEqual(@as(usize, 0), preflight_failed.extra_data.items.len);
    try testing.expectEqual(@as(usize, 0), preflight_failed.declarations.items.len);
    try preflight_failed.emitChecked(allocator, answer_declaration, "answer", .public);
    var recovered = try preflight_failed.finishOwned(allocator);
    defer recovered.deinit(allocator);
    try verifyTreeAndSource(allocator, &recovered.tree, recovered.source, true);

    var partial_failed = try AstContext.init(allocator);
    defer partial_failed.deinit(allocator);
    try testing.expectError(
        error.InjectedFailure,
        partial_failed.emitChecked(allocator, FailingEmitter{}, "broken", .private),
    );
    try testing.expect(partial_failed.nodes.len > 1);
    try expectPoisonedOrFinalized(allocator, &partial_failed, .failed);

    var oom_context = try AstContext.init(allocator);
    defer oom_context.deinit(allocator);
    try oom_context.emitChecked(allocator, answer_declaration, "answer", .public);
    var failing_state = testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    try testing.expectError(error.OutOfMemory, oom_context.finishOwned(failing_state.allocator()));
    try expectPoisonedOrFinalized(allocator, &oom_context, .failed);
}

test "token rejects missing spelling for dynamic tags without mutating buffers" {
    const allocator = testing.allocator;
    var context = try AstContext.init(allocator);
    defer context.deinit(allocator);

    const token_before = context.tokens.len;
    const source_before = context.source.items.len;
    for ([_]std.zig.Token.Tag{ .identifier, .number_literal }) |tag| {
        try testing.expectError(error.MissingTokenSpelling, context.token(allocator, tag, null));
    }
    try testing.expectEqual(token_before, context.tokens.len);
    try testing.expectEqual(source_before, context.source.items.len);
}

test "checkedEnd and checkedSourceEnd enforce u32 and sentinel bounds" {
    const Ast = std.zig.Ast;
    inline for (.{
        .{ Ast.NodeList, AstContext.max_node_count, @backingInt(Ast.Node.OptionalIndex.none) },
        .{ Ast.TokenList, AstContext.max_token_count, @backingInt(Ast.OptionalTokenIndex.none) },
    }) |entry| {
        comptime {
            const List = entry[0];
            const limit: u32 = entry[1];
            const sentinel_limit: u32 = entry[2];
            const elem_bytes = List.capacityInBytes(1);
            std.debug.assert(limit > 0 and limit <= sentinel_limit);
            if (@sizeOf(usize) >= 8) std.debug.assert(limit == sentinel_limit);
            const grown = List.growCapacity(limit);
            _ = std.math.mul(usize, grown, elem_bytes) catch unreachable;
            if (limit < sentinel_limit) {
                const over_grown = List.growCapacity(@as(usize, limit) + 1);
                std.debug.assert(std.math.mul(usize, over_grown, elem_bytes) == error.Overflow);
            }
        }
    }

    for ([_]u32{
        AstContext.max_node_count,
        AstContext.max_token_count,
        AstContext.max_extra_words,
    }) |limit| {
        try testing.expectEqual(limit, try AstContext.checkedEnd(limit - 1, 1, limit));
        try testing.expectError(error.IndexOverflow, AstContext.checkedEnd(limit, 1, limit));
        try testing.expectError(
            error.IndexOverflow,
            AstContext.checkedEnd(std.math.maxInt(usize), 1, limit),
        );
    }

    const max_bytes = AstContext.max_source_bytes;
    const SourceBoundCase = struct {
        current_len: usize,
        lexeme_len: usize,
        tag: std.zig.Token.Tag,
        expected: ?u32,
    };
    for ([_]SourceBoundCase{
        .{ .current_len = max_bytes - 1, .lexeme_len = 0, .tag = .eof, .expected = max_bytes },
        .{ .current_len = max_bytes, .lexeme_len = 0, .tag = .eof, .expected = null },
        .{
            .current_len = max_bytes - 5,
            .lexeme_len = 3,
            .tag = .identifier,
            .expected = max_bytes,
        },
        .{ .current_len = max_bytes - 4, .lexeme_len = 3, .tag = .identifier, .expected = null },
        .{
            .current_len = 1,
            .lexeme_len = std.math.maxInt(usize),
            .tag = .identifier,
            .expected = null,
        },
    }) |case| {
        const result = AstContext.checkedSourceEnd(case.current_len, case.lexeme_len, case.tag);
        if (case.expected) |expected| {
            try testing.expectEqual(expected, try result);
        } else {
            try testing.expectError(error.IndexOverflow, result);
        }
    }
}

test "child slot reservations enforce sentinel fill and sequential emission" {
    const allocator = testing.allocator;
    const empty_slot: u32 = @backingInt(std.zig.Ast.Node.OptionalIndex.none);

    var failed_context = try AstContext.init(allocator);
    defer failed_context.deinit(allocator);
    const FailingType = struct {
        pub fn emitType(
            _: *const @This(),
            _: std.mem.Allocator,
            _: *AstContext,
        ) zast.EmitError!std.zig.Ast.Node.Index {
            return error.MissingFieldType;
        }
    };
    const failing_type: FailingType = .{};
    const callee: zast.Expression = .{ .identifier = "combine" };
    const failed_call: zast.Declaration = .{
        .value = .{ .call = .{
            .callee = &callee,
            .arguments = &.{
                .{ .identifier = "first" },
                zast.Expression.fromType(&failing_type),
                .{ .identifier = "third" },
            },
        } },
    };

    try testing.expectError(
        error.MissingFieldType,
        failed_context.emitChecked(allocator, failed_call, "broken", .private),
    );
    try testing.expectEqual(@as(usize, 3), failed_context.extra_data.items.len);
    try testing.expect(failed_context.extra_data.items[0] != empty_slot);
    try testing.expectEqual(empty_slot, failed_context.extra_data.items[1]);
    try testing.expectEqual(empty_slot, failed_context.extra_data.items[2]);
    try expectPoisonedOrFinalized(allocator, &failed_context, .failed);

    var valid_context = try AstContext.init(allocator);
    defer valid_context.deinit(allocator);
    const three_stmt_fn: zast.FunctionDeclaration = .{
        .parameters = &.{.{ .name = "value", .type_spec = .{ .explicit = .{ .identifier = "u32" } } }},
        .return_type = .{ .identifier = "u32" },
        .body = .{ .statements = &.{
            .{ .declaration = .{
                .name = "first",
                .declaration = .{ .value = .{ .identifier = "value" } },
            } },
            .{ .declaration = .{
                .name = "second",
                .declaration = .{ .value = .{ .identifier = "first" } },
            } },
            .{ .return_value = .{ .identifier = "second" } },
        } },
    };
    try valid_context.emitChecked(allocator, three_stmt_fn, "forward", .public);
    var owned = try valid_context.finishOwned(allocator);
    defer owned.deinit(allocator);

    try helpers.expectConstructedAst(
        allocator,
        &owned.tree,
        \\pub fn forward(value: u32) u32 {
        \\    const first = value;
        \\    const second = first;
        \\    return second;
        \\}
        ,
    );
}

fn ReturnErrorSet(comptime target_fn: anytype) type {
    return @typeInfo(@typeInfo(@TypeOf(target_fn)).@"fn".return_type.?).error_union.error_set;
}

fn expectErrorSetNames(comptime ErrorSet: type, expected_names: []const []const u8) !void {
    const actual_names = @typeInfo(ErrorSet).error_set.error_names.?;
    try testing.expectEqual(expected_names.len, actual_names.len);
    for (expected_names) |expected_name| {
        var match_count: usize = 0;
        for (actual_names) |actual_name| {
            if (std.mem.eql(u8, actual_name, expected_name)) match_count += 1;
        }
        try testing.expectEqual(@as(usize, 1), match_count);
    }
}

test "centralized error sets expose exact domain members and aliases" {
    try comptime testing.expect(zast.AstContext.Error == zast.ContextError);
    try comptime testing.expect(zast.Declaration.Error == zast.DeclarationError);
    try comptime testing.expect(zast.ControlFlow.Error == zast.ControlFlowError);
    try comptime testing.expect(zast.Identifier.Error == zast.IdentifierError);
    try comptime testing.expect(zast.Literal.Error == zast.LiteralError);
    try comptime testing.expect(zast.Validation.Error == zast.ValidationError);
    try comptime testing.expect(ReturnErrorSet(AstContext.checkedEnd) == zast.IndexError);
    try comptime testing.expect(ReturnErrorSet(AstContext.checkedSourceEnd) == zast.IndexError);
    try comptime testing.expect(
        ReturnErrorSet(zast.FunctionDeclaration.validateParameters) == zast.FunctionError,
    );
    try comptime testing.expect(
        ReturnErrorSet(zast.Validation.validateAstInvariants) == zast.ContextError,
    );

    const expected_cases = .{
        .{ zast.IndexError, &.{"IndexOverflow"} },
        .{ zast.ContextError, &.{
            "IndexOverflow",
            "MissingRootNode",
            "InvalidRootNode",
            "InvalidLifecycle",
            "MissingTokenSpelling",
            "InvalidAstInvariant",
        } },
        .{ zast.DeclarationError, &.{
            "InvalidComptimeDeclaration",
            "InvalidDeclaration",
        } },
        .{ zast.FunctionError, &.{
            "MissingParameterName",
            "InvalidFunctionModifier",
            "UnexpectedFunctionBody",
            "ParameterCountMismatch",
        } },
        .{ zast.ContainerError, &.{
            "InvalidComptimeDeclaration",
            "InvalidDeclaration",
            "InvalidFieldQualifier",
            "MissingBackingType",
            "MissingFieldType",
            "NonContiguousFields",
            "UnexpectedBackingType",
            "MissingParameterName",
            "InvalidFunctionModifier",
            "UnexpectedFunctionBody",
            "ParameterCountMismatch",
        } },
        .{ zast.ControlFlowError, &.{
            "EmptyForInputs",
            "CaptureCountMismatch",

            "InvalidBranchStatement",
            "InvalidSwitchProng",
        } },
        .{ zast.IdentifierError, &.{
            "EmptyIdentifier",
            "InvalidIdentifier",
        } },
        .{ zast.LiteralError, &.{"InvalidLiteral"} },
        .{ zast.ValidationError, &.{
            "CycleDetected",
            "DepthLimitExceeded",
            "NodeBudgetExceeded",
            "OpaqueDescriptorUnchecked",
            "UnsupportedPointerQualifier",
            "UnexpectedEnumFieldType",
        } },
        .{ zast.DescriptorError, &.{
            "InvalidComptimeDeclaration",
            "InvalidDeclaration",
            "InvalidFieldQualifier",
            "MissingBackingType",
            "MissingFieldType",
            "NonContiguousFields",
            "UnexpectedBackingType",
            "MissingParameterName",
            "InvalidFunctionModifier",
            "UnexpectedFunctionBody",
            "ParameterCountMismatch",
            "EmptyForInputs",
            "CaptureCountMismatch",
            "InvalidBranchStatement",
            "InvalidSwitchProng",
        } },
        .{ zast.EmitError, &.{
            "OutOfMemory",
            "IndexOverflow",
            "MissingRootNode",
            "InvalidRootNode",
            "InvalidLifecycle",
            "MissingTokenSpelling",
            "InvalidAstInvariant",
            "InvalidComptimeDeclaration",
            "InvalidDeclaration",
            "InvalidFieldQualifier",
            "MissingBackingType",
            "MissingFieldType",
            "NonContiguousFields",
            "UnexpectedBackingType",
            "MissingParameterName",
            "InvalidFunctionModifier",
            "UnexpectedFunctionBody",
            "ParameterCountMismatch",
            "EmptyForInputs",
            "CaptureCountMismatch",
            "InvalidBranchStatement",
            "InvalidSwitchProng",
        } },
        .{ zast.Error, &.{
            "IndexOverflow",
            "MissingRootNode",
            "InvalidRootNode",
            "InvalidLifecycle",
            "MissingTokenSpelling",
            "InvalidAstInvariant",
            "InvalidComptimeDeclaration",
            "InvalidDeclaration",
            "InvalidFieldQualifier",
            "MissingBackingType",
            "MissingFieldType",
            "NonContiguousFields",
            "UnexpectedBackingType",
            "MissingParameterName",
            "InvalidFunctionModifier",
            "UnexpectedFunctionBody",
            "ParameterCountMismatch",
            "EmptyForInputs",
            "CaptureCountMismatch",
            "InvalidBranchStatement",
            "InvalidSwitchProng",
            "EmptyIdentifier",
            "InvalidIdentifier",
            "InvalidLiteral",
            "CycleDetected",
            "DepthLimitExceeded",
            "NodeBudgetExceeded",
            "OpaqueDescriptorUnchecked",
            "UnsupportedPointerQualifier",
            "UnexpectedEnumFieldType",
        } },
    };
    inline for (expected_cases) |error_case| {
        try expectErrorSetNames(error_case[0], error_case[1]);
    }
}

test "AstContext unified facade emits values and pointers with concrete EmitError" {
    const allocator = testing.allocator;

    const CustomRootEmitter = struct {
        value: []const u8,

        pub fn emit(
            self: @This(),
            alloc: std.mem.Allocator,
            context: *AstContext,
            name: []const u8,
            visibility: zast.Declaration.Visibility,
        ) !void {
            const decl: zast.Declaration = .{ .value = .{ .integer_literal = self.value } };
            try context.emitDecl(alloc, decl, name, visibility);
        }
    };

    const decl: zast.Declaration = .{ .value = .{ .integer_literal = "1" } };
    const struct_desc: zast.Container = .{
        .kind = .{ .@"struct" = .{} },
        .members = &.{.{ .field = .{
            .name = "x",
            .type_expression = .{ .identifier = "u32" },
        } }},
    };
    const func_desc: zast.FunctionDeclaration = .{
        .return_type = .{ .identifier = "void" },
        .body = .{ .statements = &.{} },
    };
    const custom_root: CustomRootEmitter = .{ .value = "7" };

    // 1. `emitDecl` with both by-value and `*const` pointer inputs + custom root emitter.
    {
        var context = try AstContext.init(allocator);
        defer context.deinit(allocator);
        try context.emitDecl(allocator, decl, "val_decl", .public);
        try context.emitDecl(allocator, &decl, "ptr_decl", .private);
        try context.emitDecl(allocator, struct_desc, "ValStruct", .public);
        try context.emitDecl(allocator, &struct_desc, "PtrStruct", .private);
        try context.emitDecl(allocator, func_desc, "valFn", .public);
        try context.emitDecl(allocator, &func_desc, "ptrFn", .private);
        try context.emitDecl(allocator, custom_root, "val_custom", .public);
        try context.emitDecl(allocator, &custom_root, "ptr_custom", .private);

        var owned = try context.finishOwned(allocator);
        defer owned.deinit(allocator);
        try helpers.expectConstructedAst(
            allocator,
            &owned.tree,
            \\pub const val_decl = 1;
            \\const ptr_decl = 1;
            \\pub const ValStruct = struct {
            \\    x: u32,
            \\};
            \\const PtrStruct = struct {
            \\    x: u32,
            \\};
            \\pub fn valFn() void {}
            \\fn ptrFn() void {}
            \\pub const val_custom = 7;
            \\const ptr_custom = 7;
            ,
        );
    }

    // 2. `emitMember`, `emitType`, and `emitNode` accept values and pointers without root
    // registration, and return concrete `zast.EmitError!Ast.Node.Index`.
    {
        var context = try AstContext.init(allocator);
        defer context.deinit(allocator);

        const decl_val_res = context.emitMember(allocator, decl, "m_val", .public);
        const decl_ptr_res = context.emitMember(allocator, &decl, "m_ptr", .private);
        const fn_val_res = context.emitMember(allocator, func_desc, "f_val", .public);
        const fn_ptr_res = context.emitMember(allocator, &func_desc, "f_ptr", .private);
        try comptime testing.expect(
            @typeInfo(@TypeOf(decl_val_res)).error_union.error_set == zast.EmitError,
        );
        try comptime testing.expect(
            @typeInfo(@TypeOf(fn_ptr_res)).error_union.error_set == zast.EmitError,
        );
        _ = try decl_val_res;
        _ = try decl_ptr_res;
        _ = try fn_val_res;
        _ = try fn_ptr_res;

        const expr: zast.Expression = .{ .identifier = "u32" };
        const expr_type_res = context.emitType(allocator, expr);
        const struct_type_res = context.emitType(allocator, &struct_desc);
        const fn_type_res = context.emitType(allocator, func_desc);
        try comptime testing.expect(
            @typeInfo(@TypeOf(expr_type_res)).error_union.error_set == zast.EmitError,
        );
        try comptime testing.expect(
            @typeInfo(@TypeOf(struct_type_res)).error_union.error_set == zast.EmitError,
        );
        try comptime testing.expect(
            @typeInfo(@TypeOf(fn_type_res)).error_union.error_set == zast.EmitError,
        );
        _ = try expr_type_res;
        _ = try struct_type_res;
        _ = try fn_type_res;

        const block: zast.Block = .{ .statements = &.{.{ .return_value = null }} };
        const cond: zast.Expression = .{ .identifier = "ok" };
        const if_stmt: zast.ControlFlow.If = .{
            .condition = &cond,
            .then_body = .{ .block = .{ .statements = &.{.{ .return_value = null }} } },
        };
        const field: zast.Field = .{ .name = "a", .type_expression = .{ .identifier = "u8" } };
        const member: zast.Container.Member = .{ .field = field };

        const node_res = context.emitNode(allocator, expr);
        try comptime testing.expect(
            @typeInfo(@TypeOf(node_res)).error_union.error_set == zast.EmitError,
        );
        _ = try node_res;
        _ = try context.emitNode(allocator, &expr);
        _ = try context.emitNode(allocator, block);
        _ = try context.emitNode(allocator, &block);
        _ = try context.emitNode(allocator, if_stmt);
        _ = try context.emitNode(allocator, &if_stmt);
        _ = try context.emitNode(allocator, field);
        _ = try context.emitNode(allocator, &field);
        _ = try context.emitNode(allocator, member);
        _ = try context.emitNode(allocator, &member);

        try testing.expectEqual(@as(usize, 0), context.declarations.items.len);
    }
}
