//! Function declarations, generic `anytype` signatures, prototypes, methods, and clauses.
//!
//! ## Coverage
//!
//! - Borrowed parameters, pointer constness, and zero through three parameters.
//! - Anonymous prototypes, methods, `comptime`/`noalias`/`anytype` parameters, sparse
//!   `.fn_proto_simple`/`.fn_proto_multi` layouts, and trailing variadic `...` parameters.
//! - Local declarations, nested blocks, assignments, returns, and `try` precedence.
//! - AST links, statement ranges, token spellings, and raw-source reparsing.
//! - Function modifiers (`inline`, `noinline`, `export`, `extern`, `extern "c"`),
//!   inferred error sets (`!T`), `align`, `addrspace`, `linksection`, and `callconv`.
//! - Full 384-case modifier/clause/`!T` matrix verified against Zig `0.17.0` `AstGen`.
//! - Pre-write validation, diagnostic paths, mid-emission `ParameterCountMismatch`,
//!   concrete `Builder` construction, compiled `generated_smoke` runtime checks, and OOM sweeps.
//!
//! Parsed expectations establish syntax and formatting, not generated-code
//! compilation. Some fixtures intentionally leave referenced functions unresolved.
//!
//! Run the component tests with the full suite from `zast/`:
//!
//! ```sh
//! zig build test
//! ```

const std = @import("std");
const Allocator = std.mem.Allocator;
const zast = @import("zast");
const generated_smoke = @import("generated_smoke");
const dsl = @import("dsl.zig");
const helpers = @import("helpers.zig");

const testing = std.testing;
const Ast = std.zig.Ast;
const Token = std.zig.Token;
const AstContext = zast.AstContext;
const Block = zast.Block;
const Container = zast.Container;
const Decl = zast.Declaration;
const Expr = zast.Expression;
const FnDecl = zast.FunctionDeclaration;
const Param = FnDecl.Parameter;
const Stmt = Block.Statement;

const param = dsl.param;
const qualParam = dsl.qualParam;
const anyParam = dsl.anyParam;
const fnMem = dsl.fnMem;
const bin = dsl.bin;
const unr = dsl.unr;
const field = dsl.field;
const callExpr = dsl.callExpr;
const constDecl = dsl.constDecl;
const setStmt = dsl.setStmt;
const retStmt = dsl.retStmt;
const u32_ty = dsl.u32_ty;
const u8_ty = dsl.u8_ty;
const bool_ty = dsl.bool_ty;
const void_ty = dsl.void_ty;
const type_ty = dsl.type_ty;
const elem_ty = dsl.ident("Elem");
const align_16 = dsl.intLit("16");
const space_generic = dsl.enumLit("generic");
const section_hot = dsl.strLit("\".text.hot\"");
const callconv_c = dsl.enumLit("c");
const callconv_inline = dsl.enumLit("@\"inline\"");
const elem_array_ptr = dsl.singlePtr(dsl.arrType(dsl.intLit("9"), elem_ty, null), true);
const elem_slice = dsl.sliceType(elem_ty, false, null);
const c_str_type = dsl.ptrType(.{
    .kind = .{ .many = dsl.ref(dsl.zero) },
    .child_type = dsl.ref(u8_ty),
    .is_const = true,
});
const value_param = [_]Param{param("value", u32_ty)};
const return_value_body: Block = .{ .statements = &.{retStmt(dsl.ident("value"))} };
const FunctionType = helpers.AnonTypeEmitter(FnDecl);

const structOf = dsl.structOf;

const ProtoMode = enum { pub_fn, priv_fn, anon, anon_ptr };

fn expectProtoLayout(tree: *const Ast, proto: Ast.Node.Index, tag: Ast.Node.Tag, len: usize) !void {
    try testing.expectEqual(tag, tree.nodeTag(proto));
    var buf: [1]Ast.Node.Index = undefined;
    try testing.expectEqual(len, tree.fullFnProto(&buf, proto).?.ast.params.len);
}

fn expectProtoParams(
    tree: *const Ast,
    proto_node: Ast.Node.Index,
    tag: Ast.Node.Tag,
    typed_len: usize,
    expected_params: []const Param,
    expected_var_args: bool,
) !void {
    try expectProtoLayout(tree, proto_node, tag, typed_len);
    var buf: [1]Ast.Node.Index = undefined;
    var iter = tree.fullFnProto(&buf, proto_node).?.iterate(tree);
    for (expected_params) |expected| {
        const item = iter.next() orelse return error.TestUnexpectedResult;
        if (expected.name) |name| {
            try testing.expectEqualStrings(name, tree.tokenSlice(item.name_token.?));
        } else try testing.expectEqual(@as(?Ast.TokenIndex, null), item.name_token);
        const want_qual: ?Token.Tag = switch (expected.qualifier) {
            .none => null,
            .@"comptime" => .keyword_comptime,
            .@"noalias" => .keyword_noalias,
        };
        if (want_qual) |qual_tag| {
            try testing.expectEqual(qual_tag, tree.tokenTag(item.comptime_noalias.?));
        } else try testing.expectEqual(@as(?Ast.TokenIndex, null), item.comptime_noalias);
        if (expected.type_spec == .@"anytype") {
            const any_tok = item.anytype_ellipsis3.?;
            try testing.expectEqual(Token.Tag.keyword_anytype, tree.tokenTag(any_tok));
            try testing.expectEqual(@as(?Ast.Node.Index, null), item.type_expr);
        } else {
            try testing.expectEqual(@as(?Ast.TokenIndex, null), item.anytype_ellipsis3);
            try testing.expect(item.type_expr != null);
        }
    }
    if (expected_var_args) {
        const var_param = iter.next() orelse return error.TestUnexpectedResult;
        try testing.expectEqual(@as(?Ast.TokenIndex, null), var_param.name_token);
        try testing.expectEqual(@as(?Ast.TokenIndex, null), var_param.comptime_noalias);
        try testing.expectEqual(Token.Tag.ellipsis3, tree.tokenTag(var_param.anytype_ellipsis3.?));
        try testing.expectEqual(@as(?Ast.Node.Index, null), var_param.type_expr);
    }
    try testing.expectEqual(@as(?Ast.full.FnProto.Param, null), iter.next());
}

fn expectProto(
    mode: ProtoMode,
    name: []const u8,
    decl: FnDecl,
    tag: Ast.Node.Tag,
    typed_len: usize,
    expected_source: [:0]const u8,
) !void {
    const alloc = testing.allocator;
    errdefer std.debug.print("proto case ({s}): {s}\n", .{ @tagName(mode), expected_source });
    const fn_expr = Expr.fromType(&decl);
    const ptr_spec: Expr.PointerType = .{ .child_type = &fn_expr, .is_const = true };
    const alias: Decl = .{
        .value = if (mode == .anon_ptr) .{ .pointer_type = &ptr_spec } else fn_expr,
    };
    var owned = switch (mode) {
        .pub_fn => try helpers.emitOwnedDeclaration(alloc, &decl, name, .public),
        .priv_fn => try helpers.emitOwnedDeclaration(alloc, &decl, name, .private),
        .anon, .anon_ptr => try helpers.emitOwnedDeclaration(alloc, alias, name, .public),
    };
    defer owned.deinit(alloc);
    const tree = &owned.tree;
    const root_decl = tree.rootDecls()[0];
    const proto_node = switch (mode) {
        .pub_fn, .priv_fn => proto_blk: {
            const is_ext = decl.modifier == .@"extern";
            if (!is_ext) try testing.expectEqual(Ast.Node.Tag.fn_decl, tree.nodeTag(root_decl));
            break :proto_blk if (is_ext) root_decl else tree.nodeData(root_decl).node_and_node[0];
        },
        .anon => helpers.rootInitNode(tree),
        .anon_ptr => tree.fullPtrType(helpers.rootInitNode(tree)).?.ast.child_type,
    };
    try expectProtoParams(tree, proto_node, tag, typed_len, decl.parameters, decl.is_var_args);
    try helpers.expectConstructedAst(alloc, tree, expected_source);
}

