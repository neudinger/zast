//! Borrowed type emitters compose through expressions without concrete imports.
//!
//! ## Coverage
//!
//! - Borrowed descriptors, deferred emission, and enclosing root registration.
//! - Anonymous enum, union, and struct types in calls, fields, and initializers.
//! - Function-type body omission, suffix grouping, and comptime parameters.
//! - Descriptor validation before mutation and propagation of custom errors.
//! - Nested namespaces and returned structs across allocation failures.
//!
//! ## Running
//!
//! Run `zig build test` from the `zast` directory via `test_all.zig`.
//! Assertions inspect AST links and tokens and compare parsed/rendered source.
//! Some expressions exercise syntax and grouping without representing valid
//! type operations, such as accessing a member of a function type.
//! Compile generated examples separately to check their semantic validity;
//! these tests do not compile the generated snippets.

const std = @import("std");
const zast = @import("zast");
const dsl = @import("dsl.zig");
const helpers = @import("helpers.zig");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const Ast = std.zig.Ast;
const Container = zast.Container;
const Decl = zast.Declaration;
const Expr = zast.Expression;
const FnDecl = zast.FunctionDeclaration;

const structOf = dsl.structOf;
const enumOf = dsl.enumOf;
const unionOf = dsl.unionOf;

test "type adapters borrow descriptors and defer emission without root registration" {
    const Alias = struct {
        name: []const u8,
        emissions: *usize,
        pub fn emitType(
            self: *const @This(),
            alloc: Allocator,
            ctx: *zast.AstContext,
        ) !Ast.Node.Index {
            self.emissions.* += 1;
            return ctx.emitChild(alloc, .node, Expr{ .identifier = self.name });
        }
    };
    const allocator = testing.allocator;
    var emissions: usize = 0;
    var alias: Alias = .{ .name = "u8", .emissions = &emissions };
    const expr = Expr.fromType(&alias);
    try testing.expectEqual(@as(usize, 0), emissions);
    alias.name = "u16";

    var context = try zast.AstContext.init(allocator);
    defer context.deinit(allocator);
    const node = try context.emitChild(allocator, .node, expr);
    try testing.expectEqual(.identifier, context.nodes.items(.tag)[@backingInt(node)]);
    try testing.expectEqual(@as(usize, 1), emissions);
    try testing.expectEqual(@as(usize, 0), context.declarations.items.len);
    try testing.expectEqualStrings("u16 ", context.source.items);

    try helpers.expectRendered(Decl{ .value = expr }, "pub const Generated = u16;");
    try testing.expectEqual(@as(usize, 2), emissions);
}

test "anonymous enum arguments preserve call ranges and register only the enclosing declaration" {
    const allocator = testing.allocator;
    const tags = enumOf(dsl.u8_ty, &.{
        dsl.fieldMem("none", null, dsl.zero),
        dsl.fieldMem("text", null, dsl.one),
    });
    const counts: Expr = .{ .call = .{
        .callee = dsl.ref(dsl.field(dsl.ident("std"), "EnumArray")),
        .arguments = &.{ Expr.fromType(&tags), dsl.u32_ty },
    } };
    const counts_decl: Decl = .{ .value = counts };
    var owned = try helpers.emitOwnedDeclaration(allocator, counts_decl, "Counts", .public);
    defer owned.deinit(allocator);
    const tree = &owned.tree;

    try testing.expectEqual(@as(usize, 1), tree.rootDecls().len);
    var call_buf: [1]Ast.Node.Index = undefined;
    const args = tree.fullCall(&call_buf, helpers.rootInitNode(tree)).?.ast.params;
    try testing.expectEqual(@as(usize, 2), args.len);
    var container_buf: [2]Ast.Node.Index = undefined;
    const enum_type = tree.fullContainerDecl(&container_buf, args[0]).?.ast;
    try testing.expectEqual(.keyword_enum, tree.tokenTag(enum_type.main_token));
    try testing.expectEqual(@as(usize, 2), enum_type.members.len);
    try helpers.expectIdent(tree, enum_type.members[0], "none");
    try helpers.expectIdent(tree, enum_type.members[1], "text");
    try testing.expectEqual(.identifier, tree.nodeTag(args[1]));
    try helpers.expectIdent(tree, args[1], "u32");

    try helpers.expectConstructedAst(
        allocator,
        tree,
        "pub const Counts = std.EnumArray(enum(u8) { none = 0, text = 1, }, u32);",
    );
}

test "anonymous types compose in union tags, payload fields, pointers and initializers" {
    const tags = enumOf(dsl.u8_ty, &.{
        dsl.fieldMem("none", null, dsl.zero),
        dsl.fieldMem("value", null, dsl.one),
    });
    const record = structOf(&.{dsl.fieldMem("count", dsl.u32_ty, dsl.zero)});
    const record_type = Expr.fromType(&record);
    const payload = unionOf(
        .{ .enum_type = Expr.fromType(&tags) },
        &.{ dsl.tagMem("none"), dsl.fieldMem("value", record_type, null) },
    );
    const record_ptr: Expr.PointerType = .{ .child_type = &record_type, .is_const = true };
    const record_init: Expr.Initializer = .{ .type_expression = &record_type };
    const union_src = "union((enum(u8) { none = 0, value = 1, })) " ++
        "{ none, value: struct { count: u32 = 0, }, }";
    try helpers.expectExprCases(testing.allocator, &.{
        .{ Expr.fromType(&payload), union_src },
        .{ .{ .pointer_type = &record_ptr }, "*const struct { count: u32 = 0, }" },
        .{ .{ .initializer = &record_init }, "struct { count: u32 = 0, }{}" },
    });
}

