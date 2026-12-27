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
const zast = @import("zast");
const generated_smoke = @import("generated_smoke");
const dsl = @import("dsl.zig");
const helpers = @import("helpers.zig");

const Allocator = std.mem.Allocator;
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
const constDecl = dsl.constDecl;
const setStmt = dsl.setStmt;
const retStmt = dsl.retStmt;
const structOf = dsl.structOf;
const u32_ty = Expr.ident("u32");
const u8_ty = Expr.ident("u8");
const bool_ty = Expr.ident("bool");
const void_ty = Expr.ident("void");
const type_ty = Expr.ident("type");
const elem_ty = Expr.ident("Elem");
const align_16 = Expr.intPtr(16);
const space_generic = Expr.tagPtr("generic");
const section_hot = Expr.strPtr(".text.hot");
const callconv_c = Expr.tagPtr("c");
const callconv_inline = Expr.tagPtr("@\"inline\"");
const elem_array_ptr = dsl.singlePtr(dsl.arrType(Expr.int(9), elem_ty, null), true);
const elem_slice = dsl.sliceType(elem_ty, false, null);
const c_str_type = dsl.ptrType(.{
    .kind = .{ .many = Expr.intPtr(0) },
    .child_type = Expr.identPtr("u8"),
    .is_const = true,
});
const value_param = [_]Param{param("value", u32_ty)};
const return_value_body: Block = .{ .statements = &.{retStmt(Expr.ident("value"))} };
const FunctionType = helpers.AnonTypeEmitter(FnDecl);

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
        if (expected.name) |name|
            try testing.expectEqualStrings(name, tree.tokenSlice(item.name_token.?))
        else
            try testing.expect(item.name_token == null);
        const want_qual: ?Token.Tag = switch (expected.qualifier) {
            .none => null,
            .@"comptime" => .keyword_comptime,
            .@"noalias" => .keyword_noalias,
        };
        const got_qual = if (item.comptime_noalias) |tok| tree.tokenTag(tok) else null;
        try testing.expectEqual(want_qual, got_qual);
        const got_any = if (item.anytype_ellipsis3) |tok| tree.tokenTag(tok) else null;
        const is_any = expected.type_spec == .@"anytype";
        try testing.expectEqual(if (is_any) Token.Tag.keyword_anytype else null, got_any);
        try testing.expectEqual(!is_any, item.type_expr != null);
    }
    if (expected_var_args) {
        const var_param = iter.next() orelse return error.TestUnexpectedResult;
        try testing.expect(var_param.name_token == null and var_param.comptime_noalias == null);
        try testing.expectEqual(Token.Tag.ellipsis3, tree.tokenTag(var_param.anytype_ellipsis3.?));
        try testing.expect(var_param.type_expr == null);
    }
    try testing.expect(iter.next() == null);
}