fn expectNamedHeaderRejected(
    bad_fn: *const FnDecl,
    expected_error: anyerror,
    expected_slot: []const u8,
    expected_member_path: []const u8,
) !void {
    const alloc = testing.allocator;
    const bad_struct = structOf(&.{fnMem("bad", bad_fn, .private)});
    const item = .{ .descriptor = bad_fn, .name = "bad", .visibility = Decl.Visibility.public };
    var raw_ctx = try AstContext.init(alloc);
    defer raw_ctx.deinit(alloc);
    try testing.expectError(
        expected_error,
        helpers.emitUncheckedDecl(alloc, &raw_ctx, bad_fn, "bad", .public),
    );
    try testing.expectError(expected_error, raw_ctx.emitChild(alloc, .member, item));
    try testing.expectError(
        expected_error,
        helpers.emitUncheckedDecl(alloc, &raw_ctx, bad_struct, "Bad", .public),
    );
    try testing.expectError(expected_error, raw_ctx.emitChild(alloc, .type_expr, bad_struct));
    try helpers.expectUntouchedContext(&raw_ctx);

    try helpers.expectRejectedBoth(
        .{ .function = bad_fn },
        bad_fn,
        "bad",
        expected_error,
        .invalid_descriptor,
        expected_slot,
    );
    try helpers.expectRejectedBoth(
        .{ .container = &bad_struct },
        &bad_struct,
        "Bad",
        expected_error,
        .invalid_descriptor,
        expected_member_path,
    );
}

test "function declaration borrows parameters and supports deferred assignment" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const statements = [_]Stmt{retStmt(dsl.ident("changed"))};
    var parameters: std.ArrayList(Param) = .empty;
    try parameters.append(arena.allocator(), param("original", u32_ty));
    const fixed_fn: FnDecl = .{
        .parameters = parameters.items,
        .return_type = u32_ty,
        .body = .{ .statements = &statements },
    };
    try testing.expect(fixed_fn.parameters.ptr == parameters.items.ptr);
    parameters.items[0].name = "changed";
    const expected = "pub fn identity(changed: u32) u32 { return changed; }";
    try helpers.expectRenderedNamed(&fixed_fn, "identity", .public, expected);

    var mutable_fn: FnDecl = .{ .return_type = u32_ty, .body = .{ .statements = &statements } };
    mutable_fn.parameters = parameters.items;
    try helpers.expectRenderedNamed(&mutable_fn, "identity", .public, expected);
    try helpers.expectRenderedNamed(FnDecl{}, "noop", .public, "pub fn noop() void {}");
}

test "zero through three typed parameters render simple and multi prototypes" {
    const parameters = [_]Param{
        param("_", u32_ty),
        param("_", bool_ty),
        param("_", dsl.singlePtr(u8_ty, true)),
    };
    const expected_sources = [_][:0]const u8{
        "pub fn noop() void {}",
        "pub fn noop(_: u32) void {}",
        "pub fn noop(_: u32, _: bool) void {}",
        "pub fn noop(_: u32, _: bool, _: *const u8) void {}",
    };
    for (expected_sources, 0..) |expected_source, count| {
        errdefer std.debug.print("param_count={d}\n", .{count});
        const decl: FnDecl = .{ .parameters = parameters[0..count] };
        try helpers.expectRenderedNamed(&decl, "noop", .public, expected_source);
    }
}

test "function bodies, returns, nested blocks, and generic setters render with parity" {
    const opt_const_u32 = comptime dsl.optType(dsl.singlePtr(u32_ty, true));
    const value_ty = comptime dsl.ident("Value");
    const try_decode = comptime unr(.@"try", callExpr(dsl.ident("decode"), &.{value_ty}));
    const try_check = comptime unr(.@"try", callExpr(dsl.ident("check"), &.{dsl.ident("result")}));
    const record_ty = comptime dsl.ident("Record");
    const field_id = comptime dsl.ident("field");

    const shl_val = comptime bin(.shl, dsl.ident("value"), dsl.ident("amount"));
    const shl_base = comptime bin(.shl, dsl.ident("base"), dsl.ident("amount"));
    const blk_42 = comptime dsl.blockStmt(.{ .statements = &.{retStmt(dsl.intLit("42"))} });

    const cases = [_]struct { []const u8, FnDecl, [:0]const u8 }{
        .{
            "shift",
            .{
                .parameters = &.{ param("value", u32_ty), param("amount", dsl.ident("u5")) },
                .return_type = u32_ty,
                .body = .{ .statements = &.{retStmt(shl_val)} },
            },
            "pub fn shift(value: u32, amount: u5) u32 { return value << amount; }",
        },
        .{
            "identity",
            .{
                .parameters = &.{param("value", opt_const_u32)},
                .return_type = opt_const_u32,
                .body = return_value_body,
            },
            "pub fn identity(value: ?*const u32) ?*const u32 { return value; }",
        },
        .{
            "nested",
            .{
                .return_type = u32_ty,
                .body = .{ .statements = &.{
                    constDecl("base", u32_ty, dsl.one),
                    constDecl("amount", dsl.ident("u5"), dsl.four),
                    dsl.blockStmt(.{ .statements = &.{
                        constDecl("shifted", null, shl_base),
                        constDecl("copied", null, dsl.ident("shifted")),
                        retStmt(dsl.ident("copied")),
                    } }),
                } },
            },
            "pub fn nested() u32 { const base: u32 = 1; const amount: u5 = 4; " ++
                "{ const shifted = base << amount; const copied = shifted; return copied; } }",
        },
        .{
            "nested",
            .{ .return_type = u32_ty, .body = .{ .statements = &.{blk_42} } },
            "pub fn nested() u32 { { return 42; } }",
        },
        .{
            "consume",
            .{
                .parameters = &.{param("nothing", void_ty)},
                .body = .{
                    .statements = &.{ .{ .expression = dsl.ident("nothing") }, retStmt(null) },
                },
            },
            "pub fn consume(nothing: void) void { nothing; return; }",
        },
        .{
            "read",
            .{
                .parameters = &.{qualParam("Value", .@"comptime", type_ty)},
                .return_type = dsl.errUnion(dsl.ident("anyerror"), value_ty),
                .body = .{ .statements = &.{
                    .{ .declaration = .{
                        .name = "result",
                        .declaration = .{ .kind = .variable, .value = try_decode },
                    } },
                    setStmt(dsl.ident("result"), try_decode),
                    setStmt(dsl.ident("_"), try_decode),
                    .{ .expression = try_check },
                    retStmt(try_decode),
                } },
            },
            "pub fn read(comptime Value: type) anyerror!Value { var result = try decode(Value); " ++
                "result = try decode(Value); _ = try decode(Value); try check(result); " ++
                "return try decode(Value); }",
        },
        .{
            "setField",
            .{
                .parameters = &.{
                    qualParam("Record", .@"comptime", type_ty),
                    param("record", dsl.singlePtr(record_ty, false)),
                    qualParam("field", .@"comptime", dsl.sliceType(u8_ty, true, null)),
                    param("value", dsl.builtinCall("@FieldType", &.{ record_ty, field_id })),
                },
                .body = .{ .statements = &.{setStmt(
                    dsl.builtinCall("@field", &.{ dsl.ident("record"), field_id }),
                    dsl.ident("value"),
                )} },
            },
            "pub fn setField(comptime Record: type, record: *Record, " ++
                "comptime field: []const u8, value: @FieldType(Record, field)) void { " ++
                "@field(record, field) = value; }",
        },
    };
    for (cases) |case| {
        errdefer std.debug.print("Function body case: {s}\n", .{case[0]});
        try helpers.expectRenderedNamed(&case[1], case[0], .public, case[2]);
    }
}