test "borrowed function types omit bodies and group before suffix expressions" {
    const invalid_enum: Container = .{ .kind = .{ .@"enum" = .{ .non_exhaustive = true } } };
    const invalid_expr = Expr.fromType(&invalid_enum);
    const callback: FnDecl = .{
        .parameters = &.{ dsl.param(null, dsl.u32_ty), dsl.param(null, dsl.bool_ty) },
        .return_type = dsl.u32_ty,
        .body = .{ .statements = &.{.{ .expression = .{ .@"return" = &invalid_expr } }} },
    };
    const cb_type = Expr.fromType(&callback);
    const cb_ptr: Expr.PointerType = .{ .child_type = &cb_type, .is_const = true };
    // The final expression checks syntax/grouping, not a member of function types.
    try helpers.expectExprCases(testing.allocator, &.{
        .{ cb_type, "fn (u32, bool) u32" },
        .{ .{ .pointer_type = &cb_ptr }, "*const fn (u32, bool) u32" },
        .{
            .{ .postfix = .{ .base = &cb_type, .operation = .{ .field = "Result" } } },
            "(fn (u32, bool) u32).Result",
        },
    });
}

test "comptime parameters preserve modifiers and nested type nodes in multi-parameter prototypes" {
    const allocator = testing.allocator;
    const options = structOf(&.{dsl.fieldMem("enabled", dsl.bool_ty, null)});
    const callback: FnDecl = .{
        .parameters = &.{
            dsl.qualParam("capacity", .@"comptime", dsl.usize_ty),
            dsl.param("options", Expr.fromType(&options)),
        },
        .return_type = dsl.type_ty,
    };
    const factory_decl: Decl = .{ .value = Expr.fromType(&callback) };
    var owned = try helpers.emitOwnedDeclaration(allocator, factory_decl, "Factory", .public);
    defer owned.deinit(allocator);
    const tree = &owned.tree;

    var proto_buf: [1]Ast.Node.Index = undefined;
    var parameters = tree.fullFnProto(&proto_buf, helpers.rootInitNode(tree)).?.iterate(tree);
    const first = parameters.next().?;
    const second = parameters.next().?;
    try testing.expectEqual(.keyword_comptime, tree.tokenTag(first.comptime_noalias.?));
    try testing.expectEqualStrings("capacity", tree.tokenSlice(first.name_token.?));
    try testing.expectEqual(@as(?Ast.TokenIndex, null), second.comptime_noalias);
    try testing.expectEqualStrings("options", tree.tokenSlice(second.name_token.?));
    try testing.expectEqual(.keyword_struct, tree.tokenTag(tree.nodeMainToken(second.type_expr.?)));
    try testing.expect(parameters.next() == null);

    try helpers.expectConstructedAst(
        allocator,
        tree,
        "pub const Factory = fn (comptime capacity: usize, " ++
            "options: struct { enabled: bool, }) type;",
    );
}

test "adapted validation and custom child errors propagate through nested declarations" {
    const allocator = testing.allocator;
    const bad_enum: Container = .{ .kind = .{ .@"enum" = .{ .non_exhaustive = true } } };
    const bad_union = unionOf(.untagged, &.{dsl.tagMem("missing")});
    const bad_struct = structOf(&.{dsl.tagMem("missing")});
    const cases = [_]struct { []const u8, Expr, anyerror }{
        .{ "enum", Expr.fromType(&bad_enum), error.MissingBackingType },
        .{ "union", Expr.fromType(&bad_union), error.MissingFieldType },
        .{ "struct", Expr.fromType(&bad_struct), error.MissingFieldType },
    };
    for (cases) |case| {
        errdefer std.debug.print("Adapted validation case: {s}\n", .{case[0]});
        var context = try zast.AstContext.init(allocator);
        defer context.deinit(allocator);
        try testing.expectError(case[2], context.emitChild(allocator, .node, case[1]));
        try helpers.expectUntouchedContext(&context);
    }

    const RejectedType = struct {
        pub fn emitType(_: *const @This(), _: Allocator, _: *zast.AstContext) !Ast.Node.Index {
            return error.InvalidLifecycle;
        }
    };
    const rejected: RejectedType = .{};
    const rejected_expr = Expr.fromType(&rejected);
    const factory: FnDecl = .{
        .return_type = dsl.type_ty,
        .body = .{ .statements = &.{.{ .expression = .{ .@"return" = &rejected_expr } }} },
    };
    const outer = structOf(&.{dsl.fnMem("Factory", &factory, .private)});
    try testing.expectError(error.InvalidLifecycle, helpers.renderDescription(allocator, &outer));
}

