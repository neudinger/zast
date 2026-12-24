//! Parser-differential, validation, diagnostic, Builder, and OOM tests for
//! the Zig `0.17.0` Tier 1 and Tier 2 syntax roadmap features:
//!
//! - T1.1: `///` and `//!` doc comments across files, containers, declarations,
//!   fields, and functions.
//! - T1.2: `Declaration.Test` (`test`, `test "..."`, `test ident`) at file root
//!   and nested in `Container.Member.@"test"`.
//! - T1.3: Full `Declaration` qualifiers (`export`, `extern ["lib"]`,
//!   `threadlocal`, `align`, `addrspace`, `linksection`).
//! - T1.4: `Expression.multiline_string_literal`, `Expression.error_value`,
//!   and `Expression.unreachable_literal`.
//! - T2.1: `FunctionDeclaration` `addrspace`, `linksection`, and variadic `...`.
//! - T2.2: `Expression.pointer_type` `addrspace(...)`.
//! - T2.3: `Field` `comptime` and `align(...)` qualifiers.

const std = @import("std");
const testing = std.testing;
const zast = @import("zast");
const helpers = @import("helpers.zig");
const Ast = std.zig.Ast;
const AstContext = zast.AstContext;
const Block = zast.Block;
const Builder = zast.Builder;
const Container = zast.Container;
const Declaration = zast.Declaration;
const Diagnostics = zast.Diagnostics;
const Expression = zast.Expression;
const Field = zast.Field;
const FunctionDeclaration = zast.FunctionDeclaration;
const Validation = zast.Validation;

fn emitDeclAndExpect(
    allocator: std.mem.Allocator,
    description: anytype,
    name: []const u8,
    visibility: Declaration.Visibility,
    expected_source: [:0]const u8,
) !void {
    var owned = try helpers.emitOwnedDeclaration(allocator, description, name, visibility);
    defer owned.deinit(allocator);
    try helpers.expectConstructedAst(allocator, &owned.tree, expected_source);
}

fn expectValidationFailure(
    target: anytype,
    expected_error: anyerror,
    expected_code: Diagnostics.Code,
) !void {
    const allocator = testing.allocator;
    var diag: ?Diagnostics.Diagnostic = null;
    defer if (diag) |*item| item.deinit(allocator);
    try testing.expectError(expected_error, Validation.validate(allocator, target, .{}, &diag));
    const info = diag orelse return error.TestUnexpectedResult;
    try testing.expectEqual(expected_code, info.code);
    try testing.expect(info.detail.len > 0);
    try testing.expect(info.path.len > 0);
}

fn expectCheckedDeclRejected(
    description: anytype,
    name: []const u8,
    visibility: Declaration.Visibility,
    expected_error: anyerror,
) !void {
    const allocator = testing.allocator;
    var context = try AstContext.init(allocator);
    defer context.deinit(allocator);
    try testing.expectError(
        expected_error,
        context.emitChecked(allocator, description, name, visibility),
    );
    try testing.expectEqual(AstContext.LifecycleState.building, context.state);
    try helpers.expectUntouchedContext(&context);
}

fn expectCheckedTestRejected(
    test_decl: Declaration.Test,
    expected_error: anyerror,
) !void {
    const allocator = testing.allocator;
    var context = try AstContext.init(allocator);
    defer context.deinit(allocator);
    try testing.expectError(expected_error, context.emitCheckedTest(allocator, test_decl));
    try testing.expectEqual(AstContext.LifecycleState.building, context.state);
    try helpers.expectUntouchedContext(&context);
}

fn hasNodeTag(tree: *const Ast, expected_tag: Ast.Node.Tag) bool {
    return std.mem.findScalar(Ast.Node.Tag, tree.nodes.items(.tag), expected_tag) != null;
}