test "local declarations remain in their block and longer bodies use a member range" {
    const alloc = testing.allocator;
    const decl: FnDecl = .{
        .return_type = u32_ty,
        .body = .{ .statements = &.{
            constDecl("first", u32_ty, dsl.intLit("42")),
            constDecl("second", null, dsl.ident("first")),
            constDecl("third", null, dsl.ident("second")),
            retStmt(dsl.ident("third")),
        } },
    };
    try helpers.expectRenderedNamed(
        &decl,
        "answer",
        .public,
        "pub fn answer() u32 { const first: u32 = 42; const second = first; " ++
            "const third = second; return third; }",
    );

    var context: AstContext = .{};
    defer context.deinit(alloc);
    _ = try context.emitter(alloc).addNode(.root, 0, undefined);
    try helpers.emitUncheckedDecl(alloc, &context, decl, "answer", .private);
    try testing.expectEqual(@as(usize, 1), context.declarations.items.len);
    try testing.expect(std.mem.startsWith(u8, context.source.items, "fn answer"));
    var reparsed = try helpers.parseActual(alloc, context.source.items);
    defer reparsed.deinit(alloc);
    const rendered_raw = try reparsed.renderAlloc(alloc);
    defer alloc.free(rendered_raw);
    const rendered_ast = try helpers.renderNamedDescription(alloc, &decl, "answer", .private);
    defer alloc.free(rendered_ast);
    try testing.expectEqualStrings(rendered_raw, rendered_ast);
}

test "try preserves prefix and suffix precedence inside function returns" {
    const alloc = testing.allocator;
    const decode_call = comptime callExpr(dsl.ident("decode"), &.{});
    const unwrapped = comptime unr(.@"try", decode_call);
    const cases = [_]struct { Expr, []const u8 }{
        .{ unwrapped, "try decode()" },
        .{ field(unwrapped, "value"), "(try decode()).value" },
        .{ callExpr(unwrapped, &.{}), "(try decode())()" },
        .{ unr(.negation, unwrapped), "-try decode()" },
        .{ unr(.@"try", bin(.shl, decode_call, dsl.one)), "try (decode() << 1)" },
        .{ unr(.@"try", unwrapped), "try try decode()" },
        .{ unr(.@"try", field(decode_call, "value")), "try decode().value" },
    };
    // Unresolved decode signatures deliberately exercise distinct parse shapes.
    for (cases) |case| {
        errdefer std.debug.print("try precedence case: {s}\n", .{case[1]});
        const decl: FnDecl = .{
            .return_type = comptime dsl.errUnion(dsl.ident("anyerror"), u32_ty),
            .body = .{ .statements = &.{.{ .expression = .{ .@"return" = &case[0] } }} },
        };
        const expected = try std.fmt.allocPrintSentinel(
            alloc,
            "pub fn read() anyerror!u32 {{ return {s}; }}",
            .{case[1]},
            0,
        );
        defer alloc.free(expected);
        try helpers.expectRenderedNamed(&decl, "read", .public, expected);
    }
}

test "assignments link target and try nodes in inline and ranged blocks" {
    const alloc = testing.allocator;
    const decode_call = comptime callExpr(dsl.ident("decode"), &.{
        dsl.ident("first"),
        dsl.ident("second"),
        dsl.ident("third"),
    });
    const assignment = setStmt(
        field(dsl.ident("builder"), "force_defaults"),
        comptime unr(.@"try", decode_call),
    );
    const statements: [3]Stmt = @splat(assignment);
    for (1..4) |count| {
        const decl: FnDecl = .{ .body = .{ .statements = statements[0..count] } };
        var owned = try helpers.emitOwnedDeclaration(alloc, &decl, "write", .public);
        defer owned.deinit(alloc);
        const tree = &owned.tree;
        const body_node = tree.nodeData(tree.rootDecls()[0]).node_and_node[1];
        const want_tag: Ast.Node.Tag = if (count <= 2) .block_two_semicolon else .block_semicolon;
        try testing.expectEqual(want_tag, tree.nodeTag(body_node));
        var stmt_buf: [2]Ast.Node.Index = undefined;
        const stmt_nodes = tree.blockStatements(&stmt_buf, body_node).?;
        try testing.expectEqual(count, stmt_nodes.len);
        for (stmt_nodes) |stmt_node| {
            try testing.expectEqual(.assign, tree.nodeTag(stmt_node));
            try testing.expectEqual(.equal, tree.tokenTag(tree.nodeMainToken(stmt_node)));
            const target_node, const value_node = tree.nodeData(stmt_node).node_and_node;
            try testing.expectEqual(.field_access, tree.nodeTag(target_node));
            const base_node, const member_token = tree.nodeData(target_node).node_and_token;
            try helpers.expectIdent(tree, base_node, "builder");
            try testing.expectEqualStrings("force_defaults", tree.tokenSlice(member_token));
            try testing.expectEqual(.@"try", tree.nodeTag(value_node));
            try testing.expectEqual(.keyword_try, tree.tokenTag(tree.nodeMainToken(value_node)));
            var arg_buf: [1]Ast.Node.Index = undefined;
            const args = tree.fullCall(&arg_buf, tree.nodeData(value_node).node).?.ast.params;
            try testing.expectEqual(@as(usize, 3), args.len);
            for (args, [_][]const u8{ "first", "second", "third" }) |arg_node, name| {
                try helpers.expectIdent(tree, arg_node, name);
            }
            try testing.expectEqual(.semicolon, tree.tokenTag(tree.lastToken(stmt_node) + 1));
        }
        try helpers.expectConstructedAst(alloc, tree, owned.source);
        try testing.expectEqual(@as(usize, 1), tree.rootDecls().len);
    }
}

test "try and assignments propagate child emission errors" {
    const alloc = testing.allocator;
    const invalid: Container = .{ .kind = .{ .@"enum" = .{ .non_exhaustive = true } } };
    const invalid_expr = Expr.fromType(&invalid);
    const statements = [_]Stmt{
        .{ .expression = .{ .unary = .{ .operator = .@"try", .operand = &invalid_expr } } },
        .{ .assignment = .{ .target = invalid_expr, .value = dsl.zero } },
        .{ .assignment = .{
            .target = dsl.ident("result"),
            .value = .{ .unary = .{ .operator = .@"try", .operand = &invalid_expr } },
        } },
    };
    for (statements) |stmt| {
        var context = try AstContext.init(alloc);
        defer context.deinit(alloc);
        try testing.expectError(error.MissingBackingType, context.emitChild(alloc, .node, stmt));
        try testing.expectEqual(@as(usize, 0), context.declarations.items.len);
    }
}

test "emitType embeds anonymous prototypes and struct methods share extra data" {
    const unnamed: FnDecl = .{
        .parameters = &.{ param(null, u32_ty), param(null, bool_ty) },
        .return_type = u32_ty,
    };
    try helpers.expectRenderedNamed(
        FunctionType{ .declaration = &unnamed },
        "Callback",
        .public,
        "pub const Callback = fn (u32, bool) u32;",
    );
    const named: FnDecl = .{ .parameters = &value_param, .return_type = u32_ty };
    try helpers.expectRenderedNamed(
        FunctionType{ .declaration = &named },
        "Callback",
        .public,
        "pub const Callback = fn (value: u32) u32;",
    );

    const shifted_ans = comptime bin(.shl, field(dsl.ident("self"), "answer"), dsl.ident("amount"));
    const method: FnDecl = .{
        .parameters = &.{
            param("self", dsl.singlePtr(dsl.ident("Reading"), true)),
            param("amount", dsl.ident("u5")),
        },
        .return_type = u32_ty,
        .body = .{ .statements = &.{
            constDecl("shifted", null, shifted_ans),
            constDecl("result", null, dsl.ident("shifted")),
            retStmt(dsl.ident("result")),
        } },
    };
    const structure = structOf(&.{
        dsl.fieldMem("answer", u32_ty, dsl.intLit("65")),
        fnMem("read", &method, .public),
    });
    try helpers.expectRenderedNamed(
        &structure,
        "Reading",
        .public,
        "pub const Reading = struct { answer: u32 = 65, " ++
            "pub fn read(self: *const Reading, amount: u5) u32 { " ++
            "const shifted = self.answer << amount; const result = shifted; return result; } };",
    );
}

