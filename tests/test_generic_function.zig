//! Generic function signature tests (`anytype`, `comptime anytype`, sparse AST layouts).
//!
//! ## Coverage
//!
//! - Exact Zig `0.17.0` `.fn_proto_simple` vs `.fn_proto_multi` tag selection driven by
//!   typed parameter count rather than total parameter count (omitting `anytype` nodes).
//! - `Ast.fullFnProto().iterate()` verification of `name_token`, `comptime_noalias`,
//!   `anytype_ellipsis3`, and `type_expr` across named defs, struct methods, and `emitType`.
//! - Nested function-type parameters keeping outer `extra_data` ranges contiguous.
//! - Pre-write `FunctionError` (`MissingParameterName`) checks across `emit`,
//!   `emitNode`, `AstContext.emitChecked`, and struct methods, plus
//!   mid-emission `ParameterCountMismatch` guards against aliased mutation.
//! - Compiled runtime assertions against generic `generated_smoke` functions.
//! - Deterministic allocation-failure cleanup (`resize_fail_index = 0`).

const std = @import("std");
const testing = std.testing;
const Ast = std.zig.Ast;
const Token = std.zig.Token;
const zast = @import("zast");
const generated_smoke = @import("generated_smoke");
const helpers = @import("helpers.zig");
const AstContext = zast.AstContext;
const Declaration = zast.Declaration;
const Expression = zast.Expression;
const FunctionDeclaration = zast.FunctionDeclaration;
const Parameter = FunctionDeclaration.Parameter;
const Container = zast.Container;

const ProtoCase = struct {
    params: []const Parameter,
    return_type: Expression = .{ .identifier = "void" },
    tag: Ast.Node.Tag,
    typed_len: usize,
    source: [:0]const u8,
};

fn expectProtoParams(
    tree: *const Ast,
    proto_node: Ast.Node.Index,
    expected_tag: Ast.Node.Tag,
    expected_typed_len: usize,
    expected_params: []const Parameter,
) !void {
    try testing.expectEqual(expected_tag, tree.nodeTag(proto_node));
    var buffer: [1]Ast.Node.Index = undefined;
    const full = tree.fullFnProto(&buffer, proto_node).?;
    try testing.expectEqual(expected_typed_len, full.ast.params.len);

    var iter = full.iterate(tree);
    for (expected_params) |expected| {
        const param = iter.next() orelse return error.TestUnexpectedResult;
        if (expected.name) |expected_name| {
            try testing.expectEqualStrings(expected_name, tree.tokenSlice(param.name_token.?));
        } else {
            try testing.expectEqual(@as(?Ast.TokenIndex, null), param.name_token);
        }
        if (expected.qualifier == .@"comptime") {
            try testing.expectEqual(
                Token.Tag.keyword_comptime,
                tree.tokenTag(param.comptime_noalias.?),
            );
        } else {
            try testing.expectEqual(@as(?Ast.TokenIndex, null), param.comptime_noalias);
        }
        if (expected.type_spec == .@"anytype") {
            try testing.expectEqual(
                Token.Tag.keyword_anytype,
                tree.tokenTag(param.anytype_ellipsis3.?),
            );
            try testing.expectEqual(@as(?Ast.Node.Index, null), param.type_expr);
        } else {
            try testing.expectEqual(@as(?Ast.TokenIndex, null), param.anytype_ellipsis3);
            try testing.expect(param.type_expr != null);
        }
    }
    try testing.expectEqual(@as(?Ast.full.FnProto.Param, null), iter.next());
}

fn emitOwned(
    allocator: std.mem.Allocator,
    description: anytype,
    name: []const u8,
) !AstContext.OwnedAst {
    var context = try AstContext.init(allocator);
    defer context.deinit(allocator);
    try context.emitChecked(allocator, description, name, .public);
    return context.finishOwned(allocator);
}

fn expectUntouchedContext(context: *const AstContext) !void {
    try testing.expectEqual(@as(usize, 1), context.nodes.len);
    try testing.expectEqual(@as(usize, 0), context.tokens.len);
    try testing.expectEqual(@as(usize, 0), context.source.items.len);
    try testing.expectEqual(@as(usize, 0), context.extra_data.items.len);
    try testing.expectEqual(@as(usize, 0), context.declarations.items.len);
}

