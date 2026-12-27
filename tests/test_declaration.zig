//! Named declarations, qualifiers, doc comments, and `Declaration.Test` blocks.
//!
//! ## Coverage
//!
//! - Primitive and composed type expressions used as type aliases.
//! - Inferred and annotated `const`/`var` bindings with public/private visibility.
//! - Slice element constness, pointer mutability, and address-of initializers.
//! - `///` and `//!` doc comments across files, containers, declarations, fields,
//!   and functions, plus control-byte and scope rejections.
//! - `Declaration.Test` (`test`, `test "..."`, `test ident`) via root and child APIs.
//! - Full `Declaration` qualifiers (`export`, `extern ["lib"]`, `threadlocal`,
//!   `align`, `addrspace`, `linksection`) with exact `var_decl` node-tag parity.
//! - Allocation-failure cleanup during declaration, doc, and test emission.
//!
//! Expected source is parsed and formatted with `std.zig.Ast`, then compared
//! with generated output. These are syntax/render checks, not compilation tests.
//!
//! Run the component tests with the full suite from `zast/`:
//!
//! ```sh
//! zig build test
//! ```

const std = @import("std");
const zast = @import("zast");
const dsl = @import("dsl.zig");
const helpers = @import("helpers.zig");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const Ast = std.zig.Ast;
const AstContext = zast.AstContext;
const Container = zast.Container;
const Decl = zast.Declaration;
const Expr = zast.Expression;
const FnDecl = zast.FunctionDeclaration;

const const_byte_ptr = dsl.singlePtr(Expr.ident("u8"), true);
const readonly_bytes = dsl.sliceType(Expr.ident("u8"), true, null);
const ptr_u32 = dsl.singlePtr(Expr.ident("u32"), false);
const const_ptr_u32 = dsl.singlePtr(Expr.ident("u32"), true);
const hello_lit = Expr.str("hello");

fn varDecl(typ: ?Expr, val: ?Expr) Decl {
    return .{ .kind = .variable, .type_expression = typ, .value = val };
}

test "type aliases name primitive and composed type expressions" {
    const cases = [_]struct { []const u8, Expr, [:0]const u8 }{
        .{ "Count", Expr.ident("u32"), "pub const Count = u32;" },
        .{ "MaybeCount", dsl.optType(Expr.ident("u32")), "pub const MaybeCount = ?u32;" },
        .{ "BytePointer", const_byte_ptr, "pub const BytePointer = *const u8;" },
        .{ "Bytes", dsl.sliceType(Expr.ident("u8"), false, null), "pub const Bytes = []u8;" },
        .{ "ReadOnlyBytes", readonly_bytes, "pub const ReadOnlyBytes = []const u8;" },
        .{ "MaybeBytes", dsl.optType(readonly_bytes), "pub const MaybeBytes = ?[]const u8;" },
        .{
            "BytePointers",
            dsl.sliceType(const_byte_ptr, false, null),
            "pub const BytePointers = []*const u8;",
        },
    };
    for (cases) |case| {
        errdefer std.debug.print("Type alias case: {s}\n", .{case[0]});
        try helpers.expectRenderedNamed(Decl{ .value = case[1] }, case[0], .public, case[2]);
    }
}

test "const and var bindings cover inferred, annotated, slice, optional, and bool forms" {
    const u32_ty = Expr.ident("u32");
    const check = helpers.expectRenderedNamed;
    try check(Decl{ .value = Expr.int(42) }, "answer", .private, "const answer = 42;");
    try check(
        Decl{ .type_expression = u32_ty, .value = Expr.int(42) },
        "answer",
        .public,
        "pub const answer: u32 = 42;",
    );
    try check(varDecl(u32_ty, Expr.int(0)), "counter", .private, "var counter: u32 = 0;");
    const msg_const: Decl = .{ .type_expression = readonly_bytes, .value = hello_lit };
    try check(msg_const, "message", .private, "const message: []const u8 = \"hello\";");
    try check(varDecl(readonly_bytes, hello_lit), "message", .public, "" ++
        "pub var message: []const u8 = \"hello\";");
    try check(varDecl(dsl.optType(u32_ty), Expr.ident("null")), "maybe_count", .private, "" ++
        "var maybe_count: ?u32 = null;");
    try check(varDecl(Expr.ident("bool"), Expr.ident("false")), "enabled", .private, "" ++
        "var enabled: bool = false;");
}