test "anytype parameters emit sparse fn_proto layouts matching Zig 0.17.0 parser" {
    const cases = [_]struct { FnDecl, Ast.Node.Tag, usize, [:0]const u8 }{
        .{
            .{ .parameters = &.{anyParam("value", .none)} },
            .fn_proto_simple,
            0,
            "pub fn run(value: anytype) void {}",
        },
        .{
            .{ .parameters = &.{ anyParam("first", .none), anyParam("second", .none) } },
            .fn_proto_simple,
            0,
            "pub fn run(first: anytype, second: anytype) void {}",
        },
        .{
            .{ .parameters = &.{anyParam("value", .@"comptime")} },
            .fn_proto_simple,
            0,
            "pub fn run(comptime value: anytype) void {}",
        },
        .{
            .{
                .parameters = &.{
                    qualParam("Elem", .@"comptime", type_ty),
                    anyParam("trace", .none),
                    anyParam("out", .none),
                },
                .return_type = elem_ty,
            },
            .fn_proto_simple,
            1,
            "pub fn run(comptime Elem: type, trace: anytype, out: anytype) Elem {}",
        },
        .{
            .{ .parameters = &.{
                anyParam("first", .none),
                param("count", u32_ty),
                anyParam("third", .none),
                param("flag", bool_ty),
            } },
            .fn_proto_multi,
            2,
            "pub fn run(first: anytype, count: u32, third: anytype, flag: bool) void {}",
        },
        .{
            .{
                .parameters = &.{
                    qualParam("Elem", .@"comptime", type_ty),
                    param("items", elem_array_ptr),
                    anyParam("collector", .none),
                    param("out", elem_slice),
                },
                .return_type = elem_ty,
            },
            .fn_proto_multi,
            3,
            "pub fn run(comptime Elem: type, items: *const [9]Elem, " ++
                "collector: anytype, out: []Elem) Elem {}",
        },
    };
    for (cases) |case| try expectProto(.pub_fn, "run", case[0], case[1], case[2], case[3]);
}

test "emitType, nested prototypes, and struct methods preserve sparse anytype layouts" {
    const anon_cases = [_]struct { []const Param, Ast.Node.Tag, usize, [:0]const u8 }{
        .{ &.{anyParam(null, .none)}, .fn_proto_simple, 0, "pub const Proto = fn (anytype) void;" },
        .{
            &.{anyParam(null, .@"comptime")},
            .fn_proto_simple,
            0,
            "pub const Proto = fn (comptime anytype) void;",
        },
        .{
            &.{ anyParam(null, .none), param(null, u32_ty) },
            .fn_proto_simple,
            1,
            "pub const Proto = fn (anytype, u32) void;",
        },
        .{
            &.{
                anyParam("first", .none),
                param(null, u32_ty),
                anyParam("second", .@"comptime"),
                param(null, bool_ty),
            },
            .fn_proto_multi,
            2,
            "pub const Proto = fn (first: anytype, u32, comptime second: anytype, bool) void;",
        },
    };
    for (anon_cases) |case| {
        try expectProto(.anon, "Proto", .{ .parameters = case[0] }, case[1], case[2], case[3]);
    }

    // Nested multi-parameter function type inside a multi-parameter function with anytype.
    const inner_sig: FnDecl = .{ .parameters = &.{ param(null, u32_ty), param(null, bool_ty) } };
    const nested_decl: FnDecl = .{ .parameters = &.{
        param("callback", Expr.fromType(&inner_sig)),
        anyParam("ctx", .none),
        param("out", elem_slice),
    } };
    try expectProto(
        .pub_fn,
        "run",
        nested_decl,
        .fn_proto_multi,
        2,
        "pub fn run(callback: fn (u32, bool) void, ctx: anytype, out: []Elem) void {}",
    );

    // Struct methods compose anytype parameters with explicit self receivers.
    const method: FnDecl = .{
        .parameters = &.{
            param("self", dsl.singlePtr(dsl.ident("Runner"), true)),
            anyParam("input", .none),
        },
        .body = .{ .statements = &.{
            setStmt(dsl.ident("_"), dsl.ident("self")),
            setStmt(dsl.ident("_"), dsl.ident("input")),
        } },
    };
    const record = structOf(&.{
        dsl.fieldMem("bias", u32_ty, null),
        fnMem("apply", &method, .public),
    });
    try helpers.expectRenderedNamed(
        &record,
        "Runner",
        .public,
        "pub const Runner = struct { bias: u32, " ++
            "pub fn apply(self: *const Runner, input: anytype) void { _ = self; _ = input; } };",
    );
}

test "function modifiers emit valid ASTs at root scope and as struct members" {
    const alloc = testing.allocator;
    const makeFn = struct {
        fn build(mod: FnDecl.Modifier, body: Block) FnDecl {
            return .{
                .modifier = mod,
                .parameters = &value_param,
                .return_type = u32_ty,
                .body = body,
            };
        }
    }.build;

    const inline_fn = makeFn(.@"inline", return_value_body);
    const noinline_fn = makeFn(.@"noinline", return_value_body);
    const export_fn = makeFn(.@"export", return_value_body);
    const bare_extern = makeFn(.{ .@"extern" = null }, .{});
    const c_extern = makeFn(.{ .@"extern" = "\"c\"" }, .{});

    const root_cases = [_]struct { ProtoMode, FnDecl, [:0]const u8 }{
        .{ .pub_fn, inline_fn, "pub inline fn target(value: u32) u32 { return value; }" },
        .{ .pub_fn, noinline_fn, "pub noinline fn target(value: u32) u32 { return value; }" },
        .{ .pub_fn, export_fn, "pub export fn target(value: u32) u32 { return value; }" },
        .{ .pub_fn, bare_extern, "pub extern fn target(value: u32) u32;" },
        .{ .priv_fn, c_extern, "extern \"c\" fn target(value: u32) u32;" },
    };
    for (root_cases) |case| {
        try expectProto(case[0], "target", case[1], .fn_proto_simple, 1, case[2]);
    }

    // Struct members: extern fn as final member must select .container_decl_trailing.
    const StructCase = struct { []const u8, Container, Ast.Node.Tag, []const usize, [:0]const u8 };
    const struct_cases = [_]StructCase{
        .{
            "Bridge",
            structOf(&.{
                dsl.fieldMem("seed", u32_ty, null),
                fnMem("fast", &inline_fn, .public),
                fnMem("slow", &noinline_fn, .private),
                fnMem("entry", &export_fn, .public),
                fnMem("native", &bare_extern, .public),
                fnMem("libc", &c_extern, .public),
            }),
            .container_decl_trailing,
            &.{ 4, 5 },
            "pub const Bridge = struct { seed: u32, " ++
                "pub inline fn fast(value: u32) u32 { return value; } " ++
                "noinline fn slow(value: u32) u32 { return value; } " ++
                "pub export fn entry(value: u32) u32 { return value; } " ++
                "pub extern fn native(value: u32) u32; " ++
                "pub extern \"c\" fn libc(value: u32) u32; };",
        },
        .{
            "BareBridge",
            structOf(&.{fnMem("native", &bare_extern, .private)}),
            .container_decl_trailing,
            &.{0},
            "pub const BareBridge = struct { extern fn native(value: u32) u32; };",
        },
        .{
            "Mixed",
            structOf(&.{
                fnMem("native", &bare_extern, .private),
                fnMem("fast", &inline_fn, .public),
            }),
            .container_decl,
            &.{0},
            "pub const Mixed = struct { extern fn native(value: u32) u32; " ++
                "pub inline fn fast(value: u32) u32 { return value; } };",
        },
    };
    for (struct_cases) |case| {
        errdefer std.debug.print("struct modifier case: {s}\n", .{case[0]});
        var owned = try helpers.emitOwnedDeclaration(alloc, &case[1], case[0], .public);
        defer owned.deinit(alloc);
        const struct_node = helpers.rootInitNode(&owned.tree);
        try testing.expectEqual(case[2], owned.tree.nodeTag(struct_node));
        var member_buf: [2]Ast.Node.Index = undefined;
        const container = owned.tree.fullContainerDecl(&member_buf, struct_node).?;
        for (case[3]) |idx| {
            try expectProtoLayout(&owned.tree, container.ast.members[idx], .fn_proto_simple, 1);
        }
        try helpers.expectConstructedAst(alloc, &owned.tree, case[4]);
    }
}

