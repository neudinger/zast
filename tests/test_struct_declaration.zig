//! Struct declarations combining fields, namespace bindings, and methods.
//!
//! ## Coverage
//!
//! - Borrowed members, pointer constness, deferred assignment, and empty structs.
//! - Layout headers, explicit `packed struct(T)` backing types, escaped identifiers,
//!   composed field types, and defaults.
//! - Contiguous field groups, surrounding declarations, and embedded type nodes.
//! - Invalid fields, methods, and backing types rejected before any AST storage is changed.
//! - `Builder.create` for packed structs and allocation-failure cleanup across struct and method emission.
//!
//! Expected Zig is independently parsed and formatted for comparison with
//! generated output. These assertions do not compile the generated structs.
//!
//! Run the component tests with the full suite from `zast/`:
//!
//! ```sh
//! zig build test
//! ```
const std = @import("std");
const zast = @import("zast");
const helpers = @import("helpers.zig");

fn expectRendered(description: anytype, name: []const u8, expected_source: [:0]const u8) !void {
    const allocator = std.testing.allocator;
    const rendered = try helpers.renderNamedDescription(allocator, description, name, .public);
    defer allocator.free(rendered);
    try helpers.expectFormattedSource(allocator, expected_source, rendered);
}

test "struct declaration borrows members and supports deferred assignment" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var members: std.ArrayList(zast.Container.Member) = .empty;
    try members.append(arena.allocator(), .{ .field = .{
        .name = "count",
        .type_expression = .{ .identifier = "u32" },
    } });
    const fixed_structure: zast.Container = .{
        .kind = .{ .@"struct" = .{} },
        .members = members.items,
    };
    try std.testing.expect(fixed_structure.members.ptr == members.items.ptr);
    members.items[0].field.name = "changed";
    try expectRendered(&fixed_structure, "Generated", "pub const Generated = struct { changed: u32, };");

    var deferred_structure: zast.Container = .{ .kind = .{ .@"struct" = .{} } };
    deferred_structure.members = members.items;
    try expectRendered(&deferred_structure, "Generated", "pub const Generated = struct { changed: u32, };");
    const empty_structure: zast.Container = .{ .kind = .{ .@"struct" = .{} } };
    try expectRendered(&empty_structure, "Generated", "pub const Generated = struct {};");
}

test "empty and zero through three named struct fields render correctly" {
    const members = [_]zast.Container.Member{
        .{ .field = .{ .name = "first", .type_expression = .{ .identifier = "u32" } } },
        .{ .field = .{ .name = "second", .type_expression = .{ .identifier = "u16" } } },
        .{ .field = .{ .name = "third", .type_expression = .{ .identifier = "u8" } } },
    };
    const expected_sources = [_][:0]const u8{
        "pub const Generated = struct {};",
        "pub const Generated = struct { first: u32, };",
        "pub const Generated = struct { first: u32, second: u16, };",
        "pub const Generated = struct { first: u32, second: u16, third: u8, };",
    };
    for (expected_sources, 0..) |expected_source, field_count| {
        const declaration: zast.Container = .{
            .kind = .{ .@"struct" = .{} },
            .members = members[0..field_count],
        };
        try expectRendered(&declaration, "Generated", expected_source);
    }
}

test "struct fields compose slice and optional pointer types with defaults" {
    const byte_type: zast.Expression = .{ .identifier = "u8" };
    const integer_type: zast.Expression = .{ .identifier = "u32" };
    const pointer_type: zast.Expression = .{ .pointer_type = .{ .child_type = &integer_type, .is_const = true } };
    const declaration: zast.Container = .{ .kind = .{ .@"struct" = .{} }, .members = &.{
        .{ .field = .{
            .name = "message",
            .type_expression = .{ .pointer_type = .{
                .kind = .{ .slice = null },
                .child_type = &byte_type,
                .is_const = true,
            } },
            .value = .{ .string_literal = "\"hello\"" },
        } },
        .{ .field = .{
            .name = "count_ptr",
            .type_expression = .{ .optional_type = &pointer_type },
            .value = .{ .identifier = "null" },
        } },
    } };
    try expectRendered(&declaration, "Generated",
        \\pub const Generated = struct {
        \\    message: []const u8 = "hello",
        \\    count_ptr: ?*const u32 = null,
        \\};
    );
}