const type_expr: Expression = .{ .identifier = "type" };
const u32_expr: Expression = .{ .identifier = "u32" };
const bool_expr: Expression = .{ .identifier = "bool" };
const elem_expr: Expression = .{ .identifier = "Elem" };
const nine_expr: Expression = .{ .integer_literal = "9" };
const elem_array: Expression = .{
    .array_type = .{ .length = &nine_expr, .child_type = &elem_expr },
};
const elem_array_ptr: Expression = .{
    .pointer_type = .{ .child_type = &elem_array, .is_const = true },
};
const elem_slice: Expression = .{
    .pointer_type = .{ .kind = .{ .slice = null }, .child_type = &elem_expr },
};

test "anytype parameters emit sparse fn_proto layouts matching Zig 0.17.0 parser" {
    const allocator = testing.allocator;

    const cases = [_]ProtoCase{
        .{
            .params = &.{.{ .name = "value", .type_spec = .@"anytype" }},
            .tag = .fn_proto_simple,
            .typed_len = 0,
            .source = "pub fn run(value: anytype) void {}",
        },
        .{
            .params = &.{
                .{ .name = "first", .type_spec = .@"anytype" },
                .{ .name = "second", .type_spec = .@"anytype" },
            },
            .tag = .fn_proto_simple,
            .typed_len = 0,
            .source = "pub fn run(first: anytype, second: anytype) void {}",
        },
        .{
            .params = &.{.{ .name = "value", .qualifier = .@"comptime", .type_spec = .@"anytype" }},
            .tag = .fn_proto_simple,
            .typed_len = 0,
            .source = "pub fn run(comptime value: anytype) void {}",
        },
        .{
            .params = &.{
                .{ .name = "Elem", .qualifier = .@"comptime", .type_spec = .{ .explicit = type_expr } },
                .{ .name = "trace", .type_spec = .@"anytype" },
                .{ .name = "out", .type_spec = .@"anytype" },
            },
            .return_type = elem_expr,
            .tag = .fn_proto_simple,
            .typed_len = 1,
            .source = "pub fn run(comptime Elem: type, trace: anytype, out: anytype) Elem {}",
        },
        .{
            .params = &.{
                .{ .name = "first", .type_spec = .@"anytype" },
                .{ .name = "count", .type_spec = .{ .explicit = u32_expr } },
                .{ .name = "third", .type_spec = .@"anytype" },
                .{ .name = "flag", .type_spec = .{ .explicit = bool_expr } },
            },
            .tag = .fn_proto_multi,
            .typed_len = 2,
            .source = "pub fn run(first: anytype, count: u32, third: anytype, flag: bool) void {}",
        },
        .{
            .params = &.{
                .{ .name = "Elem", .qualifier = .@"comptime", .type_spec = .{ .explicit = type_expr } },
                .{ .name = "items", .type_spec = .{ .explicit = elem_array_ptr } },
                .{ .name = "collector", .type_spec = .@"anytype" },
                .{ .name = "out", .type_spec = .{ .explicit = elem_slice } },
            },
            .return_type = elem_expr,
            .tag = .fn_proto_multi,
            .typed_len = 3,
            .source = "pub fn run(comptime Elem: type, items: *const [9]Elem, " ++
                "collector: anytype, out: []Elem) Elem {}",
        },
    };

    for (cases) |case| {
        var owned = try emitOwned(allocator, FunctionDeclaration{
            .parameters = case.params,
            .return_type = case.return_type,
        }, "run");
        defer owned.deinit(allocator);
        const proto_node = owned.tree.nodeData(owned.tree.rootDecls()[0]).node_and_node[0];
        try expectProtoParams(&owned.tree, proto_node, case.tag, case.typed_len, case.params);
        try helpers.expectConstructedAst(allocator, &owned.tree, case.source);
    }
}