test "noalias parameters and inferred vs explicit error union return types match parser" {
    const alloc = testing.allocator;
    const const_ptr = comptime dsl.singlePtr(u32_ty, true);
    const mut_ptr = comptime dsl.singlePtr(u32_ty, false);

    try expectProto(
        .pub_fn,
        "combine",
        .{
            .modifier = .@"inline",
            .parameters = &.{
                qualParam("T", .@"comptime", type_ty),
                qualParam("src", .@"noalias", const_ptr),
                anyParam("ctx", .@"noalias"),
            },
            .return_type = dsl.ident("T"),
            .inferred_error_set = true,
            .body = .{ .statements = &.{retStmt(dsl.zero)} },
        },
        .fn_proto_multi,
        2,
        "pub inline fn combine(comptime T: type, noalias src: *const u32, " ++
            "noalias ctx: anytype) !T { return 0; }",
    );

    const explicit_fn: FnDecl = .{
        .parameters = &.{qualParam("dst", .@"noalias", mut_ptr)},
        .return_type = comptime dsl.errUnion(dsl.ident("Fault"), u32_ty),
        .body = .{ .statements = &.{retStmt(dsl.deref(dsl.ident("dst")))} },
    };
    var owned = try helpers.emitOwnedDeclaration(alloc, &explicit_fn, "loadWord", .public);
    defer owned.deinit(alloc);
    const proto = owned.tree.nodeData(owned.tree.rootDecls()[0]).node_and_node[0];
    try expectProtoParams(&owned.tree, proto, .fn_proto_simple, 1, explicit_fn.parameters, false);
    var param_buffer: [1]Ast.Node.Index = undefined;
    const ret_node = owned.tree.fullFnProto(&param_buffer, proto).?.ast.return_type.unwrap().?;
    try testing.expectEqual(Ast.Node.Tag.error_union, owned.tree.nodeTag(ret_node));
    try helpers.expectConstructedAst(
        alloc,
        &owned.tree,
        "pub fn loadWord(noalias dst: *u32) Fault!u32 { return dst.*; }",
    );

    try expectProto(
        .anon,
        "Callback",
        .{
            .parameters = &.{ qualParam(null, .@"noalias", mut_ptr), anyParam(null, .@"noalias") },
            .return_type = void_ty,
        },
        .fn_proto_simple,
        1,
        "pub const Callback = fn (noalias *u32, noalias anytype) void;",
    );
}

test "clauses and variadic parameters select exact fn_proto variants" {
    const one = [_]Param{param("first", u32_ty)};
    const sparse = [_]Param{ param("first", u32_ty), anyParam("extra", .none) };
    const two = [_]Param{ param("first", u32_ty), param("second", u32_ty) };
    const three = [_]Param{
        param("first", u32_ty),
        param("second", u32_ty),
        param("third", u32_ty),
    };
    const anon_u32 = param(null, u32_ty);
    const ret_first: Block = .{ .statements = &.{retStmt(dsl.ident("first"))} };
    const Clause = enum { aligned, c_conv, inl_aligned, inl_err };
    const sig = struct {
        fn build(params: []const Param, clause: Clause) FnDecl {
            return .{
                .parameters = params,
                .alignment = if (clause != .c_conv) align_16 else null,
                .calling_convention = if (clause == .c_conv)
                    callconv_c
                else if (clause != .aligned)
                    callconv_inline
                else
                    null,
                .inferred_error_set = clause == .inl_err,
            };
        }
    }.build;
    const allOf = struct {
        fn build(params: []const Param, ret: Expr, body: Block) FnDecl {
            return .{
                .parameters = params,
                .alignment = align_16,
                .@"addrspace" = space_generic,
                .@"linksection" = section_hot,
                .calling_convention = callconv_c,
                .return_type = ret,
                .body = body,
            };
        }
    }.build;
    const step = struct {
        fn run(decl: FnDecl, tag: Ast.Node.Tag, typed: usize, src: [:0]const u8) !void {
            try expectProto(.pub_fn, "step", decl, tag, typed, src);
        }
    }.run;
    const all_txt = "align(16) addrspace(.generic) linksection(\".text.hot\") callconv(.c) ";
    const c_ext: FnDecl.Modifier = .{ .@"extern" = "\"c\"" };

    try step(.{}, .fn_proto_simple, 0, "pub fn step() void {}");
    try step(.{ .parameters = &one }, .fn_proto_simple, 1, "pub fn step(first: u32) void {}");
    try step(.{ .parameters = &two }, .fn_proto_multi, 2, "pub fn step(first: u32, " ++
        "second: u32) void {}");
    try step(sig(&.{}, .aligned), .fn_proto_one, 0, "pub fn step() align(16) void {}");
    try step(sig(&.{}, .c_conv), .fn_proto_one, 0, "pub fn step() callconv(.c) void {}");
    try step(sig(&.{}, .inl_err), .fn_proto_one, 0, "pub fn step() align(16) " ++
        "callconv(.@\"inline\") !void {}");
    try step(sig(&one, .aligned), .fn_proto_one, 1, "pub fn step(first: u32) align(16) void {}");
    try step(sig(&one, .c_conv), .fn_proto_one, 1, "pub fn step(first: u32) callconv(.c) void {}");
    try step(sig(&sparse, .inl_aligned), .fn_proto_one, 1, "pub fn step(first: u32, " ++
        "extra: anytype) align(16) callconv(.@\"inline\") void {}");
    try step(sig(&two, .aligned), .fn_proto, 2, "pub fn step(first: u32, second: u32) " ++
        "align(16) void {}");
    try step(sig(&two, .c_conv), .fn_proto, 2, "pub fn step(first: u32, second: u32) " ++
        "callconv(.c) void {}");
    try step(sig(&three, .inl_err), .fn_proto, 3, "pub fn step(first: u32, second: u32, " ++
        "third: u32) align(16) callconv(.@\"inline\") !void {}");

    const run = expectProto;
    try run(.pub_fn, "zeroFn", allOf(&.{}, void_ty, .{}), .fn_proto_one, 0, "pub fn " ++
        "zeroFn() " ++ all_txt ++ "void {}");
    try run(.pub_fn, "oneFn", allOf(&one, u32_ty, ret_first), .fn_proto_one, 1, "pub fn " ++
        "oneFn(first: u32) " ++ all_txt ++ "u32 { return first; }");
    try run(.pub_fn, "twoFn", allOf(&two, u32_ty, ret_first), .fn_proto, 2, "pub fn " ++
        "twoFn(first: u32, second: u32) " ++ all_txt ++ "u32 { return first; }");
    try run(.priv_fn, "inSpace", .{ .@"addrspace" = space_generic }, .fn_proto_one, 0, "fn " ++
        "inSpace() addrspace(.generic) void {}");
    try run(.priv_fn, "hotFn", .{ .@"linksection" = section_hot }, .fn_proto_one, 0, "fn " ++
        "hotFn() linksection(\".text.hot\") void {}");
    try run(.priv_fn, "printf", .{
        .modifier = c_ext,
        .parameters = &.{param("fmt", c_str_type)},
        .is_var_args = true,
        .return_type = dsl.ident("c_int"),
    }, .fn_proto_simple, 1, "extern \"c\" fn printf(fmt: [*:0]const u8, ...) c_int;");
    try run(.priv_fn, "variadic", .{
        .modifier = c_ext,
        .is_var_args = true,
    }, .fn_proto_simple, 0, "extern \"c\" fn variadic(...) void;");
    try run(.anon, "Handler", sig(&.{anon_u32}, .c_conv), .fn_proto_one, 1, "pub const " ++
        "Handler = fn (u32) callconv(.c) void;");
    try run(.anon, "Handler", sig(&.{ anon_u32, anon_u32 }, .c_conv), .fn_proto, 2, "pub " ++
        "const Handler = fn (u32, u32) callconv(.c) void;");
    try run(.anon_ptr, "PrintfPtr", .{
        .parameters = &.{param(null, c_str_type)},
        .is_var_args = true,
        .calling_convention = callconv_c,
        .return_type = dsl.ident("c_int"),
    }, .fn_proto_one, 1, "pub const PrintfPtr = *const fn ([*:0]const u8, ...) " ++
        "callconv(.c) c_int;");
}