fn expectProtoAlloc(
    alloc: Allocator,
    mode: ProtoMode,
    name: []const u8,
    decl: FnDecl,
    tag: Ast.Node.Tag,
    typed_len: usize,
    expected_source: [:0]const u8,
) !void {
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

fn expectProto(
    mode: ProtoMode,
    name: []const u8,
    decl: FnDecl,
    tag: Ast.Node.Tag,
    typed_len: usize,
    expected_source: [:0]const u8,
) !void {
    errdefer std.debug.print("proto case ({s}): {s}\n", .{ @tagName(mode), expected_source });
    return expectProtoAlloc(testing.allocator, mode, name, decl, tag, typed_len, expected_source);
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
    const statements = [_]Stmt{retStmt(Expr.ident("changed"))};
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
    const value_ty = comptime Expr.ident("Value");
    const try_decode = comptime dsl.unr(.@"try", dsl.callExpr(Expr.ident("decode"), &.{value_ty}));
    const try_check = comptime dsl.unr(
        .@"try",
        dsl.callExpr(Expr.ident("check"), &.{Expr.ident("result")}),
    );
    const record_ty = comptime Expr.ident("Record");
    const field_id = comptime Expr.ident("field");

    const shl_val = comptime dsl.bin(.shl, Expr.ident("value"), Expr.ident("amount"));
    const shl_base = comptime dsl.bin(.shl, Expr.ident("base"), Expr.ident("amount"));
    const inner_nested: Block = .{ .statements = &.{
        constDecl("shifted", null, shl_base),
        constDecl("copied", null, Expr.ident("shifted")),
        retStmt(Expr.ident("copied")),
    } };
    const blk_42: Block = .{ .statements = &.{retStmt(Expr.int(42))} };

    const check = struct {
        fn run(name: []const u8, decl: FnDecl, want: [:0]const u8) !void {
            errdefer std.debug.print("Function body case: {s}\n", .{name});
            return helpers.expectRenderedNamed(&decl, name, .public, want);
        }
    }.run;
    try check("shift", .{
        .parameters = &.{ param("value", u32_ty), param("amount", Expr.ident("u5")) },
        .return_type = u32_ty,
        .body = .{ .statements = &.{retStmt(shl_val)} },
    }, "pub fn shift(value: u32, amount: u5) u32 { return value << amount; }");
    try check("identity", .{
        .parameters = &.{param("value", opt_const_u32)},
        .return_type = opt_const_u32,
        .body = return_value_body,
    }, "pub fn identity(value: ?*const u32) ?*const u32 { return value; }");
    try check("nested", .{
        .return_type = u32_ty,
        .body = .{ .statements = &.{
            constDecl("base", u32_ty, Expr.int(1)),
            constDecl("amount", Expr.ident("u5"), Expr.int(4)),
            .{ .expression = .{ .block = &inner_nested } },
        } },
    }, "pub fn nested() u32 { const base: u32 = 1; const amount: u5 = 4; " ++
        "{ const shifted = base << amount; const copied = shifted; return copied; } }");
    try check("nested", .{
        .return_type = u32_ty,
        .body = .{ .statements = &.{.{ .expression = .{ .block = &blk_42 } }} },
    }, "pub fn nested() u32 { { return 42; } }");
    try check("consume", .{
        .parameters = &.{param("nothing", void_ty)},
        .body = .{ .statements = &.{ .{ .expression = Expr.ident("nothing") }, retStmt(null) } },
    }, "pub fn consume(nothing: void) void { nothing; return; }");
    try check("read", .{
        .parameters = &.{qualParam("Value", .@"comptime", type_ty)},
        .return_type = dsl.errUnion(Expr.ident("anyerror"), value_ty),
        .body = .{ .statements = &.{
            .{ .declaration = .{
                .name = "result",
                .kind = .variable,
                .value = dsl.ref(try_decode),
            } },
            setStmt(Expr.ident("result"), try_decode),
            setStmt(Expr.ident("_"), try_decode),
            .{ .expression = try_check },
            retStmt(try_decode),
        } },
    }, "pub fn read(comptime Value: type) anyerror!Value { var result = try decode(Value); " ++
        "result = try decode(Value); _ = try decode(Value); try check(result); " ++
        "return try decode(Value); }");
    try check("setField", .{
        .parameters = &.{
            qualParam("Record", .@"comptime", type_ty),
            param("record", dsl.singlePtr(record_ty, false)),
            qualParam("field", .@"comptime", dsl.sliceType(u8_ty, true, null)),
            param("value", dsl.builtinCall("@FieldType", &.{ record_ty, field_id })),
        },
        .body = .{ .statements = &.{setStmt(
            dsl.builtinCall("@field", &.{ Expr.ident("record"), field_id }),
            Expr.ident("value"),
        )} },
    }, "pub fn setField(comptime Record: type, record: *Record, " ++
        "comptime field: []const u8, value: @FieldType(Record, field)) void { " ++
        "@field(record, field) = value; }");
    try functionBlockScenario(testing.allocator);
}

test "local declarations remain in their block and longer bodies use a member range" {
    const alloc = testing.allocator;
    const decl: FnDecl = .{
        .return_type = u32_ty,
        .body = .{ .statements = &.{
            constDecl("first", u32_ty, Expr.int(42)),
            constDecl("second", null, Expr.ident("first")),
            constDecl("third", null, Expr.ident("second")),
            retStmt(Expr.ident("third")),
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
    const decode_call = comptime dsl.callExpr(Expr.ident("decode"), &.{});
    const unwrapped = comptime dsl.unr(.@"try", decode_call);
    const cases = [_]struct { Expr, []const u8 }{
        .{ unwrapped, "try decode()" },
        .{ dsl.field(unwrapped, "value"), "(try decode()).value" },
        .{ dsl.callExpr(unwrapped, &.{}), "(try decode())()" },
        .{ dsl.unr(.negation, unwrapped), "-try decode()" },
        .{ dsl.unr(.@"try", dsl.bin(.shl, decode_call, Expr.int(1))), "try (decode() << 1)" },
        .{ dsl.unr(.@"try", unwrapped), "try try decode()" },
        .{ dsl.unr(.@"try", dsl.field(decode_call, "value")), "try decode().value" },
    };
    // Unresolved decode signatures deliberately exercise distinct parse shapes.
    for (cases) |case| {
        errdefer std.debug.print("try precedence case: {s}\n", .{case[1]});
        const decl: FnDecl = .{
            .return_type = comptime dsl.errUnion(Expr.ident("anyerror"), u32_ty),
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
    const decode_call = comptime dsl.callExpr(Expr.ident("decode"), &.{
        Expr.ident("first"),
        Expr.ident("second"),
        Expr.ident("third"),
    });
    const assignment = setStmt(
        dsl.field(Expr.ident("builder"), "force_defaults"),
        comptime dsl.unr(.@"try", decode_call),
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
        .{ .assignment = .{ .target = invalid_expr, .value = Expr.int(0) } },
        .{ .assignment = .{
            .target = Expr.ident("result"),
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

    const shifted_ans = comptime dsl.bin(
        .shl,
        dsl.field(Expr.ident("self"), "answer"),
        Expr.ident("amount"),
    );
    const method: FnDecl = .{
        .parameters = &.{
            param("self", dsl.singlePtr(Expr.ident("Reading"), true)),
            param("amount", Expr.ident("u5")),
        },
        .return_type = u32_ty,
        .body = .{ .statements = &.{
            constDecl("shifted", null, shifted_ans),
            constDecl("result", null, Expr.ident("shifted")),
            retStmt(Expr.ident("result")),
        } },
    };
    const structure = structOf(&.{
        dsl.fieldMem("answer", u32_ty, Expr.int(65)),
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
    const run = struct {
        fn check(decl: FnDecl, tag: Ast.Node.Tag, len: usize, want: [:0]const u8) !void {
            return expectProto(.pub_fn, "run", decl, tag, len, want);
        }
    }.check;
    try run(.{ .parameters = &.{anyParam("value", .none)} }, .fn_proto_simple, 0, "pub fn " ++
        "run(value: anytype) void {}");
    const two_any = [_]Param{ anyParam("first", .none), anyParam("second", .none) };
    try run(.{ .parameters = &two_any }, .fn_proto_simple, 0, "pub fn " ++
        "run(first: anytype, second: anytype) void {}");
    const comp_any = [_]Param{anyParam("value", .@"comptime")};
    try run(.{ .parameters = &comp_any }, .fn_proto_simple, 0, "pub fn " ++
        "run(comptime value: anytype) void {}");
    try run(.{
        .parameters = &.{
            qualParam("Elem", .@"comptime", type_ty),
            anyParam("trace", .none),
            anyParam("out", .none),
        },
        .return_type = elem_ty,
    }, .fn_proto_simple, 1, "pub fn run(comptime Elem: type, trace: anytype, " ++
        "out: anytype) Elem {}");
    try run(.{ .parameters = &.{
        anyParam("first", .none),
        param("count", u32_ty),
        anyParam("third", .none),
        param("flag", bool_ty),
    } }, .fn_proto_multi, 2, "pub fn run(first: anytype, count: u32, " ++
        "third: anytype, flag: bool) void {}");
    try run(.{
        .parameters = &.{
            qualParam("Elem", .@"comptime", type_ty),
            param("items", elem_array_ptr),
            anyParam("collector", .none),
            param("out", elem_slice),
        },
        .return_type = elem_ty,
    }, .fn_proto_multi, 3, "pub fn run(comptime Elem: type, items: *const [9]Elem, " ++
        "collector: anytype, out: []Elem) Elem {}");
    try genericScenario(testing.allocator);
}

test "emitType, nested prototypes, and struct methods preserve sparse anytype layouts" {
    const anon = struct {
        fn check(params: []const Param, tag: Ast.Node.Tag, len: usize, want: [:0]const u8) !void {
            return expectProto(.anon, "Proto", .{ .parameters = params }, tag, len, want);
        }
    }.check;
    try anon(&.{anyParam(null, .none)}, .fn_proto_simple, 0, "pub const " ++
        "Proto = fn (anytype) void;");
    try anon(&.{anyParam(null, .@"comptime")}, .fn_proto_simple, 0, "pub const " ++
        "Proto = fn (comptime anytype) void;");
    try anon(&.{ anyParam(null, .none), param(null, u32_ty) }, .fn_proto_simple, 1, "pub const " ++
        "Proto = fn (anytype, u32) void;");
    try anon(&.{
        anyParam("first", .none),
        param(null, u32_ty),
        anyParam("second", .@"comptime"),
        param(null, bool_ty),
    }, .fn_proto_multi, 2, "pub const Proto = fn (first: anytype, u32, " ++
        "comptime second: anytype, bool) void;");

    // Nested multi-parameter function type inside a multi-parameter function with anytype.
    const inner_sig: FnDecl = .{ .parameters = &.{ param(null, u32_ty), param(null, bool_ty) } };
    const nested_decl: FnDecl = .{ .parameters = &.{
        param("callback", Expr.fromType(&inner_sig)),
        anyParam("ctx", .none),
        param("out", elem_slice),
    } };
    try expectProto(.pub_fn, "run", nested_decl, .fn_proto_multi, 2, "pub fn run(callback: " ++
        "fn (u32, bool) void, ctx: anytype, out: []Elem) void {}");

    // Struct methods compose anytype parameters with explicit self receivers.
    const method: FnDecl = .{
        .parameters = &.{
            param("self", dsl.singlePtr(Expr.ident("Runner"), true)),
            anyParam("input", .none),
        },
        .body = .{ .statements = &.{
            setStmt(Expr.ident("_"), Expr.ident("self")),
            setStmt(Expr.ident("_"), Expr.ident("input")),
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

    for ([_]struct { ProtoMode, FnDecl, [:0]const u8 }{
        .{ .pub_fn, inline_fn, "pub inline fn target(value: u32) u32 { return value; }" },
        .{ .pub_fn, noinline_fn, "pub noinline fn target(value: u32) u32 { return value; }" },
        .{ .pub_fn, export_fn, "pub export fn target(value: u32) u32 { return value; }" },
        .{ .pub_fn, bare_extern, "pub extern fn target(value: u32) u32;" },
        .{ .priv_fn, c_extern, "extern \"c\" fn target(value: u32) u32;" },
    }) |case| try expectProto(case[0], "target", case[1], .fn_proto_simple, 1, case[2]);

    // Struct members: extern fn as final member must select .container_decl_trailing.
    const StructCase = struct { []const u8, Container, Ast.Node.Tag, []const usize, [:0]const u8 };
    for ([_]StructCase{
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
    }) |case| {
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
            .return_type = Expr.ident("T"),
            .inferred_error_set = true,
            .body = .{ .statements = &.{retStmt(Expr.int(0))} },
        },
        .fn_proto_multi,
        2,
        "pub inline fn combine(comptime T: type, noalias src: *const u32, " ++
            "noalias ctx: anytype) !T { return 0; }",
    );

    const explicit_fn: FnDecl = .{
        .parameters = &.{qualParam("dst", .@"noalias", mut_ptr)},
        .return_type = comptime dsl.errUnion(Expr.ident("Fault"), u32_ty),
        .body = .{ .statements = &.{retStmt(dsl.deref(Expr.ident("dst")))} },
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
    const ret_first: Block = .{ .statements = &.{retStmt(Expr.ident("first"))} };
    const all_txt = "align(16) addrspace(.generic) linksection(\".text.hot\") callconv(.c) ";
    const c_ext: FnDecl.Modifier = .{ .@"extern" = "\"c\"" };
    const ClauseMode = enum { aligned, c_conv, inl_al, inl_err, all };
    const sig = struct {
        fn build(params: []const Param, mode: ClauseMode) FnDecl {
            if (mode == .all) return .{
                .parameters = params,
                .alignment = align_16,
                .@"addrspace" = space_generic,
                .@"linksection" = section_hot,
                .calling_convention = callconv_c,
                .return_type = if (params.len == 0) void_ty else u32_ty,
                .body = if (params.len == 0) .{} else ret_first,
            };
            return .{
                .parameters = params,
                .alignment = if (mode != .c_conv) align_16 else null,
                .calling_convention = switch (mode) {
                    .c_conv => callconv_c,
                    .inl_al, .inl_err => callconv_inline,
                    else => null,
                },
                .inferred_error_set = mode == .inl_err,
            };
        }
    }.build;

    const step = struct {
        fn run(decl: FnDecl, tag: Ast.Node.Tag, len: usize, want: [:0]const u8) !void {
            return expectProto(.pub_fn, "step", decl, tag, len, want);
        }
    }.run;
    const run = expectProto;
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
    try step(sig(&sparse, .inl_al), .fn_proto_one, 1, "pub fn step(first: u32, " ++
        "extra: anytype) align(16) callconv(.@\"inline\") void {}");
    try step(sig(&two, .aligned), .fn_proto, 2, "pub fn step(first: u32, second: u32) " ++
        "align(16) void {}");
    try step(sig(&two, .c_conv), .fn_proto, 2, "pub fn step(first: u32, second: u32) " ++
        "callconv(.c) void {}");
    try step(sig(&three, .inl_err), .fn_proto, 3, "pub fn step(first: u32, second: u32, " ++
        "third: u32) align(16) callconv(.@\"inline\") !void {}");
    try run(.pub_fn, "zeroFn", sig(&.{}, .all), .fn_proto_one, 0, "pub fn " ++
        "zeroFn() " ++ all_txt ++ "void {}");
    try run(.pub_fn, "oneFn", sig(&one, .all), .fn_proto_one, 1, "pub fn " ++
        "oneFn(first: u32) " ++ all_txt ++ "u32 { return first; }");
    try run(.pub_fn, "twoFn", sig(&two, .all), .fn_proto, 2, "pub fn " ++
        "twoFn(first: u32, second: u32) " ++ all_txt ++ "u32 { return first; }");
    try run(.priv_fn, "inSpace", .{ .@"addrspace" = space_generic }, .fn_proto_one, 0, "fn " ++
        "inSpace() addrspace(.generic) void {}");
    try run(.priv_fn, "hotFn", .{ .@"linksection" = section_hot }, .fn_proto_one, 0, "fn " ++
        "hotFn() linksection(\".text.hot\") void {}");
    try run(.priv_fn, "printf", .{
        .modifier = c_ext,
        .parameters = &.{param("fmt", c_str_type)},
        .is_var_args = true,
        .return_type = Expr.ident("c_int"),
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
        .return_type = Expr.ident("c_int"),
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
    const extern_mods = [_]FnDecl.Modifier{ .{ .@"extern" = null }, .{ .@"extern" = "\"c\"" } };
    const ret_body: Block = .{ .statements = &.{retStmt(null)} };
    const labeled_empty: Block = .{ .label = "body_blk", .statements = &.{} };
    const labeled_ret: Block = .{ .label = "body_blk", .statements = &.{retStmt(null)} };

    // 1, 2 & 2b. Header/modifier/body rejections across all named and member emitters.
    try expectNamedHeaderRejected(
        &.{ .modifier = .@"inline", .calling_convention = callconv_c },
        error.InvalidFunctionModifier,
        "calling_convention",
        "member(\"bad\") -> calling_convention",
    );
    var builder = zast.Builder.init(alloc);
    defer builder.deinit();
    const builder_ret = try builder.stmtReturn(null);
    for (extern_mods) |modifier| {
        try expectNamedHeaderRejected(
            &.{ .modifier = modifier, .inferred_error_set = true },
            error.InvalidFunctionModifier,
            "inferred_error_set",
            "member(\"bad\") -> inferred_error_set",
        );
        for ([_]Block{ ret_body, labeled_empty }) |bad_body| {
            try expectNamedHeaderRejected(
                &.{ .modifier = modifier, .body = bad_body },
                error.UnexpectedFunctionBody,
                "body",
                "member(\"bad\") -> body",
            );
        }
        const built_bad = try builder.create(FnDecl, .{
            .modifier = modifier,
            .body = .{ .statements = &.{builder_ret} },
        });
        try helpers.expectCheckedRejected(built_bad, "bad", error.UnexpectedFunctionBody);
    }
    for ([_]FnDecl.Modifier{ .none, .@"inline", .@"noinline", .@"export" }) |modifier| {
        try expectNamedHeaderRejected(
            &.{ .modifier = modifier, .body = labeled_ret },
            error.InvalidDeclaration,
            "body.label",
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
        .{ "linksection", .{ .@"linksection" = Expr.strPtr(".text") } },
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
        try helpers.expectChildRejected(.type_expr, &case[1], error.InvalidFunctionModifier);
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
    const section_text = Expr.strPtr(".text");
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
                if (is_named) {
                    try helpers.expectRenderedAstGen(
                        alloc,
                        &decl,
                        "target",
                        .public,
                        oracle_source,
                    );
                    _ = builder.reset(.retain_capacity);
                    _ = try builder.create(FnDecl, decl);
                } else {
                    const alias: Decl = .{ .value = Expr.fromType(&decl) };
                    try helpers.expectRenderedAstGen(
                        alloc,
                        alias,
                        "Target",
                        .public,
                        oracle_source,
                    );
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

fn modifierBuilderScenario(alloc: Allocator) !void {
    var bld = zast.Builder.init(alloc);
    defer bld.deinit();

    const elem_id = Expr.ident("T");
    const arr_ty = try bld.array(4, elem_id);
    const src_first = try bld.index(try bld.deref(Expr.ident("src")), 0);
    const inline_fn = try bld.func(&.{
        try bld.param("T", type_ty, .{ .qualifier = .@"comptime" }),
        try bld.param(
            "src",
            try bld.ptr(arr_ty, .{ .is_const = true }),
            .{ .qualifier = .@"noalias" },
        ),
        try bld.param("dst", try bld.ptr(arr_ty, .{}), .{ .qualifier = .@"noalias" }),
    }, elem_id, .{try bld.stmtReturn(src_first)}, .{
        .modifier = .@"inline",
        .inferred_error_set = true,
        .alignment = align_16,
    });
    try expectProtoAlloc(
        alloc,
        .pub_fn,
        "readLane",
        inline_fn.*,
        .fn_proto,
        3,
        "pub inline fn readLane(comptime T: type, noalias src: *const [4]T, " ++
            "noalias dst: *[4]T) align(16) !T { return src.*[0]; }",
    );

    // Quoted library name from builder.string(raw) is copied independently of caller stack memory.
    var raw_lib = [_]u8{'c'};
    const quoted_lib = (try bld.string(&raw_lib)).string_literal;
    raw_lib[0] = 'z';
    const extern_fn = try bld.create(FnDecl, .{
        .modifier = .{ .@"extern" = quoted_lib },
        .parameters = &.{ param("count", u32_ty), param("mask", u32_ty) },
        .return_type = u32_ty,
        .alignment = align_16,
        .calling_convention = callconv_c,
    });
    const special_extern = try bld.create(FnDecl, .{
        .modifier = .{ .@"extern" = (try bld.string("my\"lib")).string_literal },
    });
    const bare_extern = try bld.create(FnDecl, .{
        .modifier = .{ .@"extern" = null },
        .calling_convention = try bld.enumLit("inline"),
    });
    try expectProtoAlloc(alloc, .pub_fn, "cMix", extern_fn.*, .fn_proto, 2, "pub extern \"c\" " ++
        "fn cMix(count: u32, mask: u32) align(16) callconv(.c) u32;");
    const special_val = special_extern.*;
    try expectProtoAlloc(alloc, .pub_fn, "specialMix", special_val, .fn_proto_simple, 0, "pub " ++
        "extern \"my\\\"lib\" fn specialMix() void;");
    try expectProtoAlloc(alloc, .priv_fn, "barrier", bare_extern.*, .fn_proto_one, 0, "extern " ++
        "fn barrier() callconv(.@\"inline\") void;");
    const holder_spec = structOf(&.{fnMem("cMix", extern_fn, .public)});
    const extern_holder = try bld.create(Container, holder_spec);
    try helpers.expectRenderedAlloc(
        alloc,
        extern_holder,
        "Native",
        .public,
        "pub const Native = struct { " ++
            "pub extern \"c\" fn cMix(count: u32, mask: u32) align(16) callconv(.c) u32; };",
    );
}

test "Builder constructs functions with extern libraries, noalias, !T, align, and callconv" {
    try modifierBuilderScenario(testing.allocator);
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

fn functionBlockScenario(alloc: Allocator) !void {
    const parameters = [_]Param{
        param("value", u32_ty),
        qualParam("_", .@"comptime", bool_ty),
        param("_", void_ty),
    };
    const decode_call = comptime dsl.callExpr(Expr.ident("decode"), &.{
        Expr.ident("value"), Expr.int(0), Expr.int(1),
    });
    const inner: Block = .{ .statements = &.{
        .{ .declaration = .{
            .name = "first",
            .kind = .variable,
            .value = Expr.identPtr("value"),
        } },
        setStmt(Expr.ident("first"), comptime dsl.unr(.@"try", decode_call)),
        constDecl("second", null, Expr.ident("first")),
        retStmt(Expr.ident("second")),
    } };
    const decl: FnDecl = .{
        .parameters = &parameters,
        .return_type = u32_ty,
        .body = .{ .statements = &.{.{ .expression = .{ .block = &inner } }} },
    };
    try helpers.expectRenderedAlloc(alloc, &decl, "identity", .public, "pub fn identity(" ++
        "value: u32, comptime _: bool, _: void) u32 { { var first = value; " ++
        "first = try decode(value, 0, 1); const second = first; return second; } }");
    const callback_ty: FunctionType = .{ .declaration = &decl };
    try helpers.expectRenderedAlloc(alloc, callback_ty, "Callback", .public, "pub const " ++
        "Callback = fn (value: u32, comptime _: bool, _: void) u32;");
}

fn genericScenario(alloc: Allocator) !void {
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
    try helpers.expectRenderedAlloc(alloc, &simple_any, "simpleAny", .public, "pub fn " ++
        "simpleAny(comptime value: anytype) void {}");
    try helpers.expectRenderedAlloc(alloc, &multi_mixed, "multiMixed", .public, "pub fn " ++
        "multiMixed(comptime Elem: type, reader: anytype, out: []Elem, extra: anytype) Elem {}");
    const alias: Decl = .{ .value = Expr.fromType(&multi_mixed) };
    try helpers.expectRenderedAlloc(alloc, alias, "MultiType", .public, "pub const " ++
        "MultiType = fn (comptime Elem: type, reader: anytype, out: []Elem, extra: anytype) Elem;");
}

test "function and block emission clean up allocation failures" {
    try helpers.checkAllocationFailures(functionBlockScenario, .{});
}

test "generic anytype emission cleans up on every allocation failure" {
    try helpers.checkAllocationFailures(genericScenario, .{});
}

test "Builder and modified function emission clean up allocation failures" {
    try helpers.checkAllocationFailures(modifierBuilderScenario, .{});
}

test "unnamed parameter with labeled block or switch type is parenthesized" {
    const lbl_blk: Block = .{ .label = "lbl" };
    const lbl_blk_expr: Expr = .{ .block = &lbl_blk };
    const field_from_blk: Expr = .{ .postfix = .{
        .base = &lbl_blk_expr,
        .operation = .{ .field = "T" },
    } };
    const sw_prongs = [_]zast.ControlFlow.SwitchProng{
        .{ .items = null, .body = .{ .statement = &.{ .expression = Expr.ident("u8") } } },
    };
    const lbl_sw: zast.ControlFlow.Switch = .{
        .label = "sw",
        .condition = Expr.identPtr("a"),
        .prongs = &sw_prongs,
    };
    const lbl_sw_expr: Expr = .{ .@"switch" = &lbl_sw };

    const unnamed_blk: FnDecl = .{
        .parameters = &.{.{ .type_spec = .{ .explicit = lbl_blk_expr } }},
    };
    const unnamed_field: FnDecl = .{
        .parameters = &.{.{ .type_spec = .{ .explicit = field_from_blk } }},
    };
    const unnamed_sw: FnDecl = .{
        .parameters = &.{.{ .type_spec = .{ .explicit = lbl_sw_expr } }},
    };
    const named_blk: FnDecl = .{
        .parameters = &.{.{ .name = "arg", .type_spec = .{ .explicit = lbl_blk_expr } }},
    };

    try helpers.expectRenderedNamed(
        Decl{ .value = .{ .function_type = &unnamed_blk } },
        "T",
        .public,
        "pub const T = fn ((lbl: {})) void;",
    );
    try helpers.expectRenderedNamed(
        Decl{ .value = .{ .function_type = &unnamed_field } },
        "T",
        .public,
        "pub const T = fn ((lbl: {}.T)) void;",
    );
    try helpers.expectRenderedNamed(
        Decl{ .value = .{ .function_type = &unnamed_sw } },
        "T",
        .public,
        "pub const T = fn ((sw: switch (a) { else => u8, })) void;",
    );
    try helpers.expectRenderedNamed(
        Decl{ .value = .{ .function_type = &named_blk } },
        "T",
        .public,
        "pub const T = fn (arg: lbl: {}) void;",
    );
}