test "emitType and nested prototypes preserve sparse anytype layouts and contiguous ranges" {
    const allocator = testing.allocator;

    const cases = [_]ProtoCase{
        .{
            .params = &.{.{ .type_spec = .@"anytype" }},
            .tag = .fn_proto_simple,
            .typed_len = 0,
            .source = "pub const Proto = fn (anytype) void;",
        },
        .{
            .params = &.{.{ .qualifier = .@"comptime", .type_spec = .@"anytype" }},
            .tag = .fn_proto_simple,
            .typed_len = 0,
            .source = "pub const Proto = fn (comptime anytype) void;",
        },
        .{
            .params = &.{ .{ .type_spec = .@"anytype" }, .{ .type_spec = .{ .explicit = u32_expr } } },
            .tag = .fn_proto_simple,
            .typed_len = 1,
            .source = "pub const Proto = fn (anytype, u32) void;",
        },
        .{
            .params = &.{
                .{ .name = "first", .type_spec = .@"anytype" },
                .{ .type_spec = .{ .explicit = u32_expr } },
                .{ .name = "second", .qualifier = .@"comptime", .type_spec = .@"anytype" },
                .{ .type_spec = .{ .explicit = bool_expr } },
            },
            .tag = .fn_proto_multi,
            .typed_len = 2,
            .source = "pub const Proto = fn (" ++
                "first: anytype, u32, comptime second: anytype, bool) void;",
        },
    };

    for (cases) |case| {
        const signature: FunctionDeclaration = .{ .parameters = case.params };
        var owned = try emitOwned(
            allocator,
            Declaration{ .value = Expression.fromType(&signature) },
            "Proto",
        );
        defer owned.deinit(allocator);
        const decl = owned.tree.rootDecls()[0];
        const proto_node = owned.tree.fullVarDecl(decl).?.ast.init_node.unwrap().?;
        try expectProtoParams(&owned.tree, proto_node, case.tag, case.typed_len, case.params);
        try helpers.expectConstructedAst(allocator, &owned.tree, case.source);
    }

    // Nested multi-parameter function type inside a multi-parameter function with anytype.
    const inner_sig: FunctionDeclaration = .{
        .parameters = &.{
            .{ .type_spec = .{ .explicit = u32_expr } },
            .{ .type_spec = .{ .explicit = bool_expr } },
        },
    };
    const nested_params = [_]Parameter{
        .{ .name = "callback", .type_spec = .{ .explicit = Expression.fromType(&inner_sig) } },
        .{ .name = "ctx", .type_spec = .@"anytype" },
        .{ .name = "out", .type_spec = .{ .explicit = elem_slice } },
    };
    var nested = try emitOwned(
        allocator,
        FunctionDeclaration{ .parameters = &nested_params },
        "run",
    );
    defer nested.deinit(allocator);
    const proto_node = nested.tree.nodeData(nested.tree.rootDecls()[0]).node_and_node[0];
    try expectProtoParams(&nested.tree, proto_node, .fn_proto_multi, 2, &nested_params);
    try helpers.expectConstructedAst(
        allocator,
        &nested.tree,
        "pub fn run(callback: fn (u32, bool) void, ctx: anytype, out: []Elem) void {}",
    );
}

test "struct methods compose anytype parameters with explicit self receivers" {
    const allocator = testing.allocator;
    const runner_type: Expression = .{ .identifier = "Runner" };
    const self_ptr: Expression = .{
        .pointer_type = .{ .child_type = &runner_type, .is_const = true },
    };
    const method: FunctionDeclaration = .{
        .parameters = &.{
            .{ .name = "self", .type_spec = .{ .explicit = self_ptr } },
            .{ .name = "input", .type_spec = .@"anytype" },
        },
        .body = .{ .statements = &.{
            .{ .assignment = .{
                .target = .{ .identifier = "_" },
                .value = .{ .identifier = "self" },
            } },
            .{ .assignment = .{
                .target = .{ .identifier = "_" },
                .value = .{ .identifier = "input" },
            } },
        } },
    };
    const record: Container = .{
        .kind = .{ .@"struct" = .{} },
        .members = &.{
            .{ .field = .{ .name = "bias", .type_expression = u32_expr } },
            .{ .function = .{ .name = "apply", .declaration = &method, .visibility = .public } },
        },
    };
    var owned = try emitOwned(allocator, &record, "Runner");
    defer owned.deinit(allocator);
    try helpers.expectConstructedAst(
        allocator,
        &owned.tree,
        \\pub const Runner = struct {
        \\    bias: u32,
        \\    pub fn apply(self: *const Runner, input: anytype) void {
        \\        _ = self;
        \\        _ = input;
        \\    }
        \\};
        ,
    );
}