test "invalid parameter specifications fail pre-write across all function and struct emitters" {
    var mutated_params = [_]Param{param("value", u32_ty)};
    const trailing = [_]Param{
        param("first", u32_ty),
        param("second", bool_ty),
        anyParam(null, .none),
    };
    const cases = [_]struct { FnDecl, []const u8, []const u8 }{
        .{
            .{ .parameters = &mutated_params },
            "parameters[0]",
            "member(\"bad\") -> parameters[0]",
        },
        .{
            .{ .parameters = &.{anyParam(null, .none)} },
            "parameters[0]",
            "member(\"bad\") -> parameters[0]",
        },
        .{
            .{ .parameters = &.{param(null, u32_ty)} },
            "parameters[0]",
            "member(\"bad\") -> parameters[0]",
        },
        .{ .{ .parameters = &trailing }, "parameters[2]", "member(\"bad\") -> parameters[2]" },
    };
    mutated_params[0].name = null;
    for (cases) |case| {
        try expectNamedHeaderRejected(&case[0], error.MissingParameterName, case[1], case[2]);
    }
}

test "mid-emission parameter mutation fails closed with ParameterCountMismatch" {
    const alloc = testing.allocator;
    const MutatingType = struct {
        target: *Param,
        replacement: Param,
        pub fn emitType(self: *const @This(), mem: Allocator, ctx: *AstContext) !Ast.Node.Index {
            self.target.* = self.replacement;
            return ctx.emitChild(mem, .node, u32_ty);
        }
    };
    const first_param = param("first", u32_ty);
    const second_bool = param("second", bool_ty);
    const second_any = anyParam("second", .none);
    const third_any = anyParam("third", .none);
    const cases = [_]struct { []const Param, usize, Param }{
        .{ &.{ first_param, second_any }, 1, second_bool },
        .{ &.{ first_param, second_bool, third_any }, 2, param("third", bool_ty) },
        .{ &.{ first_param, second_bool }, 1, second_any },
        .{ &.{ first_param, param("second", u32_ty), param("third", bool_ty) }, 2, third_any },
    };
    for (cases, 0..) |case, idx| {
        for ([_]bool{ false, true }) |as_type_decl| {
            errdefer std.debug.print("mutation case #{d} as_type={}\n", .{ idx, as_type_decl });
            var params_buf: [3]Param = undefined;
            @memcpy(params_buf[0..case[0].len], case[0]);
            const mutator: MutatingType = .{
                .target = &params_buf[case[1]],
                .replacement = case[2],
            };
            params_buf[0].type_spec = .{ .explicit = Expr.fromType(&mutator) };
            const func_decl: FnDecl = .{ .parameters = params_buf[0..case[0].len] };

            var checked = try AstContext.init(alloc);
            defer checked.deinit(alloc);
            const alias: Decl = .{ .value = Expr.fromType(&func_decl) };
            const result = if (as_type_decl)
                checked.emitChecked(alloc, alias, "Mutated", .public)
            else
                checked.emitChecked(alloc, &func_decl, "mutated", .public);
            try testing.expectError(error.ParameterCountMismatch, result);
            try testing.expectEqual(AstContext.LifecycleState.failed, checked.state);
            try testing.expectError(error.InvalidLifecycle, checked.finishOwned(alloc));
        }
    }
}

test "modifier, extern body, library, and function_type clause errors report exact diagnostics" {
    const alloc = testing.allocator;

    // 1. inline + callconv and extern + !T report exact diagnostic slot paths.
    try expectNamedHeaderRejected(
        &.{ .modifier = .@"inline", .calling_convention = callconv_c },
        error.InvalidFunctionModifier,
        "calling_convention",
        "member(\"bad\") -> calling_convention",
    );
    const extern_mods = [_]FnDecl.Modifier{ .{ .@"extern" = null }, .{ .@"extern" = "\"c\"" } };
    for (extern_mods) |modifier| {
        try expectNamedHeaderRejected(
            &.{ .modifier = modifier, .inferred_error_set = true },
            error.InvalidFunctionModifier,
            "inferred_error_set",
            "member(\"bad\") -> inferred_error_set",
        );
    }

    // 2. extern with non-empty or labeled body -> UnexpectedFunctionBody across emitters.
    var builder = zast.Builder.init(alloc);
    defer builder.deinit();
    const builder_ret = try builder.stmtReturn(null);
    const bad_bodies = [_]Block{
        .{ .statements = &.{retStmt(null)} },
        .{ .label = "body_blk", .statements = &.{} },
    };
    for (extern_mods) |modifier| {
        const built_bad = try builder.create(FnDecl, .{
            .modifier = modifier,
            .body = .{ .statements = &.{builder_ret} },
        });
        try helpers.expectCheckedRejected(built_bad, "bad", error.UnexpectedFunctionBody);
        for (bad_bodies) |bad_body| {
            try expectNamedHeaderRejected(
                &.{ .modifier = modifier, .body = bad_body },
                error.UnexpectedFunctionBody,
                "body",
                "member(\"bad\") -> body",
            );
        }
    }

    // 2b. Non-extern named functions reject labeled bodies (Zig grammar requires unlabeled `{}`).
    for ([_]FnDecl.Modifier{ .none, .@"inline", .@"noinline", .@"export" }) |modifier| {
        const labeled_fn: FnDecl = .{
            .modifier = modifier,
            .body = .{ .label = "body_blk", .statements = &.{retStmt(null)} },
        };
        const labeled_struct = structOf(&.{fnMem("bad", &labeled_fn, .private)});
        try helpers.expectRejectedBoth(
            .{ .function = &labeled_fn },
            &labeled_fn,
            "bad",
            error.InvalidDeclaration,
            .invalid_descriptor,
            "body.label",
        );
        try helpers.expectValidationRejected(
            .{ .container = &labeled_struct },
            error.InvalidDeclaration,
            .invalid_descriptor,
            "member(\"bad\") -> body.label",
        );
    }

    // 3. Malformed, empty, or NUL-containing extern library names -> InvalidLiteral everywhere.
    const bad_quoted_libs = [_][]const u8{
        "c", "", "\"unterminated", "\"\"", "\"a\\x00\"", "\"\\u{0}\"",
    };
    for (bad_quoted_libs) |bad_lib| {
        errdefer std.debug.print("bad extern lib: {s}\n", .{bad_lib});
        const bad_extern: FnDecl = .{ .modifier = .{ .@"extern" = bad_lib } };
        const bad_struct = structOf(&.{fnMem("native", &bad_extern, .private)});
        try helpers.expectRejectedBoth(
            .{ .function = &bad_extern },
            &bad_extern,
            "native",
            error.InvalidLiteral,
            .invalid_literal,
            "modifier.extern",
        );
        try helpers.expectValidationRejected(
            .{ .container = &bad_struct },
            error.InvalidLiteral,
            .invalid_literal,
            "member(\"native\") -> modifier.extern",
        );
        try testing.expectError(
            error.InvalidLiteral,
            builder.make(Container.Member, fnMem("native", &bad_extern, .public)),
        );
        try testing.expectError(error.InvalidLiteral, builder.create(FnDecl, bad_extern));
    }

    // 4. Anonymous function_type rejects doc_comment, modifier, align, addrspace, linksection, !T.
    const fn_type_cases = [_]struct { []const u8, FnDecl }{
        .{ "doc_comment", .{ .doc_comment = "not allowed on fn type" } },
        .{ "modifier", .{ .modifier = .@"inline" } },
        .{ "alignment", .{ .alignment = align_16 } },
        .{ "addrspace", .{ .@"addrspace" = space_generic } },
        .{ "linksection", .{ .@"linksection" = dsl.strLit("\".text\"") } },
        .{ "inferred_error_set", .{ .inferred_error_set = true } },
    };
    for (fn_type_cases) |case| {
        errdefer std.debug.print("anon function_type rejection slot: {s}\n", .{case[0]});
        var decl_buf: [48]u8 = undefined;
        var checked_buf: [80]u8 = undefined;
        const decl_path = try std.fmt.bufPrint(&decl_buf, "value -> {s}", .{case[0]});
        const checked_path = try std.fmt.bufPrint(
            &checked_buf,
            "declaration(\"BadFnType\") -> value -> {s}",
            .{case[0]},
        );
        const fn_expr: Expr = .{ .function_type = &case[1] };
        const alias: Decl = .{ .value = fn_expr };
        try helpers.expectValidationRejected(
            .{ .expression = &fn_expr },
            error.InvalidFunctionModifier,
            .invalid_descriptor,
            case[0],
        );
        try helpers.expectValidationRejected(
            .{ .declaration = &alias },
            error.InvalidFunctionModifier,
            .invalid_descriptor,
            decl_path,
        );
        try helpers.expectCheckedRejectedNamed(
            alias,
            "BadFnType",
            .{},
            error.InvalidFunctionModifier,
            .invalid_descriptor,
            checked_path,
        );
        var raw_ctx = try AstContext.init(alloc);
        defer raw_ctx.deinit(alloc);
        try testing.expectError(
            error.InvalidFunctionModifier,
            raw_ctx.emitChild(alloc, .type_expr, &case[1]),
        );
        try helpers.expectUntouchedContext(&raw_ctx);
    }
}