/// Emit the referenced variable before the pointer declaration in the same AST.
const CounterPointer = struct {
    pointer_declaration: Decl,

    pub fn emit(
        example: CounterPointer,
        alloc: Allocator,
        ctx: *AstContext,
        name: []const u8,
        vis: Decl.Visibility,
    ) !void {
        const counter = varDecl(Expr.ident("u32"), Expr.int(0));
        try helpers.emitUncheckedDecl(alloc, ctx, counter, "counter", .private);
        try helpers.emitUncheckedDecl(alloc, ctx, example.pointer_declaration, name, vis);
    }
};

test "address-of creates inferred, typed, const, reassignable, and optional pointers" {
    const addr = dsl.unr(.address_of, Expr.ident("counter"));
    const cases = [_]struct { []const u8, Decl, []const u8 }{
        .{ "inferred_ptr", .{ .value = addr }, "const inferred_ptr = &counter;" },
        .{
            "counter_ptr",
            .{ .type_expression = ptr_u32, .value = addr },
            "const counter_ptr: *u32 = &counter;",
        },
        .{
            "readonly_ptr",
            .{ .type_expression = const_ptr_u32, .value = addr },
            "const readonly_ptr: *const u32 = &counter;",
        },
        .{ "reassignable_ptr", varDecl(ptr_u32, addr), "var reassignable_ptr: *u32 = &counter;" },
        .{
            "maybe_ptr",
            .{ .type_expression = dsl.optType(ptr_u32), .value = addr },
            "const maybe_ptr: ?*u32 = &counter;",
        },
    };
    for (cases) |case| {
        errdefer std.debug.print("Address-of case: {s}\n", .{case[0]});
        const expected = try std.fmt.allocPrintSentinel(
            testing.allocator,
            "var counter: u32 = 0; {s}",
            .{case[2]},
            0,
        );
        defer testing.allocator.free(expected);
        const emitter: CounterPointer = .{ .pointer_declaration = case[1] };
        try helpers.expectRenderedNamed(emitter, case[0], .private, expected);
    }
}

test "doc comments emit file, container, declaration, field, and function docs with parity" {
    const allocator = testing.allocator;
    var context = try AstContext.init(allocator);
    defer context.deinit(allocator);

    try context.emitRoot(allocator, .doc, "File overview.\n\nSecond paragraph.", .{});
    const answer: Decl = .{
        .doc_comment = "Top-level doc.\n\nAfter blank line.",
        .value = Expr.int(42),
    };
    try context.emitChecked(allocator, answer, "answer", .public);

    const getter: FnDecl = .{
        .doc_comment = "Method doc.\n\nReturns value.",
        .return_type = Expr.ident("u32"),
        .body = .{ .statements = &.{dsl.retStmt(Expr.int(1))} },
    };
    const record: Container = .{
        .doc_comment = "Struct overview.\nDetails.",
        .kind = .{ .@"struct" = .{} },
        .members = &.{
            .{ .field = .{
                .doc_comment = "Field line one.\n\nField line three.",
                .name = "value",
                .type_expression = Expr.ident("u32"),
                .value = Expr.int(1),
            } },
            dsl.declMem("limit", .private, &.{
                .doc_comment = "Nested constant doc.",
                .value = Expr.int(10),
            }),
            dsl.fnMem("get", &getter, .public),
        },
    };
    try context.emitChecked(allocator, record, "Record", .public);
    try context.emitChecked(allocator, Container{
        .doc_comment = "Enum doc.",
        .kind = .{ .@"enum" = .{} },
        .members = &.{dsl.tagMem("active")},
    }, "Mode", .public);
    try context.emitChecked(allocator, Container{
        .doc_comment = "Union doc.",
        .kind = .{ .@"union" = .inferred },
        .members = &.{dsl.tagMem("empty")},
    }, "Packet", .public);

    const input_id = Expr.ident("input");
    const double_fn: FnDecl = .{
        .doc_comment = "Top-level function doc.",
        .parameters = &.{dsl.param("input", Expr.ident("u32"))},
        .return_type = Expr.ident("u32"),
        .body = .{ .statements = &.{dsl.retStmt(dsl.bin(.add, input_id, input_id))} },
    };
    try context.emitChecked(allocator, double_fn, "double", .public);

    var owned = try context.finishOwned(allocator);
    defer owned.deinit(allocator);
    try helpers.verifyConstructedAst(allocator, &owned.tree);
    const rendered = try owned.renderAlloc(allocator);
    defer allocator.free(rendered);

    const expected: [:0]const u8 =
        \\//! File overview.
        \\//!
        \\//! Second paragraph.
        \\/// Top-level doc.
        \\///
        \\/// After blank line.
        \\pub const answer = 42;
        \\pub const Record = struct {
        \\    //! Struct overview.
        \\    //! Details.
        \\    /// Field line one.
        \\    ///
        \\    /// Field line three.
        \\    value: u32 = 1,
        \\    /// Nested constant doc.
        \\    const limit = 10;
        \\    /// Method doc.
        \\    ///
        \\    /// Returns value.
        \\    pub fn get() u32 {
        \\        return 1;
        \\    }
        \\};
        \\pub const Mode = enum {
        \\    //! Enum doc.
        \\    active,
        \\};
        \\pub const Packet = union(enum) {
        \\    //! Union doc.
        \\    empty,
        \\};
        \\/// Top-level function doc.
        \\pub fn double(input: u32) u32 {
        \\    return input + input;
        \\}
        \\
    ;
    try testing.expectEqualStrings(expected, rendered);
    try helpers.expectFormattedSource(allocator, expected, rendered);
}