test "invalid parameter specifications fail pre-write across all function and struct emitters" {
    const allocator = testing.allocator;
    const unnamed_anytype: Parameter = .{ .type_spec = .@"anytype" };
    const unnamed_typed: Parameter = .{ .type_spec = .{ .explicit = u32_expr } };

    // Trailing unnamed parameter after 2 valid typed params must still fail before ChildNodes.init.
    const valid_first: Parameter = .{ .name = "first", .type_spec = .{ .explicit = u32_expr } };
    const valid_second: Parameter = .{ .name = "second", .type_spec = .{ .explicit = bool_expr } };
    const named_cases = [_][]const Parameter{
        &.{unnamed_anytype},
        &.{unnamed_typed},
        &.{ valid_first, valid_second, unnamed_anytype },
    };

    for (named_cases) |params| {
        const func_decl: FunctionDeclaration = .{ .parameters = params };
        try testing.expectError(error.MissingParameterName, func_decl.validateParameters());

        var direct = try AstContext.init(allocator);
        defer direct.deinit(allocator);
        try testing.expectError(
            error.MissingParameterName,
            direct.emitMember(allocator, func_decl, "bad", .public),
        );
        try testing.expectError(
            error.MissingParameterName,
            direct.emitDecl(allocator, func_decl, "bad", .public),
        );
        try expectUntouchedContext(&direct);

        // Struct method validation rejects the same errors before writing struct headers.
        const record: Container = .{
            .kind = .{ .@"struct" = .{} },
            .members = &.{.{ .function = .{ .name = "bad", .declaration = &func_decl } }},
        };
        try testing.expectError(error.MissingParameterName, direct.emitType(allocator, record));
        try testing.expectError(
            error.MissingParameterName,
            direct.emitDecl(allocator, record, "Bad", .public),
        );
        try expectUntouchedContext(&direct);

        // AstContext.emitChecked rejects invalid descriptors in preflight without mutating.
        var checked = try AstContext.init(allocator);
        defer checked.deinit(allocator);
        try testing.expectError(
            error.MissingParameterName,
            checked.emitChecked(allocator, &func_decl, "bad", .public),
        );
        try testing.expectEqual(AstContext.LifecycleState.building, checked.state);
        try expectUntouchedContext(&checked);
    }
}