fn expectRejectedMatrixCase(alloc: Allocator, is_named: bool, decl: *const FnDecl) !void {
    const err = error.InvalidFunctionModifier;
    var raw_ctx = try AstContext.init(alloc);
    defer raw_ctx.deinit(alloc);
    if (is_named) {
        const item = .{ .descriptor = decl, .name = "target", .visibility = .public };
        const unchk = helpers.emitUncheckedDecl(alloc, &raw_ctx, decl, "target", .public);
        try testing.expectError(err, unchk);
        try testing.expectError(err, raw_ctx.emitChild(alloc, .member, item));
    } else {
        try testing.expectError(err, raw_ctx.emitChild(alloc, .type_expr, decl));
    }
    try helpers.expectUntouchedContext(&raw_ctx);
    const fn_expr = Expr.fromType(decl);
    const target: zast.Validation.Target = if (is_named)
        .{ .function = decl }
    else
        .{ .expression = &fn_expr };
    try testing.expectError(err, zast.Validation.validate(alloc, target, .{}, null));
    if (is_named) {
        try helpers.expectCheckedRejected(decl, "target", err);
    } else {
        try helpers.expectCheckedRejected(Decl{ .value = fn_expr }, "Target", err);
    }
}

test "modifier, !T, align, addrspace, linksection, and callconv matrix matches Zig AstGen" {
    const alloc = testing.allocator;
    const section_text = dsl.strLit("\".text\"");
    const unnamed_param = [_]Param{param(null, u32_ty)};
    const modifiers = [_]struct { FnDecl.Modifier, []const u8 }{
        .{ .none, "" },
        .{ .@"inline", "inline " },
        .{ .@"noinline", "noinline " },
        .{ .@"export", "export " },
        .{ .{ .@"extern" = null }, "extern " },
        .{ .{ .@"extern" = "\"c\"" }, "extern \"c\" " },
    };

    var builder = zast.Builder.init(alloc);
    defer builder.deinit();
    var accepted: usize = 0;
    var rejected: usize = 0;

    for (modifiers) |entry| {
        const is_extern = entry[0] == .@"extern";
        for (0..64) |bits| {
            const is_named = (bits & 1) != 0;
            const inferred_err = (bits & 2) != 0;
            const has_align = (bits & 4) != 0;
            const has_addrspace = (bits & 8) != 0;
            const has_linksection = (bits & 16) != 0;
            const has_callconv = (bits & 32) != 0;

            const clauses = .{
                if (has_align) "align(16) " else "",
                if (has_addrspace) "addrspace(.generic) " else "",
                if (has_linksection) "linksection(\".text\") " else "",
                if (has_callconv) "callconv(.c) " else "",
                if (inferred_err) "!" else "",
            };
            const oracle_source = if (is_named)
                try std.fmt.allocPrintSentinel(
                    alloc,
                    "pub {s}fn target(value: u32) {s}{s}{s}{s}{s}u32{s}",
                    .{entry[1]} ++ clauses ++ .{if (is_extern) ";" else " { return value; }"},
                    0,
                )
            else
                try std.fmt.allocPrintSentinel(
                    alloc,
                    "pub const Target = {s}fn (u32) {s}{s}{s}{s}{s}u32;",
                    .{entry[1]} ++ clauses,
                    0,
                );
            defer alloc.free(oracle_source);
            errdefer std.debug.print("AstGen matrix mismatch: {s}\n", .{oracle_source});

            var parsed = try Ast.parse(alloc, oracle_source, .{ .mode = .zig });
            defer parsed.deinit(alloc);
            const zig_accepts = parsed.errors.len == 0 and astgen_blk: {
                var zir = try std.zig.AstGen.generate(alloc, parsed);
                defer zir.deinit(alloc);
                break :astgen_blk !zir.hasCompileErrors();
            };

            const decl: FnDecl = .{
                .modifier = entry[0],
                .parameters = if (is_named) &value_param else &unnamed_param,
                .return_type = u32_ty,
                .inferred_error_set = inferred_err,
                .alignment = if (has_align) align_16 else null,
                .@"addrspace" = if (has_addrspace) space_generic else null,
                .@"linksection" = if (has_linksection) section_text else null,
                .calling_convention = if (has_callconv) callconv_c else null,
                .body = if (is_named and !is_extern) return_value_body else .{},
            };

            if (zig_accepts) {
                accepted += 1;
                const alias: Decl = .{ .value = Expr.fromType(&decl) };
                var owned = if (is_named)
                    try helpers.emitOwnedDeclaration(alloc, &decl, "target", .public)
                else
                    try helpers.emitOwnedDeclaration(alloc, alias, "Target", .public);
                defer owned.deinit(alloc);
                try helpers.expectConstructedAst(alloc, &owned.tree, oracle_source);
                try helpers.expectAstGenCleanTree(alloc, owned.tree);
                try helpers.expectAstGenClean(alloc, oracle_source);
                if (is_named) {
                    _ = builder.reset(.retain_capacity);
                    _ = try builder.create(FnDecl, decl);
                }
            } else {
                rejected += 1;
                try expectRejectedMatrixCase(alloc, is_named, &decl);
            }
        }
    }

    try testing.expectEqual(@as(usize, 146), accepted);
    try testing.expectEqual(@as(usize, 238), rejected);
}