test "struct layout selects automatic extern or packed headers" {
    const members = [_]zast.Container.Member{.{ .field = .{ .name = "value", .type_expression = .{ .identifier = "u8" } } }};
    const layouts = [_]zast.Container.Layout{ .automatic, .@"extern", .@"packed" };
    const expected_sources = [_][:0]const u8{
        "pub const Generated = struct { value: u8, };",
        "pub const Generated = extern struct { value: u8, };",
        "pub const Generated = packed struct { value: u8, };",
    };
    for (layouts, expected_sources) |layout, expected_source| {
        const declaration: zast.Container = .{
            .kind = .{ .@"struct" = .{ .layout = layout } },
            .members = &members,
        };
        try expectRendered(&declaration, "Generated", expected_source);
    }
}

test "namespace declarations can precede and follow one field group" {
    const declaration: zast.Container = .{ .kind = .{ .@"struct" = .{} }, .members = &.{
        .{ .declaration = .{
            .name = "default_count",
            .visibility = .public,
            .declaration = .{ .type_expression = .{ .identifier = "u32" }, .value = .{ .integer_literal = "7" } },
        } },
        .{ .field = .{
            .name = "count",
            .type_expression = .{ .identifier = "u32" },
            .value = .{ .identifier = "default_count" },
        } },
        .{ .declaration = .{
            .name = "counter",
            .visibility = .public,
            .declaration = .{ .kind = .variable, .type_expression = .{ .identifier = "u32" }, .value = .{ .integer_literal = "0" } },
        } },
    } };
    try expectRendered(&declaration, "Generated",
        \\pub const Generated = struct {
        \\    pub const default_count: u32 = 7;
        \\    count: u32 = default_count,
        \\    pub var counter: u32 = 0;
        \\};
    );
}

test "a function before fields still selects the final field comma layout" {
    const function: zast.FunctionDeclaration = .{
        .return_type = .{ .identifier = "u32" },
        .body = .{ .statements = &.{.{ .return_value = .{ .integer_literal = "1" } }} },
    };
    const declaration: zast.Container = .{ .kind = .{ .@"struct" = .{} }, .members = &.{
        .{ .function = .{ .name = "version", .declaration = &function, .visibility = .public } },
        .{ .field = .{ .name = "value", .type_expression = .{ .identifier = "u8" } } },
    } };
    try expectRendered(&declaration, "Generated",
        \\pub const Generated = struct {
        \\    pub fn version() u32 {
        \\        return 1;
        \\    }
        \\    value: u8,
        \\};
    );
}

const AnonymousStruct = struct {
    declaration: *const zast.Container,

    pub fn emit(description: AnonymousStruct, allocator: std.mem.Allocator, context: *zast.AstContext, name: []const u8, visibility: zast.Declaration.Visibility) !void {
        if (visibility == .public) _ = try context.token(allocator, .keyword_pub, null);
        const declaration_token = try context.token(allocator, .keyword_const, null);
        _ = try context.token(allocator, .identifier, name);
        _ = try context.token(allocator, .equal, null);
        const type_node = try context.emitType(allocator, description.declaration);
        try std.testing.expectEqual(@as(usize, 0), context.declarations.items.len);
        _ = try context.token(allocator, .semicolon, null);
        const declaration_node = try context.addNode(allocator, .simple_var_decl, declaration_token, .{
            .opt_node_and_opt_node = .{ .none, type_node.toOptional() },
        });
        try context.declarations.append(allocator, @backingInt(declaration_node));
    }
};