test "T1.1 doc comments emit file, container, declaration, field, and function docs with parity" {
    const allocator = testing.allocator;
    var context = try AstContext.init(allocator);
    defer context.deinit(allocator);

    try context.emitContainerDoc(allocator, "File overview.\n\nSecond paragraph.");

    const answer: Declaration = .{
        .doc_comment = "Top-level doc.\n\nAfter blank line.",
        .value = .{ .integer_literal = "42" },
    };
    try context.emitChecked(allocator, answer, "answer", .public);

    const getter: FunctionDeclaration = .{
        .doc_comment = "Method doc.\n\nReturns value.",
        .return_type = .{ .identifier = "u32" },
        .body = .{ .statements = &.{.{ .return_value = .{ .integer_literal = "1" } }} },
    };
    const record: Container = .{
        .doc_comment = "Struct overview.\nDetails.",
        .kind = .{ .@"struct" = .{} },
        .members = &.{
            .{ .field = .{
                .doc_comment = "Field line one.\n\nField line three.",
                .name = "value",
                .type_expression = .{ .identifier = "u32" },
                .value = .{ .integer_literal = "1" },
            } },
            .{ .declaration = .{
                .name = "limit",
                .declaration = .{
                    .doc_comment = "Nested constant doc.",
                    .value = .{ .integer_literal = "10" },
                },
            } },
            .{ .function = .{
                .name = "get",
                .declaration = &getter,
                .visibility = .public,
            } },
        },
    };
    try context.emitChecked(allocator, record, "Record", .public);

    const mode_enum: Container = .{
        .doc_comment = "Enum doc.",
        .kind = .{ .@"enum" = .{} },
        .members = &.{.{ .field = .{ .name = "active" } }},
    };
    try context.emitChecked(allocator, mode_enum, "Mode", .public);

    const packet_union: Container = .{
        .doc_comment = "Union doc.",
        .kind = .{ .@"union" = .inferred },
        .members = &.{.{ .field = .{ .name = "empty" } }},
    };
    try context.emitChecked(allocator, packet_union, "Packet", .public);

    const input_ref: Expression = .{ .identifier = "input" };
    const double_fn: FunctionDeclaration = .{
        .doc_comment = "Top-level function doc.",
        .parameters = &.{.{
            .name = "input",
            .type_spec = .{ .explicit = .{ .identifier = "u32" } },
        }},
        .return_type = .{ .identifier = "u32" },
        .body = .{ .statements = &.{.{
            .return_value = .{ .binary = .{
                .operator = .add,
                .left = &input_ref,
                .right = &input_ref,
            } },
        }} },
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

test "T1.1 doc comments reject control bytes, local declarations, and anonymous function types" {
    const allocator = testing.allocator;
    const bad_docs = [_][]const u8{
        "bad\rline",
        "bad\tline",
        "bad\x00line",
        "bad\x07line",
        "bad\x7fline",
    };
    for (bad_docs) |bad_doc| {
        var context = try AstContext.init(allocator);
        defer context.deinit(allocator);
        try testing.expectError(error.InvalidLiteral, context.emitContainerDoc(allocator, bad_doc));
        try testing.expectEqual(AstContext.LifecycleState.building, context.state);
        try helpers.expectUntouchedContext(&context);

        const bad_decl: Declaration = .{
            .doc_comment = bad_doc,
            .value = .{ .integer_literal = "1" },
        };
        try expectValidationFailure(bad_decl, error.InvalidLiteral, .invalid_literal);
        try expectCheckedDeclRejected(bad_decl, "bad", .public, error.InvalidLiteral);

        const bad_container: Container = .{
            .doc_comment = bad_doc,
            .kind = .{ .@"struct" = .{} },
        };
        try expectValidationFailure(bad_container, error.InvalidLiteral, .invalid_literal);

        const bad_field_container: Container = .{
            .kind = .{ .@"struct" = .{} },
            .members = &.{.{ .field = .{
                .doc_comment = bad_doc,
                .name = "value",
                .type_expression = .{ .identifier = "u32" },
            } }},
        };
        try expectValidationFailure(bad_field_container, error.InvalidLiteral, .invalid_literal);

        const bad_fn: FunctionDeclaration = .{ .doc_comment = bad_doc };
        try expectValidationFailure(bad_fn, error.InvalidLiteral, .invalid_literal);
    }

    // Doc comment on a local block declaration is forbidden.
    const local_doc_fn: FunctionDeclaration = .{
        .body = .{ .statements = &.{.{
            .declaration = .{
                .name = "local",
                .declaration = .{
                    .doc_comment = "forbidden on local",
                    .value = .{ .integer_literal = "1" },
                },
            },
        }} },
    };
    try expectValidationFailure(local_doc_fn, error.InvalidDeclaration, .invalid_descriptor);
    try expectCheckedDeclRejected(local_doc_fn, "badLocal", .private, error.InvalidDeclaration);

    // Doc comment on an anonymous function type is forbidden.
    const documented_sig: FunctionDeclaration = .{
        .doc_comment = "not allowed on fn type",
        .return_type = .{ .identifier = "void" },
    };
    const fn_type_alias: Declaration = .{
        .value = .{ .function_type = &documented_sig },
    };
    try expectValidationFailure(fn_type_alias, error.InvalidFunctionModifier, .invalid_descriptor);
    try expectCheckedDeclRejected(
        fn_type_alias,
        "BadFnType",
        .public,
        error.InvalidFunctionModifier,
    );
}

test "T1.2 test declarations emit root, emitNode, and nested container forms with parity" {
    const allocator = testing.allocator;

    const one_expr: Expression = .{ .integer_literal = "1" };
    const two_expr: Expression = .{ .integer_literal = "2" };
    const sum_expr: Expression = .{ .binary = .{
        .operator = .add,
        .left = &one_expr,
        .right = &two_expr,
    } };
    const discard_local: Block.Statement = .{ .assignment = .{
        .target = .{ .identifier = "_" },
        .value = .{ .identifier = "local" },
    } };
    const anon_test: Declaration.Test = .{
        .name = .none,
        .body = .{ .statements = &.{
            .{ .declaration = .{
                .name = "local",
                .declaration = .{ .value = one_expr },
            } },
            discard_local,
        } },
    };
    const named_test: Declaration.Test = .{
        .name = .{ .string = "\"adds values\"" },
        .body = .{ .statements = &.{
            .{ .declaration = .{
                .name = "sum",
                .declaration = .{ .value = sum_expr },
            } },
            .{ .assignment = .{
                .target = .{ .identifier = "_" },
                .value = .{ .identifier = "sum" },
            } },
        } },
    };
    const doctest: Declaration.Test = .{
        .name = .{ .identifier = "myFunc" },
        .body = .{ .statements = &.{.{ .assignment = .{
            .target = .{ .identifier = "_" },
            .value = .{ .identifier = "myFunc" },
        } }} },
    };

    // Emit root tests via emitCheckedTest, raw emitTest, and emitNode + addDeclaration.
    var context = try AstContext.init(allocator);
    defer context.deinit(allocator);
    try context.emitCheckedTest(allocator, anon_test);
    try context.emitTest(allocator, named_test);
    const node_val = try context.emitNode(allocator, doctest);
    try context.addDeclaration(allocator, node_val);
    const node_ptr = try context.emitNode(allocator, &anon_test);
    try context.addDeclaration(allocator, node_ptr);

    var owned = try context.finishOwned(allocator);
    defer owned.deinit(allocator);
    try helpers.expectConstructedAst(
        allocator,
        &owned.tree,
        \\test {
        \\    const local = 1;
        \\    _ = local;
        \\}
        \\test "adds values" {
        \\    const sum = 1 + 2;
        \\    _ = sum;
        \\}
        \\test myFunc {
        \\    _ = myFunc;
        \\}
        \\test {
        \\    const local = 1;
        \\    _ = local;
        \\}
        ,
    );

    // Nested test as the last container member uses non-trailing container_decl.
    const suite_last: Container = .{
        .kind = .{ .@"struct" = .{} },
        .members = &.{
            .{ .field = .{
                .name = "value",
                .type_expression = .{ .identifier = "u32" },
            } },
            .{ .@"test" = named_test },
        },
    };
    var owned_suite = try helpers.emitOwnedDeclaration(allocator, suite_last, "Suite", .public);
    defer owned_suite.deinit(allocator);
    try testing.expect(hasNodeTag(&owned_suite.tree, .container_decl));
    try testing.expect(!hasNodeTag(&owned_suite.tree, .container_decl_trailing));
    try helpers.expectConstructedAst(
        allocator,
        &owned_suite.tree,
        \\pub const Suite = struct {
        \\    value: u32,
        \\    test "adds values" {
        \\        const sum = 1 + 2;
        \\        _ = sum;
        \\    }
        \\};
        ,
    );

    // Nested test followed by a declaration still produces a trailing separator container.
    const suite_middle: Container = .{
        .kind = .{ .@"struct" = .{} },
        .members = &.{
            .{ .field = .{
                .name = "value",
                .type_expression = .{ .identifier = "u32" },
            } },
            .{ .@"test" = doctest },
            .{ .declaration = .{
                .name = "sentinel",
                .declaration = .{ .value = one_expr },
            } },
        },
    };
    try emitDeclAndExpect(
        allocator,
        suite_middle,
        "SuiteMiddle",
        .public,
        \\pub const SuiteMiddle = struct {
        \\    value: u32,
        \\    test myFunc {
        \\        _ = myFunc;
        \\    }
        \\    const sentinel = 1;
        \\};
        ,
    );
}

test "T1.2 test declarations reject labeled blocks, bad names, and non-contiguous fields" {
    const allocator = testing.allocator;

    const labeled_test: Declaration.Test = .{
        .name = .{ .string = "\"labeled\"" },
        .body = .{ .label = "bad_lbl" },
    };
    try expectValidationFailure(labeled_test, error.InvalidDeclaration, .invalid_descriptor);
    try expectCheckedTestRejected(labeled_test, error.InvalidDeclaration);

    var raw_context = try AstContext.init(allocator);
    defer raw_context.deinit(allocator);
    try testing.expectError(
        error.InvalidDeclaration,
        raw_context.emitTest(allocator, labeled_test),
    );

    const container_labeled_test: Container = .{
        .kind = .{ .@"struct" = .{} },
        .members = &.{.{ .@"test" = labeled_test }},
    };
    try expectValidationFailure(
        container_labeled_test,
        error.InvalidDeclaration,
        .invalid_descriptor,
    );
    try expectCheckedDeclRejected(
        container_labeled_test,
        "BadSuite",
        .public,
        error.InvalidDeclaration,
    );

    for ([_][]const u8{ "unquoted", "\"unterminated", "123" }) |bad_string| {
        const bad_str_test: Declaration.Test = .{ .name = .{ .string = bad_string } };
        try expectValidationFailure(bad_str_test, error.InvalidLiteral, .invalid_literal);
        try expectCheckedTestRejected(bad_str_test, error.InvalidLiteral);
    }

    const empty_ident_test: Declaration.Test = .{ .name = .{ .identifier = "" } };
    try expectValidationFailure(empty_ident_test, error.EmptyIdentifier, .invalid_identifier);
    try expectCheckedTestRejected(empty_ident_test, error.EmptyIdentifier);

    for ([_][]const u8{ "const", "a-b", "a + b" }) |bad_ident| {
        const bad_id_test: Declaration.Test = .{ .name = .{ .identifier = bad_ident } };
        try expectValidationFailure(bad_id_test, error.InvalidIdentifier, .invalid_identifier);
        try expectCheckedTestRejected(bad_id_test, error.InvalidIdentifier);
    }

    const non_contiguous: Container = .{
        .kind = .{ .@"struct" = .{} },
        .members = &.{
            .{ .field = .{ .name = "first", .type_expression = .{ .identifier = "u32" } } },
            .{ .@"test" = .{} },
            .{ .field = .{ .name = "second", .type_expression = .{ .identifier = "u32" } } },
        },
    };
    try expectValidationFailure(non_contiguous, error.NonContiguousFields, .invalid_descriptor);
    try expectCheckedDeclRejected(
        non_contiguous,
        "SplitFields",
        .public,
        error.NonContiguousFields,
    );
}

test "T1.3 declaration qualifiers emit exact var_decl node tags and AST parity" {
    const allocator = testing.allocator;

    // 1. simple_var_decl variants: export, extern, extern "lib", threadlocal.
    const simple_cases = [_]struct {
        decl: Declaration,
        name: []const u8,
        vis: Declaration.Visibility,
        source: [:0]const u8,
    }{
        .{
            .decl = .{ .modifier = .@"export", .value = .{ .integer_literal = "1" } },
            .name = "exported_const",
            .vis = .private,
            .source = "export const exported_const = 1;",
        },
        .{
            .decl = .{
                .kind = .variable,
                .modifier = .@"export",
                .type_expression = .{ .identifier = "u32" },
                .value = .{ .integer_literal = "2" },
            },
            .name = "exported_var",
            .vis = .public,
            .source = "pub export var exported_var: u32 = 2;",
        },
        .{
            .decl = .{
                .kind = .variable,
                .modifier = .{ .@"extern" = null },
                .type_expression = .{ .identifier = "i32" },
            },
            .name = "ext_value",
            .vis = .private,
            .source = "extern var ext_value: i32;",
        },
        .{
            .decl = .{
                .kind = .variable,
                .modifier = .{ .@"extern" = "\"c\"" },
                .type_expression = .{ .identifier = "c_int" },
            },
            .name = "errno",
            .vis = .public,
            .source = "pub extern \"c\" var errno: c_int;",
        },
        .{
            .decl = .{
                .kind = .variable,
                .is_threadlocal = true,
                .type_expression = .{ .identifier = "u32" },
                .value = .{ .integer_literal = "0" },
            },
            .name = "tls",
            .vis = .private,
            .source = "threadlocal var tls: u32 = 0;",
        },
    };
    for (simple_cases) |entry| {
        var owned = try helpers.emitOwnedDeclaration(allocator, entry.decl, entry.name, entry.vis);
        defer owned.deinit(allocator);
        try testing.expect(hasNodeTag(&owned.tree, .simple_var_decl));
        try helpers.expectConstructedAst(allocator, &owned.tree, entry.source);
    }

    // 2. aligned_var_decl: alignment present, no type_expression/addrspace/linksection.
    {
        const decl: Declaration = .{
            .alignment = .{ .integer_literal = "16" },
            .value = .{ .integer_literal = "1" },
        };
        var owned = try helpers.emitOwnedDeclaration(allocator, decl, "aligned", .private);
        defer owned.deinit(allocator);
        try testing.expect(hasNodeTag(&owned.tree, .aligned_var_decl));
        try helpers.expectConstructedAst(allocator, &owned.tree, "const aligned align(16) = 1;");
    }

    // 3. local_var_decl: type_expression + alignment, no addrspace/linksection.
    {
        const decl: Declaration = .{
            .kind = .variable,
            .type_expression = .{ .identifier = "u64" },
            .alignment = .{ .integer_literal = "16" },
            .value = .{ .integer_literal = "0" },
        };
        var owned = try helpers.emitOwnedDeclaration(allocator, decl, "typed_aligned", .private);
        defer owned.deinit(allocator);
        try testing.expect(hasNodeTag(&owned.tree, .local_var_decl));
        try helpers.expectConstructedAst(
            allocator,
            &owned.tree,
            "var typed_aligned: u64 align(16) = 0;",
        );
    }

    // 4. global_var_decl: addrspace and/or linksection with full qualifiers.
    {
        const decl: Declaration = .{
            .kind = .variable,
            .modifier = .@"export",
            .is_threadlocal = true,
            .type_expression = .{ .identifier = "u32" },
            .alignment = .{ .integer_literal = "16" },
            .@"addrspace" = .{ .enum_literal = "generic" },
            .@"linksection" = .{ .string_literal = "\".data\"" },
            .value = .{ .integer_literal = "7" },
        };
        var owned = try helpers.emitOwnedDeclaration(allocator, decl, "full", .public);
        defer owned.deinit(allocator);
        try testing.expect(hasNodeTag(&owned.tree, .global_var_decl));
        try helpers.expectConstructedAst(
            allocator,
            &owned.tree,
            "pub export threadlocal var full: u32 align(16) addrspace(.generic) " ++
                "linksection(\".data\") = 7;",
        );
    }

    // 5. Local block aligned declarations inside a function body.
    const local_fn: FunctionDeclaration = .{
        .body = .{ .statements = &.{
            .{ .declaration = .{
                .name = "local_aligned",
                .declaration = .{
                    .kind = .variable,
                    .type_expression = .{ .identifier = "u32" },
                    .alignment = .{ .integer_literal = "8" },
                    .value = .{ .integer_literal = "1" },
                },
            } },
            .{ .declaration = .{
                .name = "local_inferred",
                .declaration = .{
                    .alignment = .{ .integer_literal = "8" },
                    .value = .{ .integer_literal = "2" },
                },
            } },
            .{ .assignment = .{
                .target = .{ .identifier = "_" },
                .value = .{ .identifier = "local_aligned" },
            } },
            .{ .assignment = .{
                .target = .{ .identifier = "_" },
                .value = .{ .identifier = "local_inferred" },
            } },
        } },
    };
    var owned_local = try helpers.emitOwnedDeclaration(allocator, local_fn, "runLocal", .private);
    defer owned_local.deinit(allocator);
    try testing.expect(hasNodeTag(&owned_local.tree, .local_var_decl));
    try testing.expect(hasNodeTag(&owned_local.tree, .aligned_var_decl));
    try helpers.expectConstructedAst(
        allocator,
        &owned_local.tree,
        \\fn runLocal() void {
        \\    var local_aligned: u32 align(8) = 1;
        \\    const local_inferred align(8) = 2;
        \\    _ = local_aligned;
        \\    _ = local_inferred;
        \\}
        ,
    );
}

test "T1.3 declaration qualifiers reject invalid combinations with untouched context" {
    try testing.expectEqual(
        Diagnostics.Code.invalid_descriptor,
        Diagnostics.codeFromError(error.InvalidDeclaration),
    );
    try testing.expect(Diagnostics.errorDetail(error.InvalidDeclaration).len > 0);

    const invalid_root_decls = [_]Declaration{
        // extern with initializer
        .{
            .kind = .variable,
            .modifier = .{ .@"extern" = null },
            .type_expression = .{ .identifier = "i32" },
            .value = .{ .integer_literal = "1" },
        },
        // extern missing type_expression
        .{
            .kind = .variable,
            .modifier = .{ .@"extern" = null },
        },
        // non-extern missing value
        .{
            .kind = .constant,
            .type_expression = .{ .identifier = "u32" },
        },
        // export missing value
        .{
            .kind = .variable,
            .modifier = .@"export",
            .type_expression = .{ .identifier = "u32" },
        },
        // threadlocal const
        .{
            .kind = .constant,
            .is_threadlocal = true,
            .value = .{ .integer_literal = "0" },
        },
    };
    for (invalid_root_decls) |bad_decl| {
        try expectValidationFailure(bad_decl, error.InvalidDeclaration, .invalid_descriptor);
        try expectCheckedDeclRejected(bad_decl, "bad_decl", .private, error.InvalidDeclaration);
    }

    // Local-only vs global-only qualifiers inside a function body.
    const invalid_local_decls = [_]Declaration{
        .{ .modifier = .@"export", .value = .{ .integer_literal = "1" } },
        .{
            .kind = .variable,
            .modifier = .{ .@"extern" = null },
            .type_expression = .{ .identifier = "i32" },
        },
        .{
            .kind = .variable,
            .is_threadlocal = true,
            .value = .{ .integer_literal = "0" },
        },
        .{
            .@"addrspace" = .{ .enum_literal = "generic" },
            .value = .{ .integer_literal = "1" },
        },
        .{
            .@"linksection" = .{ .string_literal = "\".data\"" },
            .value = .{ .integer_literal = "1" },
        },
    };
    for (invalid_local_decls) |bad_local| {
        const wrapper_fn: FunctionDeclaration = .{
            .body = .{ .statements = &.{.{
                .declaration = .{ .name = "local", .declaration = bad_local },
            }} },
        };
        try expectValidationFailure(wrapper_fn, error.InvalidDeclaration, .invalid_descriptor);
        try expectCheckedDeclRejected(wrapper_fn, "badFn", .private, error.InvalidDeclaration);
    }

    // Invalid extern library literal spellings.
    for ([_][]const u8{ "unquoted", "\"\"", "\"a\\x00b\"" }) |bad_lib| {
        const bad_ext: Declaration = .{
            .kind = .variable,
            .modifier = .{ .@"extern" = bad_lib },
            .type_expression = .{ .identifier = "c_int" },
        };
        try expectValidationFailure(bad_ext, error.InvalidLiteral, .invalid_literal);
        try expectCheckedDeclRejected(bad_ext, "bad_ext", .public, error.InvalidLiteral);
    }
}

test "T1.4 multiline strings, error values, and unreachable emit with exact parity" {
    const allocator = testing.allocator;

    // Single-line multiline string literal.
    try emitDeclAndExpect(
        allocator,
        Declaration{ .value = .{ .multiline_string_literal = &.{"hello world"} } },
        "greeting",
        .public,
        \\pub const greeting =
        \\    \\hello world
        \\;
        ,
    );

    // Multi-line string with blank middle line, quotes, and backslashes, and no trailing spaces.
    const lines = [_][]const u8{
        "first line",
        "",
        "has \"quotes\" and \\backslash",
        "last line",
    };
    {
        var owned = try helpers.emitOwnedDeclaration(
            allocator,
            Declaration{ .value = .{ .multiline_string_literal = &lines } },
            "banner",
            .public,
        );
        defer owned.deinit(allocator);
        try testing.expect(std.mem.find(u8, owned.source, "\\\\ \n") == null);
        try helpers.expectConstructedAst(
            allocator,
            &owned.tree,
            \\pub const banner =
            \\    \\first line
            \\    \\
            \\    \\has "quotes" and \backslash
            \\    \\last line
            \\;
            ,
        );
    }

    // error.Ident and error.@"custom-err".
    try emitDeclAndExpect(
        allocator,
        Declaration{ .value = .{ .error_value = "OutOfMemory" } },
        "oom_err",
        .public,
        "pub const oom_err = error.OutOfMemory;",
    );
    try emitDeclAndExpect(
        allocator,
        Declaration{ .value = .{ .error_value = "@\"custom-err\"" } },
        "custom_err",
        .public,
        "pub const custom_err = error.@\"custom-err\";",
    );

    // unreachable standalone, inside if, and inside switch.
    try emitDeclAndExpect(
        allocator,
        Declaration{ .value = .unreachable_literal },
        "never_val",
        .public,
        "pub const never_val = unreachable;",
    );

    const ready_expr: Expression = .{ .identifier = "ready" };
    const value_expr: Expression = .{ .identifier = "value" };
    const unreachable_expr: Expression = .unreachable_literal;
    const guard_if: Expression = .{ .@"if" = &.{
        .condition = &ready_expr,
        .then_expression = &value_expr,
        .else_expression = &unreachable_expr,
    } };
    const code_expr: Expression = .{ .identifier = "code" };
    const switch_stmt: Block.Statement = .{ .@"switch" = .{
        .condition = &code_expr,
        .prongs = &.{
            .{
                .items = &.{.{ .expression = .{ .integer_literal = "0" } }},
                .body = .{ .statement = &.{ .return_value = guard_if } },
            },
            .{
                .items = null,
                .body = .{ .statement = &.{ .expression = unreachable_expr } },
            },
        },
    } };
    const dispatch_fn: FunctionDeclaration = .{
        .parameters = &.{
            .{ .name = "ready", .type_spec = .{ .explicit = .{ .identifier = "bool" } } },
            .{ .name = "code", .type_spec = .{ .explicit = .{ .identifier = "u8" } } },
            .{ .name = "value", .type_spec = .{ .explicit = .{ .identifier = "u32" } } },
        },
        .return_type = .{ .identifier = "u32" },
        .body = .{ .statements = &.{switch_stmt} },
    };
    try emitDeclAndExpect(
        allocator,
        dispatch_fn,
        "dispatch",
        .public,
        \\pub fn dispatch(ready: bool, code: u8, value: u32) u32 {
        \\    switch (code) {
        \\        0 => return if (ready) value else unreachable,
        \\        else => unreachable,
        \\    }
        \\}
        ,
    );
}

test "T1.4 multiline strings and error values reject invalid lines and identifiers" {
    const allocator = testing.allocator;

    const empty_multiline: Expression = .{ .multiline_string_literal = &.{} };
    try expectValidationFailure(empty_multiline, error.InvalidLiteral, .invalid_literal);
    try expectCheckedDeclRejected(
        Declaration{ .value = empty_multiline },
        "empty_ml",
        .public,
        error.InvalidLiteral,
    );

    // Raw emitNode rejects empty multiline string with InvalidAstInvariant.
    var raw_context = try AstContext.init(allocator);
    defer raw_context.deinit(allocator);
    try testing.expectError(
        error.InvalidAstInvariant,
        raw_context.emitNode(allocator, empty_multiline),
    );

    const bad_lines = [_][]const u8{
        "line\nbreak",
        "line\rcarriage",
        "line\ttab",
        "line\x00nul",
        "line\x7fdel",
    };
    for (bad_lines) |bad_line| {
        const expr: Expression = .{ .multiline_string_literal = &.{ "valid", bad_line } };
        try expectValidationFailure(expr, error.InvalidLiteral, .invalid_literal);
    }

    try expectValidationFailure(
        Expression{ .error_value = "" },
        error.EmptyIdentifier,
        .invalid_identifier,
    );
    for ([_][]const u8{ "const", "a-b", "a + b" }) |bad_err| {
        try expectValidationFailure(
            Expression{ .error_value = bad_err },
            error.InvalidIdentifier,
            .invalid_identifier,
        );
    }
}

test "T2.1 function addrspace, linksection, and variadic params emit with parity" {
    const allocator = testing.allocator;

    const u32_ty: Expression = .{ .identifier = "u32" };
    const u8_ty: Expression = .{ .identifier = "u8" };
    const zero_lit: Expression = .{ .integer_literal = "0" };
    const c_str_ty: Expression = .{ .pointer_type = .{
        .kind = .{ .many = &zero_lit },
        .child_type = &u8_ty,
        .is_const = true,
    } };
    const one_param = [_]FunctionDeclaration.Parameter{
        .{ .name = "first", .type_spec = .{ .explicit = u32_ty } },
    };
    const two_params = [_]FunctionDeclaration.Parameter{
        .{ .name = "first", .type_spec = .{ .explicit = u32_ty } },
        .{ .name = "second", .type_spec = .{ .explicit = u32_ty } },
    };

    // 0-param, 1-param (.fn_proto_one), and 2-param (.fn_proto) with all 4 clauses.
    const all_clauses_zero: FunctionDeclaration = .{
        .alignment = .{ .integer_literal = "16" },
        .@"addrspace" = .{ .enum_literal = "generic" },
        .@"linksection" = .{ .string_literal = "\".text.hot\"" },
        .calling_convention = .{ .enum_literal = "c" },
    };
    {
        var owned = try helpers.emitOwnedDeclaration(
            allocator,
            all_clauses_zero,
            "zeroFn",
            .public,
        );
        defer owned.deinit(allocator);
        try testing.expect(hasNodeTag(&owned.tree, .fn_proto_one));
        try helpers.expectConstructedAst(
            allocator,
            &owned.tree,
            "pub fn zeroFn() align(16) addrspace(.generic) linksection(\".text.hot\") " ++
                "callconv(.c) void {}",
        );
    }

    const all_clauses_one: FunctionDeclaration = .{
        .parameters = &one_param,
        .alignment = .{ .integer_literal = "16" },
        .@"addrspace" = .{ .enum_literal = "generic" },
        .@"linksection" = .{ .string_literal = "\".text.hot\"" },
        .calling_convention = .{ .enum_literal = "c" },
        .return_type = u32_ty,
        .body = .{ .statements = &.{.{ .return_value = .{ .identifier = "first" } }} },
    };
    {
        var owned = try helpers.emitOwnedDeclaration(allocator, all_clauses_one, "oneFn", .public);
        defer owned.deinit(allocator);
        try testing.expect(hasNodeTag(&owned.tree, .fn_proto_one));
        try helpers.expectConstructedAst(
            allocator,
            &owned.tree,
            "pub fn oneFn(first: u32) align(16) addrspace(.generic) " ++
                "linksection(\".text.hot\") callconv(.c) u32 {\n" ++
                "    return first;\n" ++
                "}\n",
        );
    }

    const all_clauses_two: FunctionDeclaration = .{
        .parameters = &two_params,
        .alignment = .{ .integer_literal = "16" },
        .@"addrspace" = .{ .enum_literal = "generic" },
        .@"linksection" = .{ .string_literal = "\".text.hot\"" },
        .calling_convention = .{ .enum_literal = "c" },
        .return_type = u32_ty,
        .body = .{ .statements = &.{.{ .return_value = .{ .identifier = "first" } }} },
    };
    {
        var owned = try helpers.emitOwnedDeclaration(allocator, all_clauses_two, "twoFn", .public);
        defer owned.deinit(allocator);
        try testing.expect(hasNodeTag(&owned.tree, .fn_proto));
        try helpers.expectConstructedAst(
            allocator,
            &owned.tree,
            "pub fn twoFn(first: u32, second: u32) align(16) addrspace(.generic) " ++
                "linksection(\".text.hot\") callconv(.c) u32 {\n" ++
                "    return first;\n" ++
                "}\n",
        );
    }

    // Individual addrspace and linksection functions.
    try emitDeclAndExpect(
        allocator,
        FunctionDeclaration{ .@"addrspace" = .{ .enum_literal = "generic" } },
        "inSpace",
        .private,
        "fn inSpace() addrspace(.generic) void {}",
    );
    try emitDeclAndExpect(
        allocator,
        FunctionDeclaration{ .@"linksection" = .{ .string_literal = "\".text.hot\"" } },
        "hotFn",
        .private,
        "fn hotFn() linksection(\".text.hot\") void {}",
    );

    // Variadic extern functions (1-param and 0-param) and variadic function pointer type.
    const printf_decl: FunctionDeclaration = .{
        .modifier = .{ .@"extern" = "\"c\"" },
        .parameters = &.{.{ .name = "fmt", .type_spec = .{ .explicit = c_str_ty } }},
        .is_var_args = true,
        .return_type = .{ .identifier = "c_int" },
    };
    try emitDeclAndExpect(
        allocator,
        printf_decl,
        "printf",
        .private,
        "extern \"c\" fn printf(fmt: [*:0]const u8, ...) c_int;",
    );

    const zero_variadic: FunctionDeclaration = .{
        .modifier = .{ .@"extern" = "\"c\"" },
        .is_var_args = true,
    };
    try emitDeclAndExpect(
        allocator,
        zero_variadic,
        "variadic",
        .private,
        "extern \"c\" fn variadic(...) void;",
    );

    const variadic_sig: FunctionDeclaration = .{
        .parameters = &.{.{ .type_spec = .{ .explicit = c_str_ty } }},
        .is_var_args = true,
        .calling_convention = .{ .enum_literal = "c" },
        .return_type = .{ .identifier = "c_int" },
    };
    const variadic_fn_expr: Expression = .{ .function_type = &variadic_sig };
    try emitDeclAndExpect(
        allocator,
        Declaration{ .value = .{ .pointer_type = .{
            .child_type = &variadic_fn_expr,
            .is_const = true,
        } } },
        "PrintfPtr",
        .public,
        "pub const PrintfPtr = *const fn ([*:0]const u8, ...) callconv(.c) c_int;",
    );

    // linksection on anonymous function_type is rejected.
    const bad_fn_type: FunctionDeclaration = .{
        .@"linksection" = .{ .string_literal = "\".text\"" },
    };
    const bad_alias: Declaration = .{ .value = .{ .function_type = &bad_fn_type } };
    try expectValidationFailure(bad_alias, error.InvalidFunctionModifier, .invalid_descriptor);
    try expectCheckedDeclRejected(bad_alias, "BadLinkSec", .public, error.InvalidFunctionModifier);
    var raw_context = try AstContext.init(allocator);
    defer raw_context.deinit(allocator);
    try testing.expectError(
        error.InvalidFunctionModifier,
        raw_context.emitType(allocator, &bad_fn_type),
    );
}

test "T2.2 pointer_type addrspace emits ptr_type with exact AST parity" {
    const allocator = testing.allocator;

    const u8_ty: Expression = .{ .identifier = "u8" };
    const align_four: Expression = .{ .integer_literal = "4" };
    const zero_sent: Expression = .{ .integer_literal = "0" };
    const generic_space: Expression = .{ .enum_literal = "generic" };

    const cases = [_]struct {
        pointer: Expression,
        name: []const u8,
        source: [:0]const u8,
    }{
        .{
            .pointer = .{ .pointer_type = .{
                .child_type = &u8_ty,
                .@"addrspace" = &generic_space,
            } },
            .name = "SingleSpace",
            .source = "pub const SingleSpace = *addrspace(.generic) u8;",
        },
        .{
            .pointer = .{ .pointer_type = .{
                .kind = .{ .many = null },
                .child_type = &u8_ty,
                .alignment = &align_four,
                .@"addrspace" = &generic_space,
                .is_const = true,
            } },
            .name = "ManyAlignedSpace",
            .source = "pub const ManyAlignedSpace = [*]align(4) addrspace(.generic) const u8;",
        },
        .{
            .pointer = .{ .pointer_type = .{
                .kind = .{ .slice = &zero_sent },
                .child_type = &u8_ty,
                .@"addrspace" = &generic_space,
                .is_const = true,
            } },
            .name = "SliceSentSpace",
            .source = "pub const SliceSentSpace = [:0]addrspace(.generic) const u8;",
        },
        .{
            .pointer = .{ .pointer_type = .{
                .kind = .c,
                .child_type = &u8_ty,
                .@"addrspace" = &generic_space,
            } },
            .name = "CPtrSpace",
            .source = "pub const CPtrSpace = [*c]addrspace(.generic) u8;",
        },
    };
    for (cases) |entry| {
        var owned = try helpers.emitOwnedDeclaration(
            allocator,
            Declaration{ .value = entry.pointer },
            entry.name,
            .public,
        );
        defer owned.deinit(allocator);
        try testing.expect(hasNodeTag(&owned.tree, .ptr_type));
        try helpers.expectConstructedAst(allocator, &owned.tree, entry.source);
    }
}

test "T2.3 field comptime and align qualifiers emit all container_field tags and validate" {
    const allocator = testing.allocator;

    try testing.expectEqual(
        Diagnostics.Code.invalid_descriptor,
        Diagnostics.codeFromError(error.InvalidFieldQualifier),
    );
    try testing.expect(Diagnostics.errorDetail(error.InvalidFieldQualifier).len > 0);

    const record: Container = .{
        .kind = .{ .@"struct" = .{} },
        .members = &.{
            .{ .field = .{
                .is_comptime = true,
                .name = "tag",
                .type_expression = .{ .identifier = "u8" },
                .value = .{ .integer_literal = "1" },
            } },
            .{ .field = .{
                .name = "aligned",
                .type_expression = .{ .identifier = "u32" },
                .alignment = .{ .integer_literal = "8" },
            } },
            .{ .field = .{
                .name = "both",
                .type_expression = .{ .identifier = "u64" },
                .alignment = .{ .integer_literal = "16" },
                .value = .{ .integer_literal = "42" },
            } },
        },
    };
    {
        var owned = try helpers.emitOwnedDeclaration(allocator, record, "AlignedRecord", .public);
        defer owned.deinit(allocator);
        try testing.expect(hasNodeTag(&owned.tree, .container_field_init));
        try testing.expect(hasNodeTag(&owned.tree, .container_field_align));
        try testing.expect(hasNodeTag(&owned.tree, .container_field));
        try helpers.expectConstructedAst(
            allocator,
            &owned.tree,
            \\pub const AlignedRecord = struct {
            \\    comptime tag: u8 = 1,
            \\    aligned: u32 align(8),
            \\    both: u64 align(16) = 42,
            \\};
            ,
        );
    }

    const aligned_union: Container = .{
        .kind = .{ .@"union" = .inferred },
        .members = &.{
            .{ .field = .{ .name = "none" } },
            .{ .field = .{
                .name = "wide",
                .type_expression = .{ .identifier = "u64" },
                .alignment = .{ .integer_literal = "8" },
            } },
        },
    };
    try emitDeclAndExpect(
        allocator,
        aligned_union,
        "AlignedUnion",
        .public,
        \\pub const AlignedUnion = union(enum) {
        \\    none,
        \\    wide: u64 align(8),
        \\};
        ,
    );

    const invalid_containers = [_]Container{
        // comptime field on enum
        .{
            .kind = .{ .@"enum" = .{} },
            .members = &.{.{ .field = .{ .is_comptime = true, .name = "first" } }},
        },
        // comptime field on union
        .{
            .kind = .{ .@"union" = .inferred },
            .members = &.{.{ .field = .{
                .is_comptime = true,
                .name = "slot",
                .type_expression = .{ .identifier = "u32" },
            } }},
        },
        // align field on enum
        .{
            .kind = .{ .@"enum" = .{} },
            .members = &.{.{ .field = .{
                .name = "first",
                .alignment = .{ .integer_literal = "4" },
            } }},
        },
        // align field on untyped void union field
        .{
            .kind = .{ .@"union" = .inferred },
            .members = &.{.{ .field = .{
                .name = "empty",
                .alignment = .{ .integer_literal = "4" },
            } }},
        },
    };
    for (invalid_containers) |bad_container| {
        try expectValidationFailure(
            bad_container,
            error.InvalidFieldQualifier,
            .invalid_descriptor,
        );
        try expectCheckedDeclRejected(
            bad_container,
            "BadFieldQual",
            .public,
            error.InvalidFieldQualifier,
        );
    }
}

test "Builder constructs, deep-clones, and validates all W6 syntax features" {
    const allocator = testing.allocator;
    var builder = Builder.init(allocator);
    defer builder.deinit();

    // Build all 7 features from mutable caller stack buffers.
    var doc_buf = "Builder doc.\nLine two.".*;
    var test_name_buf = "\"builder test\"".*;
    var lib_buf = "\"c\"".*;
    var section_buf = "\".text.hot\"".*;
    var line_one_buf = "alpha line".*;
    var line_two_buf = "beta line".*;
    var ml_lines = [_][]const u8{ &line_one_buf, &line_two_buf };
    var err_name_buf = "OutOfMemory".*;

    const generic_space = try builder.enumLit("generic");
    const align_eight = try builder.uint(8);
    const u8_ty = try builder.identRaw("u8");
    const u32_ty = try builder.identRaw("u32");
    const c_int_ty = try builder.identRaw("c_int");
    const section_expr = try builder.expr(.string_literal, &section_buf);

    const ml_expr = try builder.expr(.multiline_string_literal, &ml_lines);
    const err_expr = try builder.expr(.error_value, &err_name_buf);
    const unreachable_expr = try builder.expr(.unreachable_literal, {});
    const ptr_expr = try builder.expr(.pointer_type, .{
        .child_type = u8_ty,
        .@"addrspace" = generic_space,
    });

    const ext_decl = try builder.create(Declaration, Declaration{
        .doc_comment = &doc_buf,
        .kind = .variable,
        .modifier = .{ .@"extern" = &lib_buf },
        .type_expression = c_int_ty.*,
    });
    const varargs_fn = try builder.func(
        &.{try builder.param("code", u32_ty, .{})},
        c_int_ty,
        &.{},
        .{
            .doc_comment = &doc_buf,
            .modifier = .{ .@"extern" = &lib_buf },
            .@"addrspace" = generic_space,
            .@"linksection" = section_expr,
            .is_var_args = true,
        },
    );
    const built_test = try builder.make(Declaration.Test, Declaration.Test{
        .name = .{ .string = &test_name_buf },
        .body = .{ .statements = &.{try builder.stmt(.expression, unreachable_expr)} },
    });
    const built_container = try builder.create(Container, Container{
        .doc_comment = &doc_buf,
        .kind = .{ .@"struct" = .{} },
        .members = &.{
            .{ .field = .{
                .doc_comment = &doc_buf,
                .is_comptime = true,
                .name = "tag",
                .type_expression = u8_ty.*,
                .alignment = align_eight.*,
                .value = (try builder.uint(1)).*,
            } },
            .{ .@"test" = built_test },
        },
    });
    const ml_decl = try builder.create(Declaration, Declaration{ .value = ml_expr.* });
    const err_decl = try builder.create(Declaration, Declaration{ .value = err_expr.* });
    const ptr_decl = try builder.create(Declaration, Declaration{ .value = ptr_expr.* });

    // Clobber every caller stack buffer to verify full deep cloning.
    @memset(&doc_buf, 'Z');
    @memset(&test_name_buf, 'Z');
    @memset(&lib_buf, 'Z');
    @memset(&section_buf, 'Z');
    @memset(&line_one_buf, 'Z');
    @memset(&line_two_buf, 'Z');
    @memset(&err_name_buf, 'Z');
    ml_lines = .{ "mutated", "mutated" };

    var context = try AstContext.init(allocator);
    defer context.deinit(allocator);
    try context.emitChecked(allocator, ext_decl, "errno", .public);
    try context.emitChecked(allocator, varargs_fn, "logc", .public);
    try context.emitChecked(allocator, built_container, "Bundle", .public);
    try context.emitChecked(allocator, ml_decl, "banner", .public);
    try context.emitChecked(allocator, err_decl, "err_val", .public);
    try context.emitChecked(allocator, ptr_decl, "SpacePtr", .public);
    try context.emitCheckedTest(allocator, built_test);

    var owned = try context.finishOwned(allocator);
    defer owned.deinit(allocator);
    try helpers.expectConstructedAst(
        allocator,
        &owned.tree,
        "/// Builder doc.\n" ++
            "/// Line two.\n" ++
            "pub extern \"c\" var errno: c_int;\n" ++
            "/// Builder doc.\n" ++
            "/// Line two.\n" ++
            "pub extern \"c\" fn logc(code: u32, ...) addrspace(.generic) " ++
            "linksection(\".text.hot\") c_int;\n" ++
            "pub const Bundle = struct {\n" ++
            "    //! Builder doc.\n" ++
            "    //! Line two.\n" ++
            "    /// Builder doc.\n" ++
            "    /// Line two.\n" ++
            "    comptime tag: u8 align(8) = 1,\n" ++
            "    test \"builder test\" {\n" ++
            "        unreachable;\n" ++
            "    }\n" ++
            "};\n" ++
            "pub const banner =\n" ++
            "    \\\\alpha line\n" ++
            "    \\\\beta line\n" ++
            ";\n" ++
            "pub const err_val = error.OutOfMemory;\n" ++
            "pub const SpacePtr = *addrspace(.generic) u8;\n" ++
            "test \"builder test\" {\n" ++
            "    unreachable;\n" ++
            "}\n",
    );
}

test "Builder rejects invalid W6 descriptors with zero allocations" {
    var zero_alloc = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    var builder = Builder.init(zero_alloc.allocator());
    defer builder.deinit();

    // Bad doc_comment on Declaration, Container, Field, and FunctionDeclaration.
    try testing.expectError(
        error.InvalidLiteral,
        builder.create(Declaration, Declaration{
            .doc_comment = "bad\rdoc",
            .value = .{ .integer_literal = "1" },
        }),
    );
    try testing.expectError(
        error.InvalidLiteral,
        builder.create(Container, Container{
            .doc_comment = "bad\tdoc",
            .kind = .{ .@"struct" = .{} },
        }),
    );
    try testing.expectError(
        error.InvalidLiteral,
        builder.make(Field, Field{
            .doc_comment = "bad\x00doc",
            .name = "value",
            .type_expression = .{ .identifier = "u32" },
        }),
    );
    try testing.expectError(
        error.InvalidLiteral,
        builder.create(FunctionDeclaration, FunctionDeclaration{
            .doc_comment = "bad\x7fdoc",
        }),
    );

    // Bad multiline_string_literal (empty slice and forbidden control bytes).
    const empty_lines: []const []const u8 = &.{};
    try testing.expectError(
        error.InvalidLiteral,
        builder.expr(.multiline_string_literal, empty_lines),
    );
    const bad_ml_lines: []const []const u8 = &.{ "ok", "bad\tline" };
    try testing.expectError(
        error.InvalidLiteral,
        builder.expr(.multiline_string_literal, bad_ml_lines),
    );

    // Bad Declaration.Modifier extern library literal.
    try testing.expectError(
        error.InvalidLiteral,
        builder.create(Declaration, Declaration{
            .kind = .variable,
            .modifier = .{ .@"extern" = "unquoted" },
            .type_expression = .{ .identifier = "i32" },
        }),
    );

    // Bad Declaration.Test.Name string and identifier spellings.
    try testing.expectError(
        error.InvalidLiteral,
        builder.make(Declaration.Test, Declaration.Test{
            .name = .{ .string = "unquoted" },
        }),
    );
    try testing.expectError(
        error.InvalidIdentifier,
        builder.make(Declaration.Test, Declaration.Test{
            .name = .{ .identifier = "const" },
        }),
    );

    // Bad error_value identifier.
    try testing.expectError(error.InvalidIdentifier, builder.expr(.error_value, "a-b"));
    try testing.expectEqual(@as(usize, 0), zero_alloc.alloc_index);
}

fn combinedRoadmapAllocationScenario(backing_allocator: std.mem.Allocator) !void {
    var failing = testing.FailingAllocator.init(backing_allocator, .{ .resize_fail_index = 0 });
    const allocator = failing.allocator();

    var builder = Builder.init(allocator);
    defer builder.deinit();

    const generic_space = try builder.enumLit("generic");
    const align_eight = try builder.uint(8);
    const u8_ty = try builder.identRaw("u8");
    const u32_ty = try builder.identRaw("u32");
    const c_int_ty = try builder.identRaw("c_int");
    const section_lit = try builder.string(".data");

    const ml_expr = try builder.expr(
        .multiline_string_literal,
        @as([]const []const u8, &.{ "line one", "", "line three" }),
    );
    const err_expr = try builder.expr(.error_value, "OutOfMemory");
    const unreachable_expr = try builder.expr(.unreachable_literal, {});
    const ptr_expr = try builder.expr(.pointer_type, .{
        .child_type = u8_ty,
        .alignment = align_eight,
        .@"addrspace" = generic_space,
        .is_const = true,
    });

    const full_decl = try builder.create(Declaration, Declaration{
        .doc_comment = "Full qualified var.",
        .kind = .variable,
        .modifier = .@"export",
        .is_threadlocal = true,
        .type_expression = u32_ty.*,
        .alignment = align_eight.*,
        .@"addrspace" = generic_space.*,
        .@"linksection" = section_lit.*,
        .value = (try builder.uint(7)).*,
    });
    const varargs_fn = try builder.func(
        &.{try builder.param("code", u32_ty, .{})},
        c_int_ty,
        &.{},
        .{
            .doc_comment = "Variadic extern.",
            .modifier = .{ .@"extern" = "\"c\"" },
            .@"addrspace" = generic_space,
            .@"linksection" = section_lit,
            .is_var_args = true,
        },
    );
    const nested_test = try builder.make(Declaration.Test, Declaration.Test{
        .name = .{ .string = "\"oom test\"" },
        .body = .{ .statements = &.{try builder.stmt(.expression, unreachable_expr)} },
    });
    const container_desc = try builder.create(Container, Container{
        .doc_comment = "Combined struct.",
        .kind = .{ .@"struct" = .{} },
        .members = &.{
            .{ .field = .{
                .doc_comment = "Aligned comptime field.",
                .is_comptime = true,
                .name = "tag",
                .type_expression = u8_ty.*,
                .alignment = align_eight.*,
                .value = (try builder.uint(1)).*,
            } },
            .{ .@"test" = nested_test },
        },
    });

    var context = try AstContext.init(allocator);
    defer context.deinit(allocator);
    try context.emitContainerDoc(allocator, "Combined W6 module.\n\nAll features.");
    try context.emitChecked(allocator, full_decl, "full_var", .public);
    try context.emitChecked(allocator, varargs_fn, "varargsFn", .public);
    try context.emitChecked(allocator, container_desc, "Combined", .public);
    try context.emitChecked(allocator, Declaration{ .value = ml_expr.* }, "text", .public);
    try context.emitChecked(allocator, Declaration{ .value = err_expr.* }, "err_val", .public);
    try context.emitChecked(allocator, Declaration{ .value = ptr_expr.* }, "PtrTy", .public);
    try context.emitCheckedTest(allocator, nested_test);

    var owned = try context.finishOwned(allocator);
    defer owned.deinit(allocator);
    const rendered = try owned.renderAlloc(allocator);
    defer allocator.free(rendered);
}

test "all W6 syntax features clean up on every deterministic allocation failure" {
    try testing.checkAllAllocationFailures(
        testing.allocator,
        combinedRoadmapAllocationScenario,
        .{},
    );
}