test "Builder constructs functions with extern libraries, noalias, !T, align, and callconv" {
    var bld = zast.Builder.init(testing.allocator);
    defer bld.deinit();

    const elem_id = Expr.ident("T");
    const word_id = Expr.ident("u32");
    const arr_ty = try bld.array(4, elem_id);
    const src_first = try bld.index(try bld.deref(Expr.ident("src")), 0);
    const inline_fn = try bld.func(&.{
        try bld.param("T", Expr.ident("type"), .{ .qualifier = .@"comptime" }),
        try bld.param("src", try bld.ptr(arr_ty, .{ .is_const = true }), .{
            .qualifier = .@"noalias",
        }),
        try bld.param("dst", try bld.ptr(arr_ty, .{}), .{ .qualifier = .@"noalias" }),
    }, elem_id, .{try bld.stmtReturn(src_first)}, .{
        .modifier = .@"inline",
        .inferred_error_set = true,
        .alignment = Expr.intPtr(16),
    });
    try helpers.expectRenderedNamed(
        inline_fn,
        "readLane",
        .public,
        "pub inline fn readLane(comptime T: type, noalias src: *const [4]T, " ++
            "noalias dst: *[4]T) align(16) !T { return src.*[0]; }",
    );

    // Quoted library name from builder.string(raw) is copied independently of caller stack memory.
    var raw_lib = [_]u8{'c'};
    const quoted_lib = (try bld.string(&raw_lib)).string_literal;
    raw_lib[0] = 'z';
    const extern_fn = try bld.create(FnDecl, .{
        .modifier = .{ .@"extern" = quoted_lib },
        .parameters = &.{ param("count", word_id), param("mask", word_id) },
        .return_type = word_id,
        .alignment = (try bld.uint(16)).*,
        .calling_convention = (try bld.enumLit("c")).*,
    });
    try expectProto(
        .pub_fn,
        "cMix",
        extern_fn.*,
        .fn_proto,
        2,
        "pub extern \"c\" fn cMix(count: u32, mask: u32) align(16) callconv(.c) u32;",
    );

    // Arbitrary raw library names with special characters work cleanly via builder.string(...).
    const special_extern = try bld.create(FnDecl, .{
        .modifier = .{ .@"extern" = (try bld.string("my\"lib")).string_literal },
    });
    try helpers.expectRenderedNamed(
        special_extern,
        "specialMix",
        .public,
        "pub extern \"my\\\"lib\" fn specialMix() void;",
    );

    // Arena-owned extern FunctionDeclaration also round-trips cleanly through Builder.create.
    const holder_spec = structOf(&.{fnMem("cMix", extern_fn, .public)});
    const extern_holder = try bld.create(Container, holder_spec);
    try helpers.expectRenderedNamed(
        extern_holder,
        "Native",
        .public,
        "pub const Native = struct { " ++
            "pub extern \"c\" fn cMix(count: u32, mask: u32) align(16) callconv(.c) u32; };",
    );

    const bare_extern = try bld.create(FnDecl, .{
        .modifier = .{ .@"extern" = null },
        .calling_convention = (try bld.enumLit("inline")).*,
    });
    try expectProto(
        .priv_fn,
        "barrier",
        bare_extern.*,
        .fn_proto_one,
        0,
        "extern fn barrier() callconv(.@\"inline\") void;",
    );
}

test "compiled generic anytype smoke functions execute accurately at runtime" {
    try testing.expectEqual(@as(u64, 42), generated_smoke.genericCast(u64, @as(u32, 42)));
    try testing.expectEqual(@as(i64, -7), generated_smoke.genericCast(i64, @as(i16, -7)));
    try testing.expectEqual(@as(u64, 42), generated_smoke.comptimeAnyAdd(10, @as(u32, 32)));

    const Reader = struct {
        values: []const u64,
        pub fn get(self: @This(), index: usize) u64 {
            return self.values[index] * 2;
        }
    };
    const reader: Reader = .{ .values = &.{ 1, 3, 5, 7 } };
    var out = [_]u64{ 0, 0, 0, 0 };
    generated_smoke.fillFromReader(u64, reader, &out, @as(u64, 5));
    try testing.expectEqualSlices(u64, &.{ 7, 11, 15, 19 }, &out);
}

fn functionBlockOomScenario(alloc: Allocator) !void {
    const parameters = [_]Param{
        param("value", u32_ty),
        qualParam("_", .@"comptime", bool_ty),
        param("_", void_ty),
    };
    const decode_call = comptime callExpr(dsl.ident("decode"), &.{
        dsl.ident("value"),
        dsl.zero,
        dsl.one,
    });
    const inner: Block = .{ .statements = &.{
        .{ .declaration = .{
            .name = "first",
            .declaration = .{ .kind = .variable, .value = dsl.ident("value") },
        } },
        setStmt(dsl.ident("first"), comptime unr(.@"try", decode_call)),
        constDecl("second", null, dsl.ident("first")),
        retStmt(dsl.ident("second")),
    } };
    const decl: FnDecl = .{
        .parameters = &parameters,
        .return_type = u32_ty,
        .body = .{ .statements = &.{.{ .expression = .{ .block = &inner } }} },
    };
    try helpers.renderAndFree(alloc, &decl, "identity", .public);
    try helpers.renderAndFree(alloc, FunctionType{ .declaration = &decl }, "Callback", .public);
}

fn genericOomScenario(alloc: Allocator) !void {
    const simple_any: FnDecl = .{ .parameters = &.{anyParam("value", .@"comptime")} };
    const multi_mixed: FnDecl = .{
        .parameters = &.{
            qualParam("Elem", .@"comptime", type_ty),
            anyParam("reader", .none),
            param("out", elem_slice),
            anyParam("extra", .none),
        },
        .return_type = elem_ty,
    };
    try helpers.renderAndFree(alloc, &simple_any, "simpleAny", .public);
    try helpers.renderAndFree(alloc, &multi_mixed, "multiMixed", .public);
    const alias: Decl = .{ .value = Expr.fromType(&multi_mixed) };
    try helpers.renderAndFree(alloc, alias, "MultiType", .public);
}

fn modifierBuilderOomScenario(alloc: Allocator) !void {
    var bld = zast.Builder.init(alloc);
    defer bld.deinit();

    const word_id = Expr.ident("u32");
    const ptr_ty = try bld.ptr(word_id, .{ .is_const = true });
    const sum_expr = try bld.binary(
        .add_wrap,
        try bld.deref(Expr.ident("src")),
        Expr.ident("scale"),
    );
    const inline_fn = try bld.func(&.{
        try bld.param("src", ptr_ty, .{ .qualifier = .@"noalias" }),
        try bld.param("scale", word_id, .{}),
    }, word_id, .{try bld.stmtReturn(sum_expr)}, .{
        .modifier = .@"inline",
        .inferred_error_set = true,
        .alignment = Expr.intPtr(16),
    });
    const extern_fn = try bld.func(&.{try bld.param("value", word_id, .{})}, word_id, &.{}, .{
        .modifier = .{ .@"extern" = "\"c\"" },
        .alignment = Expr.intPtr(16),
        .calling_convention = try bld.enumLit("c"),
    });
    try helpers.renderAndFree(alloc, inline_fn, "step", .public);
    try helpers.renderAndFree(alloc, extern_fn, "nativeStep", .public);
}

test "function and block emission clean up allocation failures" {
    try helpers.checkAllocationFailures(functionBlockOomScenario, .{});
}

test "generic anytype emission cleans up on every allocation failure" {
    try helpers.checkAllocationFailures(genericOomScenario, .{});
}

test "Builder and modified function emission clean up allocation failures" {
    try helpers.checkAllocationFailures(modifierBuilderOomScenario, .{});
}