test "emitType returns an unregistered struct expression for another construct" {
    const declaration: zast.Container = .{ .kind = .{ .@"struct" = .{} }, .members = &.{.{ .field = .{
        .name = "count",
        .type_expression = .{ .identifier = "u32" },
    } }} };
    try expectRendered(AnonymousStruct{ .declaration = &declaration }, "Alias", "pub const Alias = struct { count: u32, };");
}

test "struct errors are rejected before any AST writes even through borrowed aliases" {
    const allocator = std.testing.allocator;
    var parameters = [_]zast.FunctionDeclaration.Parameter{.{
        .name = "value",
        .type_spec = .{ .explicit = .{ .identifier = "u32" } },
    }};
    const method: zast.FunctionDeclaration = .{ .parameters = &parameters };
    const invalid_structures = [_]zast.Container{
        .{ .kind = .{ .@"struct" = .{} }, .members = &.{.{ .field = .{ .name = "missing" } }} },
        .{ .kind = .{ .@"struct" = .{} }, .members = &.{
            .{ .field = .{ .name = "first", .type_expression = .{ .identifier = "u32" } } },
            .{ .declaration = .{ .name = "answer", .declaration = .{ .value = .{ .integer_literal = "42" } } } },
            .{ .field = .{ .name = "second", .type_expression = .{ .identifier = "u32" } } },
        } },
        .{ .kind = .{ .@"struct" = .{} }, .members = &.{.{ .function = .{ .name = "invalid", .declaration = &method } }} },
    };
    parameters[0].name = null;
    const expected_errors = [_]anyerror{ error.MissingFieldType, error.NonContiguousFields, error.MissingParameterName };
    for (invalid_structures, expected_errors) |declaration, expected_error| {
        var context: zast.AstContext = .{};
        defer context.deinit(allocator);
        _ = try context.addNode(allocator, .root, 0, undefined);
        try std.testing.expectError(expected_error, context.emitType(allocator, declaration));
        try std.testing.expectError(expected_error, context.emitDecl(allocator, declaration, "Invalid", .public));
        try std.testing.expectEqual(@as(usize, 1), context.nodes.len);
        try std.testing.expectEqual(@as(usize, 0), context.tokens.len);
        try std.testing.expectEqual(@as(usize, 0), context.source.items.len);
        try std.testing.expectEqual(@as(usize, 0), context.extra_data.items.len);
        try std.testing.expectEqual(@as(usize, 0), context.declarations.items.len);
    }
}

test "struct and field names support escaped Zig identifiers" {
    const declaration: zast.Container = .{ .kind = .{ .@"struct" = .{} }, .members = &.{.{ .field = .{
        .name = "@\"error\"",
        .type_expression = .{ .identifier = "u32" },
        .value = .{ .integer_literal = "1" },
    } }} };
    try expectRendered(&declaration, "@\"struct\"", "pub const @\"struct\" = struct { @\"error\": u32 = 1, };");
}

fn allocationScenario(allocator: std.mem.Allocator) !void {
    const value: zast.Expression = .{ .identifier = "value" };
    const amount: zast.Expression = .{ .identifier = "amount" };
    const method: zast.FunctionDeclaration = .{
        .parameters = &.{
            .{ .name = "value", .type_spec = .{ .explicit = .{ .identifier = "u32" } } },
            .{ .name = "amount", .type_spec = .{ .explicit = .{ .identifier = "u5" } } },
        },
        .return_type = .{ .identifier = "u32" },
        .body = .{ .statements = &.{
            .{ .declaration = .{ .name = "shifted", .declaration = .{ .value = .{ .binary = .{
                .operator = .shl,
                .left = &value,
                .right = &amount,
            } } } } },
            .{ .declaration = .{ .name = "result", .declaration = .{ .value = .{ .identifier = "shifted" } } } },
            .{ .return_value = .{ .identifier = "result" } },
        } },
    };
    const members = [_]zast.Container.Member{
        .{ .field = .{ .name = "answer", .type_expression = .{ .identifier = "u32" }, .value = .{ .integer_literal = "65" } } },
        .{ .function = .{ .name = "shift", .declaration = &method, .visibility = .public } },
    };
    const declaration: zast.Container = .{ .kind = .{ .@"struct" = .{} }, .members = &members };
    const rendered = try helpers.renderNamedDescription(allocator, &declaration, "Reading", .public);
    defer allocator.free(rendered);
}