test "test declarations emit checked root, unchecked root, and emitChild forms with parity" {
    const allocator = testing.allocator;
    const anon_test: Decl.Test = .{
        .name = .none,
        .body = .{ .statements = &.{
            dsl.constDecl("local", null, Expr.int(1)),
            dsl.setStmt(Expr.ident("_"), Expr.ident("local")),
        } },
    };
    const named_test: Decl.Test = .{
        .name = .{ .string = "\"adds values\"" },
        .body = .{ .statements = &.{
            dsl.constDecl("sum", null, dsl.bin(.add, Expr.int(1), Expr.int(2))),
            dsl.setStmt(Expr.ident("_"), Expr.ident("sum")),
        } },
    };
    const doctest: Decl.Test = .{
        .name = .{ .identifier = "myFunc" },
        .body = .{ .statements = &.{dsl.setStmt(Expr.ident("_"), Expr.ident("myFunc"))} },
    };

    var context = try AstContext.init(allocator);
    defer context.deinit(allocator);
    const out = context.emitter(allocator);
    try context.emitRoot(allocator, .@"test", anon_test, .{});
    try context.emitRoot(allocator, .@"test", named_test, .{ .validation = null });
    try out.addDeclaration(try context.emitChild(allocator, .node, doctest));
    try out.addDeclaration(try context.emitChild(allocator, .node, &anon_test));

    var owned = try context.finishOwned(allocator);
    defer owned.deinit(allocator);
    try helpers.expectConstructedAst(
        allocator,
        &owned.tree,
        \\test { const local = 1; _ = local; }
        \\test "adds values" { const sum = 1 + 2; _ = sum; }
        \\test myFunc { _ = myFunc; }
        \\test { const local = 1; _ = local; }
        ,
    );
}