test "mid-emission parameter mutation fails closed with ParameterCountMismatch" {
    const allocator = testing.allocator;
    const MutatingType = struct {
        target: *Parameter,
        replacement: Parameter,

        pub fn emitType(
            self: *const @This(),
            alloc: std.mem.Allocator,
            context: *AstContext,
        ) !Ast.Node.Index {
            self.target.* = self.replacement;
            return context.emitNode(alloc, u32_expr);
        }
    };

    const MutationCase = struct {
        initial: []const Parameter,
        target_index: usize,
        replacement: Parameter,
    };
    const cases = [_]MutationCase{
        // Inline (1 -> 2): anytype mutated to typed hits children.len >= children.count.
        .{
            .initial = &.{
                .{ .name = "first", .type_spec = .{ .explicit = u32_expr } },
                .{ .name = "second", .type_spec = .@"anytype" },
            },
            .target_index = 1,
            .replacement = .{ .name = "second", .type_spec = .{ .explicit = bool_expr } },
        },
        // Out-of-line (2 -> 3): anytype mutated to typed hits children.len >= children.count.
        .{
            .initial = &.{
                .{ .name = "first", .type_spec = .{ .explicit = u32_expr } },
                .{ .name = "second", .type_spec = .{ .explicit = bool_expr } },
                .{ .name = "third", .type_spec = .@"anytype" },
            },
            .target_index = 2,
            .replacement = .{ .name = "third", .type_spec = .{ .explicit = bool_expr } },
        },
        // Out-of-line (2 -> 1): typed mutated to anytype hits children.len != children.count.
        .{
            .initial = &.{
                .{ .name = "first", .type_spec = .{ .explicit = u32_expr } },
                .{ .name = "second", .type_spec = .{ .explicit = bool_expr } },
            },
            .target_index = 1,
            .replacement = .{ .name = "second", .type_spec = .@"anytype" },
        },
        // Out-of-line (3 -> 2): typed mutated to anytype hits children.len != children.count.
        .{
            .initial = &.{
                .{ .name = "first", .type_spec = .{ .explicit = u32_expr } },
                .{ .name = "second", .type_spec = .{ .explicit = u32_expr } },
                .{ .name = "third", .type_spec = .{ .explicit = bool_expr } },
            },
            .target_index = 2,
            .replacement = .{ .name = "third", .type_spec = .@"anytype" },
        },
    };

    for (cases) |case| {
        for ([_]bool{ false, true }) |as_type_decl| {
            var params_buf: [3]Parameter = undefined;
            @memcpy(params_buf[0..case.initial.len], case.initial);
            const mutator: MutatingType = .{
                .target = &params_buf[case.target_index],
                .replacement = case.replacement,
            };
            params_buf[0].type_spec = .{ .explicit = Expression.fromType(&mutator) };
            const func_decl: FunctionDeclaration = .{
                .parameters = params_buf[0..case.initial.len],
            };

            var checked = try AstContext.init(allocator);
            defer checked.deinit(allocator);
            const result = if (as_type_decl)
                checked.emitChecked(
                    allocator,
                    Declaration{ .value = Expression.fromType(&func_decl) },
                    "Mutated",
                    .public,
                )
            else
                checked.emitChecked(allocator, &func_decl, "mutated", .public);
            try testing.expectError(error.ParameterCountMismatch, result);
            try testing.expectEqual(AstContext.LifecycleState.failed, checked.state);
            try testing.expectError(error.InvalidLifecycle, checked.finishOwned(allocator));
        }
    }
}

test "compiled generic anytype smoke functions execute accurately at runtime" {
    try testing.expectEqual(@as(u64, 42), generated_smoke.genericCast(u64, @as(u32, 42)));
    try testing.expectEqual(@as(i64, -7), generated_smoke.genericCast(i64, @as(i16, -7)));
    try testing.expectEqual(@as(u64, 42), generated_smoke.comptimeAnyAdd(10, @as(u32, 32)));

    const Reader = struct {
        values: []const u64,

        pub fn at(self: @This(), index: usize) u64 {
            return self.values[index] * 2;
        }
    };
    const reader: Reader = .{ .values = &.{ 1, 3, 5, 7 } };
    var out = [_]u64{ 0, 0, 0, 0 };
    generated_smoke.fillFromReader(u64, reader, &out, @as(u64, 5));
    try testing.expectEqualSlices(u64, &.{ 7, 11, 15, 19 }, &out);
}

fn renderSweepCase(allocator: std.mem.Allocator, description: anytype, name: []const u8) !void {
    const rendered = try helpers.renderNamedDescription(allocator, description, name, .public);
    allocator.free(rendered);
}

fn emitGenericSweep(backing_allocator: std.mem.Allocator) !void {
    var allocator_state = testing.FailingAllocator.init(
        backing_allocator,
        .{ .resize_fail_index = 0 },
    );
    const allocator = allocator_state.allocator();

    const simple_any: FunctionDeclaration = .{
        .parameters = &.{.{ .name = "value", .qualifier = .@"comptime", .type_spec = .@"anytype" }},
    };
    const multi_mixed: FunctionDeclaration = .{
        .parameters = &.{
            .{ .name = "Elem", .qualifier = .@"comptime", .type_spec = .{ .explicit = type_expr } },
            .{ .name = "reader", .type_spec = .@"anytype" },
            .{ .name = "out", .type_spec = .{ .explicit = elem_slice } },
            .{ .name = "extra", .type_spec = .@"anytype" },
        },
        .return_type = elem_expr,
    };
    try renderSweepCase(allocator, &simple_any, "simpleAny");
    try renderSweepCase(allocator, &multi_mixed, "multiMixed");
    const alias: Declaration = .{ .value = Expression.fromType(&multi_mixed) };
    try renderSweepCase(allocator, alias, "MultiType");
}

test "generic anytype emission cleans up on every allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, emitGenericSweep, .{});
}