test "struct and method emission clean up allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationScenario, .{});
}

fn expectStructTag(tree: *const std.zig.Ast, expected_tag: std.zig.Ast.Node.Tag) !void {
    const decl_node = tree.rootDecls()[0];
    const struct_node = tree.fullVarDecl(decl_node).?.ast.init_node.unwrap().?;
    try std.testing.expectEqual(expected_tag, tree.nodeTag(struct_node));
}

test "packed structs with explicit backing types match parser and container_decl_arg tags" {
    const allocator = std.testing.allocator;
    const byte_type: zast.Expression = .{ .identifier = "u8" };
    const half_type: zast.Expression = .{ .identifier = "u16" };
    const word_type: zast.Expression = .{ .identifier = "u32" };
    const wide_type: zast.Expression = .{ .identifier = "u64" };
    const this_type: zast.Expression = .{ .builtin_call = .{ .name = "@This" } };
    const bitcast_self: zast.Expression = .{ .builtin_call = .{
        .name = "@bitCast",
        .arguments = &.{.{ .identifier = "self" }},
    } };
    const as_raw: zast.FunctionDeclaration = .{
        .parameters = &.{.{ .name = "self", .type_spec = .{ .explicit = this_type } }},
        .return_type = wide_type,
        .body = .{ .statements = &.{.{ .return_value = bitcast_self }} },
    };

    const PackedCase = struct {
        declaration: zast.Container,
        name: []const u8,
        tag: std.zig.Ast.Node.Tag,
        source: [:0]const u8,
    };
    const cases = [_]PackedCase{
        .{
            .declaration = .{
                .kind = .{ .@"struct" = .{ .layout = .@"packed", .backing_type = word_type } },
            },
            .name = "EmptyWord",
            .tag = .container_decl_arg,
            .source = "pub const EmptyWord = packed struct(u32) {};",
        },
        .{
            .declaration = .{
                .kind = .{ .@"struct" = .{ .layout = .@"packed", .backing_type = wide_type } },
            },
            .name = "EmptyWide",
            .tag = .container_decl_arg,
            .source = "pub const EmptyWide = packed struct(u64) {};",
        },
        .{
            .declaration = .{
                .kind = .{ .@"struct" = .{ .layout = .@"packed", .backing_type = word_type } },
                .members = &.{
                    .{ .field = .{ .name = "version", .type_expression = byte_type } },
                    .{ .field = .{ .name = "flags", .type_expression = byte_type } },
                    .{ .field = .{ .name = "length", .type_expression = half_type } },
                },
            },
            .name = "Header",
            .tag = .container_decl_arg_trailing,
            .source =
            \\pub const Header = packed struct(u32) {
            \\    version: u8,
            \\    flags: u8,
            \\    length: u16,
            \\};
            ,
        },
        .{
            .declaration = .{
                .kind = .{ .@"struct" = .{ .layout = .@"packed", .backing_type = wide_type } },
                .members = &.{
                    .{ .field = .{ .name = "low", .type_expression = word_type } },
                    .{ .field = .{ .name = "high", .type_expression = word_type } },
                    .{ .function = .{
                        .name = "toInt",
                        .declaration = &as_raw,
                        .visibility = .public,
                    } },
                },
            },
            .name = "WideWord",
            .tag = .container_decl_arg,
            .source =
            \\pub const WideWord = packed struct(u64) {
            \\    low: u32,
            \\    high: u32,
            \\    pub fn toInt(self: @This()) u64 {
            \\        return @bitCast(self);
            \\    }
            \\};
            ,
        },
        .{
            .declaration = .{
                .kind = .{ .@"struct" = .{ .layout = .@"packed", .backing_type = wide_type } },
                .members = &.{
                    .{ .field = .{ .name = "low", .type_expression = word_type } },
                    .{ .field = .{ .name = "high", .type_expression = word_type } },
                    .{ .declaration = .{
                        .name = "bit_width",
                        .visibility = .public,
                        .declaration = .{
                            .type_expression = byte_type,
                            .value = .{ .integer_literal = "64" },
                        },
                    } },
                },
            },
            .name = "TaggedWord",
            .tag = .container_decl_arg_trailing,
            .source =
            \\pub const TaggedWord = packed struct(u64) {
            \\    low: u32,
            \\    high: u32,
            \\    pub const bit_width: u8 = 64;
            \\};
            ,
        },
    };

    for (cases) |case| {
        var owned = try helpers.emitOwnedDeclaration(
            allocator,
            &case.declaration,
            case.name,
            .public,
        );
        defer owned.deinit(allocator);
        try expectStructTag(&owned.tree, case.tag);
        try helpers.expectConstructedAst(allocator, &owned.tree, case.source);
    }

    // Anonymous emitType preserves packed struct(u32) layout as an expression.
    const anon_packed: zast.Container = .{
        .kind = .{ .@"struct" = .{ .layout = .@"packed", .backing_type = word_type } },
        .members = &.{.{ .field = .{ .name = "value", .type_expression = word_type } }},
    };
    var anon_owned = try helpers.emitOwnedDeclaration(
        allocator,
        zast.Declaration{ .value = zast.Expression.fromType(&anon_packed) },
        "Alias",
        .public,
    );
    defer anon_owned.deinit(allocator);
    try expectStructTag(&anon_owned.tree, .container_decl_arg_trailing);
    try helpers.expectConstructedAst(
        allocator,
        &anon_owned.tree,
        \\pub const Alias = packed struct(u32) {
        \\    value: u32,
        \\};
        ,
    );
}