test "declaration qualifiers emit exact var_decl node tags and AST parity" {
    const allocator = testing.allocator;
    const align16 = Expr.intPtr(16);
    const qualVar = struct {
        fn make(
            mod: Decl.Modifier,
            tls: bool,
            typ: Expr,
            align_p: ?*const Expr,
            val: ?Expr,
        ) Decl {
            return .{
                .kind = .variable,
                .modifier = mod,
                .is_threadlocal = tls,
                .type_expression = typ,
                .alignment = align_p,
                .value = val,
            };
        }
    }.make;
    const checkTag = struct {
        fn run(
            desc: Decl,
            name: []const u8,
            vis: Decl.Visibility,
            tag: Ast.Node.Tag,
            want: [:0]const u8,
        ) !void {
            errdefer std.debug.print("Qualifier case: {s}\n", .{name});
            return helpers.expectRenderedTag(desc, name, vis, .root_decl, tag, want);
        }
    }.run;
    const u32_ty = Expr.ident("u32");
    const i32_ty = Expr.ident("i32");
    const u64_ty = Expr.ident("u64");
    const cint_ty = Expr.ident("c_int");
    const ext_null: Decl.Modifier = .{ .@"extern" = null };
    const ext_c: Decl.Modifier = .{ .@"extern" = "\"c\"" };
    const exp_const: Decl = .{ .modifier = .@"export", .value = Expr.int(1) };
    const exp_var = qualVar(.@"export", false, u32_ty, null, Expr.int(2));
    const ext_var = qualVar(ext_null, false, i32_ty, null, null);
    const errno_var = qualVar(ext_c, false, cint_ty, null, null);
    const tls_var = qualVar(.none, true, u32_ty, null, Expr.int(0));
    const aligned_const: Decl = .{ .alignment = align16, .value = Expr.int(1) };
    const aligned_var = qualVar(.none, false, u64_ty, align16, Expr.int(0));
    try checkTag(exp_const, "exported_const", .private, .simple_var_decl, "export const " ++
        "exported_const = 1;");
    try checkTag(exp_var, "exported_var", .public, .simple_var_decl, "pub export " ++
        "var exported_var: u32 = 2;");
    try checkTag(ext_var, "ext_value", .private, .simple_var_decl, "extern var ext_value: i32;");
    try checkTag(errno_var, "errno", .public, .simple_var_decl, "pub extern \"c\" " ++
        "var errno: c_int;");
    try checkTag(tls_var, "tls", .private, .simple_var_decl, "threadlocal var tls: u32 = 0;");
    try checkTag(aligned_const, "aligned", .private, .aligned_var_decl, "const aligned " ++
        "align(16) = 1;");
    try checkTag(aligned_var, "typed_aligned", .private, .local_var_decl, "var typed_aligned: " ++
        "u64 align(16) = 0;");
    try checkTag(.{
        .kind = .variable,
        .modifier = .@"export",
        .is_threadlocal = true,
        .type_expression = u32_ty,
        .alignment = align16,
        .@"addrspace" = Expr.tagPtr("generic"),
        .@"linksection" = Expr.strPtr(".data"),
        .value = Expr.int(7),
    }, "full", .public, .global_var_decl, "pub export threadlocal var full: u32 align(16) " ++
        "addrspace(.generic) linksection(\".data\") = 7;");

    const local_fn: FnDecl = .{
        .body = .{ .statements = &.{
            .{ .declaration = .{
                .name = "local_aligned",
                .kind = .variable,
                .type_expression = Expr.identPtr("u32"),
                .alignment = Expr.intPtr(8),
                .value = Expr.intPtr(1),
            } },
            .{ .declaration = .{
                .name = "local_inferred",
                .alignment = Expr.intPtr(8),
                .value = Expr.intPtr(2),
            } },
            dsl.setStmt(Expr.ident("_"), Expr.ident("local_aligned")),
            dsl.setStmt(Expr.ident("_"), Expr.ident("local_inferred")),
        } },
    };
    var owned_local = try helpers.emitOwnedDeclaration(allocator, local_fn, "runLocal", .private);
    defer owned_local.deinit(allocator);
    try testing.expect(helpers.hasNodeTag(&owned_local.tree, .local_var_decl));
    try testing.expect(helpers.hasNodeTag(&owned_local.tree, .aligned_var_decl));
    try helpers.expectConstructedAst(
        allocator,
        &owned_local.tree,
        "fn runLocal() void { var local_aligned: u32 align(8) = 1; " ++
            "const local_inferred align(8) = 2; _ = local_aligned; _ = local_inferred; }",
    );
}

fn declarationAllocationScenario(allocator: Allocator) !void {
    const declaration: Decl = .{
        .doc_comment = "Message slice.",
        .kind = .variable,
        .type_expression = readonly_bytes,
        .value = hello_lit,
    };
    var context = try AstContext.init(allocator);
    defer context.deinit(allocator);
    try context.emitRoot(allocator, .doc, "Module doc.", .{});
    try context.emitChecked(allocator, declaration, "message", .public);
    try context.emitRoot(allocator, .@"test", Decl.Test{ .name = .{ .string = "\"smoke\"" } }, .{});
    try helpers.finishAndRender(allocator, &context);
}

test "declaration, doc comment, and test emission clean up allocation failures" {
    try helpers.checkAllocationFailures(declarationAllocationScenario, .{});
}