fn nestedTypeAllocationScenario(allocator: Allocator) !void {
    const options = structOf(&.{dsl.fieldMem("force_defaults", dsl.bool_ty, dsl.ident("false"))});
    const payload = unionOf(.inferred, &.{
        dsl.tagMem("none"),
        dsl.fieldMem("count", dsl.u32_ty, null),
    });
    const local = structOf(&.{dsl.fieldMem("value", dsl.u32_ty, null)});
    const storage_type = structOf(&.{
        dsl.fieldMem(
            "buffer",
            dsl.arrType(dsl.ident("capacity"), dsl.u8_ty, null),
            dsl.ident("undefined"),
        ),
        dsl.fieldMem("options", dsl.ident("WriteOptions"), dsl.structInit(null, &.{}, false)),
        dsl.fieldMem("extra", dsl.ident("LocalAlias"), dsl.ident("undefined")),
    });
    const local_expr = Expr.fromType(&local);
    const storage_expr = Expr.fromType(&storage_type);
    const factory: FnDecl = .{
        .parameters = &.{dsl.qualParam("capacity", .@"comptime", dsl.usize_ty)},
        .return_type = dsl.type_ty,
        .body = .{ .statements = &.{
            .{ .declaration = .{ .name = "Local", .value = &local_expr } },
            dsl.constDecl("LocalAlias", null, dsl.ident("Local")),
            .{ .expression = .{ .@"return" = &storage_expr } },
        } },
    };
    const outer = structOf(&.{
        dsl.declMem("WriteOptions", .public, &.{ .value = Expr.fromType(&options) }),
        dsl.declMem("Payload", .public, &.{ .value = Expr.fromType(&payload) }),
        dsl.fnMem("Storage", &factory, .public),
    });
    const outer_decl: Decl = .{ .value = Expr.fromType(&outer) };
    const rendered = try helpers.renderDescription(allocator, outer_decl);
    defer allocator.free(rendered);
    try helpers.expectFormattedSource(
        allocator,
        \\pub const Generated = struct {
        \\    pub const WriteOptions = struct { force_defaults: bool = false, };
        \\    pub const Payload = union(enum) { none, count: u32, };
        \\    pub fn Storage(comptime capacity: usize) type {
        \\        const Local = struct { value: u32, };
        \\        const LocalAlias = Local;
        \\        return struct {
        \\            buffer: [capacity]u8 = undefined,
        \\            options: WriteOptions = .{},
        \\            extra: LocalAlias = undefined,
        \\        };
        \\    }
        \\};
    ,
        rendered,
    );
}

test "nested namespace types and returned structs preserve ranges across allocation failures" {
    try helpers.checkAllocationFailures(nestedTypeAllocationScenario, .{});
}

test "first-class container and function_type variants match fromType and support EmitError" {
    const allocator = testing.allocator;
    const tag_enum = enumOf(null, &.{ dsl.tagMem("alpha"), dsl.tagMem("beta") });
    const from_container = Expr.fromType(&tag_enum);
    try testing.expect(from_container == .container);
    try testing.expectEqual(&tag_enum, from_container.container);

    const tagged_union = unionOf(.{ .enum_type = .{ .container = &tag_enum } }, &.{
        dsl.fieldMem("alpha", dsl.u32_ty, null),
        dsl.fieldMem("beta", dsl.bool_ty, null),
    });
    try helpers.expectExpr(
        allocator,
        .{ .container = &tagged_union },
        "union((enum { alpha, beta, })) { alpha: u32, beta: bool, }",
    );

    const sig_with_body: FnDecl = .{
        .parameters = &.{dsl.param(null, dsl.u32_ty)},
        .return_type = dsl.bool_ty,
        .body = .{ .statements = &.{dsl.retStmt(dsl.ident("true"))} },
    };
    const from_func = Expr.fromType(&sig_with_body);
    try testing.expect(from_func == .function_type);
    try testing.expectEqual(&sig_with_body, from_func.function_type);
    try helpers.expectExpr(allocator, .{ .function_type = &sig_with_body }, "fn (u32) bool");

    // Exhaustive switch over concrete zast.EmitError compiles without an `else` prong.
    var context = try zast.AstContext.init(allocator);
    defer context.deinit(allocator);
    _ = context.emitChild(allocator, .node, dsl.u32_ty) catch |err| switch (err) {
        error.OutOfMemory,
        error.IndexOverflow,
        error.MissingRootNode,
        error.InvalidRootNode,
        error.InvalidLifecycle,
        error.MissingTokenSpelling,
        error.InvalidAstInvariant,
        error.InvalidComptimeDeclaration,
        error.InvalidDeclaration,
        error.MissingBackingType,
        error.MissingFieldType,
        error.InvalidFieldQualifier,
        error.NonContiguousFields,
        error.UnexpectedBackingType,
        error.MissingParameterName,
        error.InvalidFunctionModifier,
        error.UnexpectedFunctionBody,
        error.ParameterCountMismatch,
        error.EmptyForInputs,
        error.CaptureCountMismatch,
        error.InvalidBranchStatement,
        error.InvalidSwitchProng,
        => return err,
    };
}