test "Builder.create builds packed structs with explicit backing types" {
    const allocator = std.testing.allocator;
    var builder = zast.Builder.init(allocator);
    defer builder.deinit();

    const byte_type = try builder.identRaw("u8");
    const half_type = try builder.identRaw("u16");
    const word_type = try builder.identRaw("u32");
    const wide_type = try builder.identRaw("u64");

    // Empty packed struct(u32) selects .container_decl_arg; external backing is deep-copied.
    var stack_backing: zast.Expression = .{ .identifier = "u32" };
    const empty_packed = try builder.create(zast.Container, .{
        .kind = .{ .@"struct" = .{ .layout = .@"packed", .backing_type = &stack_backing } },
        .members = &.{},
    });
    stack_backing = .{ .identifier = "u64" };
    var empty_owned = try helpers.emitOwnedDeclaration(
        allocator,
        empty_packed,
        "EmptyBits",
        .public,
    );
    defer empty_owned.deinit(allocator);
    try expectStructTag(&empty_owned.tree, .container_decl_arg);
    try helpers.expectConstructedAst(
        allocator,
        &empty_owned.tree,
        "pub const EmptyBits = packed struct(u32) {};",
    );

    // Fields-only packed struct(u32) selects .container_decl_arg_trailing.
    const header = try builder.create(zast.Container, .{
        .kind = .{ .@"struct" = .{ .layout = .@"packed", .backing_type = word_type } },
        .members = &.{
            .{ .field = .{ .name = "version", .type_expression = byte_type } },
            .{ .field = .{ .name = "flags", .type_expression = byte_type } },
            .{ .field = .{ .name = "length", .type_expression = half_type } },
        },
    });
    var header_owned = try helpers.emitOwnedDeclaration(allocator, header, "PacketHeader", .public);
    defer header_owned.deinit(allocator);
    try expectStructTag(&header_owned.tree, .container_decl_arg_trailing);
    try helpers.expectConstructedAst(
        allocator,
        &header_owned.tree,
        \\pub const PacketHeader = packed struct(u32) {
        \\    version: u8,
        \\    flags: u8,
        \\    length: u16,
        \\};
        ,
    );

    // Fields + method in packed struct(u64) selects .container_decl_arg.
    const self_type = try builder.builtinCall("@This", &.{});
    const get_low = try builder.func(&.{
        try builder.param("self", self_type, .{}),
    }, word_type, &.{
        try builder.stmtReturn(try builder.field(try builder.ident("self"), "low")),
    }, .{});
    const wide_with_method = try builder.create(zast.Container, .{
        .kind = .{ .@"struct" = .{ .layout = .@"packed", .backing_type = wide_type } },
        .members = &.{
            .{ .field = .{ .name = "low", .type_expression = word_type } },
            .{ .field = .{ .name = "high", .type_expression = word_type } },
            .{ .function = .{ .name = "getLow", .declaration = get_low, .visibility = .public } },
        },
    });
    var method_owned = try helpers.emitOwnedDeclaration(
        allocator,
        wide_with_method,
        "SplitWord",
        .public,
    );
    defer method_owned.deinit(allocator);
    try expectStructTag(&method_owned.tree, .container_decl_arg);
    try helpers.expectConstructedAst(
        allocator,
        &method_owned.tree,
        \\pub const SplitWord = packed struct(u64) {
        \\    low: u32,
        \\    high: u32,
        \\    pub fn getLow(self: @This()) u32 {
        \\        return self.low;
        \\    }
        \\};
        ,
    );
}

test "backing_type on automatic or extern structs fails pre-write with Validation parity" {
    const allocator = std.testing.allocator;
    const testing = std.testing;
    const word_type: zast.Expression = .{ .identifier = "u32" };

    for ([_]zast.Container.Layout{ .automatic, .@"extern" }) |layout| {
        const invalid: zast.Container = .{
            .kind = .{ .@"struct" = .{ .layout = layout, .backing_type = word_type } },
            .members = &.{.{ .field = .{ .name = "value", .type_expression = word_type } }},
        };

        var raw_ctx = try zast.AstContext.init(allocator);
        defer raw_ctx.deinit(allocator);
        try testing.expectError(
            error.UnexpectedBackingType,
            raw_ctx.emitType(allocator, invalid),
        );
        try testing.expectError(
            error.UnexpectedBackingType,
            raw_ctx.emitDecl(allocator, invalid, "Invalid", .public),
        );
        try helpers.expectUntouchedContext(&raw_ctx);

        try helpers.expectValidationRejected(
            &invalid,
            error.UnexpectedBackingType,
            .invalid_descriptor,
            "backing_type",
        );
        try helpers.expectCheckedRejected(&invalid, "Invalid", error.UnexpectedBackingType);
    }
}

fn packedAllocationScenario(backing_allocator: std.mem.Allocator) !void {
    var allocator_state = std.testing.FailingAllocator.init(
        backing_allocator,
        .{ .resize_fail_index = 0 },
    );
    const allocator = allocator_state.allocator();

    var builder = zast.Builder.init(allocator);
    defer builder.deinit();

    const byte_type = try builder.identRaw("u8");
    const half_type = try builder.identRaw("u16");
    const word_type = try builder.identRaw("u32");
    const header = try builder.create(zast.Container, .{
        .kind = .{ .@"struct" = .{ .layout = .@"packed", .backing_type = word_type } },
        .members = &.{
            .{ .field = .{ .name = "version", .type_expression = byte_type } },
            .{ .field = .{ .name = "flags", .type_expression = byte_type } },
            .{ .field = .{ .name = "length", .type_expression = half_type } },
        },
    });
    const rendered = try helpers.renderNamedDescription(allocator, header, "PacketHeader", .public);
    defer allocator.free(rendered);
}

test "packed struct emission cleans up allocation failures" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        packedAllocationScenario,
        .{},
    );
}
