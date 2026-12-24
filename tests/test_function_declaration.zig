//! Function declarations, anonymous prototypes, methods, and composed bodies.
//!
//! ## Coverage
//!
//! - Borrowed parameters, pointer constness, and zero through three parameters.
//! - Anonymous prototypes, methods, comptime parameters, and composed types.
//! - Local declarations, nested blocks, assignments, returns, and `try` precedence.
//! - AST links, statement ranges, token spellings, and raw-source reparsing.
//! - Function modifiers (`inline`, `noinline`, `export`, `extern`, `extern "c"`),
//!   `noalias` parameters, inferred error sets (`!T`), `align`, and `callconv`.
//! - Parameter/modifier validation, `Builder.func`, and OOM sweeps.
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
const helpers = @import("helpers.zig");

fn expectRendered(description: anytype, name: []const u8, expected_source: [:0]const u8) !void {
    const allocator = std.testing.allocator;
    const rendered = try helpers.renderNamedDescription(allocator, description, name, .public);
    defer allocator.free(rendered);
    try helpers.expectFormattedSource(allocator, expected_source, rendered);
}

test "function declaration borrows parameters and supports deferred assignment" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const builder_allocator = arena.allocator();
    const statements = [_]zast.Block.Statement{.{ .return_value = .{ .identifier = "changed" } }};
    var parameters: std.ArrayList(zast.FunctionDeclaration.Parameter) = .empty;
    try parameters.append(builder_allocator, .{
        .name = "original",
        .type_spec = .{ .explicit = .{ .identifier = "u32" } },
    });
    const fixed_function: zast.FunctionDeclaration = .{
        .parameters = parameters.items,
        .return_type = .{ .identifier = "u32" },
        .body = .{ .statements = &statements },
    };
    try std.testing.expect(fixed_function.parameters.ptr == parameters.items.ptr);
    parameters.items[0].name = "changed";
    try expectRendered(&fixed_function, "identity", "pub fn identity(changed: u32) u32 { return changed; }");

    var mutable_function: zast.FunctionDeclaration = .{
        .return_type = .{ .identifier = "u32" },
        .body = .{ .statements = &statements },
    };
    mutable_function.parameters = parameters.items;
    try expectRendered(&mutable_function, "identity", "pub fn identity(changed: u32) u32 { return changed; }");
    const empty_function: zast.FunctionDeclaration = .{};
    try expectRendered(&empty_function, "noop", "pub fn noop() void {}");
}

test "zero through three typed parameters render simple and multi prototypes" {
    const byte_type: zast.Expression = .{ .identifier = "u8" };
    const parameters = [_]zast.FunctionDeclaration.Parameter{
        .{ .name = "_", .type_spec = .{ .explicit = .{ .identifier = "u32" } } },
        .{ .name = "_", .type_spec = .{ .explicit = .{ .identifier = "bool" } } },
        .{ .name = "_", .type_spec = .{ .explicit = .{ .pointer_type = .{ .child_type = &byte_type, .is_const = true } } } },
    };
    const expected_sources = [_][:0]const u8{
        "pub fn noop() void {}",
        "pub fn noop(_: u32) void {}",
        "pub fn noop(_: u32, _: bool) void {}",
        "pub fn noop(_: u32, _: bool, _: *const u8) void {}",
    };
    for (expected_sources, 0..) |expected_source, parameter_count| {
        const declaration: zast.FunctionDeclaration = .{ .parameters = parameters[0..parameter_count] };
        try expectRendered(&declaration, "noop", expected_source);
    }
}

test "function return expressions compose with parameters and pointer types" {
    const value: zast.Expression = .{ .identifier = "value" };
    const amount: zast.Expression = .{ .identifier = "amount" };
    const shift_function: zast.FunctionDeclaration = .{
        .parameters = &.{
            .{ .name = "value", .type_spec = .{ .explicit = .{ .identifier = "u32" } } },
            .{ .name = "amount", .type_spec = .{ .explicit = .{ .identifier = "u5" } } },
        },
        .return_type = .{ .identifier = "u32" },
        .body = .{ .statements = &.{.{ .return_value = .{ .binary = .{
            .operator = .shl,
            .left = &value,
            .right = &amount,
        } } }} },
    };
    try expectRendered(&shift_function, "shift", "pub fn shift(value: u32, amount: u5) u32 { return value << amount; }");

    const integer_type: zast.Expression = .{ .identifier = "u32" };
    const pointer_type: zast.Expression = .{ .pointer_type = .{ .child_type = &integer_type, .is_const = true } };
    const optional_pointer: zast.Expression = .{ .optional_type = &pointer_type };
    const pointer_function: zast.FunctionDeclaration = .{
        .parameters = &.{.{ .name = "value", .type_spec = .{ .explicit = optional_pointer } }},
        .return_type = optional_pointer,
        .body = .{ .statements = &.{.{ .return_value = value }} },
    };
    try expectRendered(&pointer_function, "identity", "pub fn identity(value: ?*const u32) ?*const u32 { return value; }");
}

test "local declarations remain in their block and longer bodies use a member range" {
    const statements = [_]zast.Block.Statement{
        .{ .declaration = .{ .name = "first", .declaration = .{
            .type_expression = .{ .identifier = "u32" },
            .value = .{ .integer_literal = "42" },
        } } },
        .{ .declaration = .{ .name = "second", .declaration = .{ .value = .{ .identifier = "first" } } } },
        .{ .declaration = .{ .name = "third", .declaration = .{ .value = .{ .identifier = "second" } } } },
        .{ .return_value = .{ .identifier = "third" } },
    };
    const declaration: zast.FunctionDeclaration = .{ .return_type = .{ .identifier = "u32" }, .body = .{ .statements = &statements } };
    try expectRendered(&declaration, "answer",
        \\pub fn answer() u32 {
        \\    const first: u32 = 42;
        \\    const second = first;
        \\    const third = second;
        \\    return third;
        \\}
    );

    var context: zast.AstContext = .{};
    defer context.deinit(std.testing.allocator);
    _ = try context.addNode(std.testing.allocator, .root, 0, undefined);
    try context.emitDecl(std.testing.allocator, declaration, "answer", .private);
    try std.testing.expectEqual(@as(usize, 1), context.declarations.items.len);
    try std.testing.expect(std.mem.startsWith(u8, context.source.items, "fn answer"));
    const terminated = try std.testing.allocator.dupeSentinel(u8, context.source.items, 0);
    defer std.testing.allocator.free(terminated);
    var reparsed = try std.zig.Ast.parse(std.testing.allocator, terminated, .{ .mode = .zig });
    defer reparsed.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), reparsed.errors.len);
    const rendered_raw = try reparsed.renderAlloc(std.testing.allocator);
    defer std.testing.allocator.free(rendered_raw);
    const rendered_ast = try helpers.renderNamedDescription(std.testing.allocator, &declaration, "answer", .private);
    defer std.testing.allocator.free(rendered_ast);
    try std.testing.expectEqualStrings(rendered_raw, rendered_ast);
}

test "nested blocks preserve outer ranges and trailing brace variants" {
    const base: zast.Expression = .{ .identifier = "base" };
    const amount: zast.Expression = .{ .identifier = "amount" };
    const nested_body: zast.Block = .{ .statements = &.{
        .{ .declaration = .{ .name = "shifted", .declaration = .{ .value = .{ .binary = .{
            .operator = .shl,
            .left = &base,
            .right = &amount,
        } } } } },
        .{ .declaration = .{ .name = "copied", .declaration = .{ .value = .{ .identifier = "shifted" } } } },
        .{ .return_value = .{ .identifier = "copied" } },
    } };
    const declaration: zast.FunctionDeclaration = .{
        .return_type = .{ .identifier = "u32" },
        .body = .{ .statements = &.{
            .{ .declaration = .{ .name = "base", .declaration = .{ .type_expression = .{ .identifier = "u32" }, .value = .{ .integer_literal = "1" } } } },
            .{ .declaration = .{ .name = "amount", .declaration = .{ .type_expression = .{ .identifier = "u5" }, .value = .{ .integer_literal = "4" } } } },
            .{ .block = &nested_body },
        } },
    };
    try expectRendered(&declaration, "nested",
        \\pub fn nested() u32 {
        \\    const base: u32 = 1;
        \\    const amount: u5 = 4;
        \\    {
        \\        const shifted = base << amount;
        \\        const copied = shifted;
        \\        return copied;
        \\    }
        \\}
    );
    const inner: zast.Block = .{ .statements = &.{.{ .return_value = .{ .integer_literal = "42" } }} };
    const single_block: zast.FunctionDeclaration = .{
        .return_type = .{ .identifier = "u32" },
        .body = .{ .statements = &.{.{ .block = &inner }} },
    };
    try expectRendered(&single_block, "nested", "pub fn nested() u32 { { return 42; } }");
}

test "void functions support expression statements and bare returns" {
    const declaration: zast.FunctionDeclaration = .{
        .parameters = &.{.{ .name = "nothing", .type_spec = .{ .explicit = .{ .identifier = "void" } } }},
        .body = .{ .statements = &.{
            .{ .expression = .{ .identifier = "nothing" } },
            .{ .return_value = null },
        } },
    };
    try expectRendered(&declaration, "consume", "pub fn consume(nothing: void) void { nothing; return; }");
}

test "try preserves prefix and suffix precedence inside function returns" {
    const decode_function: zast.Expression = .{ .identifier = "decode" };
    const decode_call: zast.Expression = .{ .call = .{ .callee = &decode_function } };
    const unwrapped: zast.Expression = .{ .unary = .{ .operator = .@"try", .operand = &decode_call } };
    const shift_amount: zast.Expression = .{ .integer_literal = "1" };
    const shifted: zast.Expression = .{ .binary = .{
        .operator = .shl,
        .left = &decode_call,
        .right = &shift_amount,
    } };
    const member: zast.Expression = .{ .field_access = .{ .base = &decode_call, .name = "value" } };
    const result_type: zast.Expression = .{ .identifier = "u32" };
    const error_type: zast.Expression = .{ .identifier = "anyerror" };
    const cases = [_]struct { expression: zast.Expression, spelling: []const u8 }{
        .{ .expression = unwrapped, .spelling = "try decode()" },
        .{ .expression = .{ .field_access = .{ .base = &unwrapped, .name = "value" } }, .spelling = "(try decode()).value" },
        .{ .expression = .{ .call = .{ .callee = &unwrapped } }, .spelling = "(try decode())()" },
        .{ .expression = .{ .unary = .{ .operator = .negation, .operand = &unwrapped } }, .spelling = "-try decode()" },
        .{ .expression = .{ .unary = .{ .operator = .@"try", .operand = &shifted } }, .spelling = "try (decode() << 1)" },
        .{ .expression = .{ .unary = .{ .operator = .@"try", .operand = &unwrapped } }, .spelling = "try try decode()" },
        .{ .expression = .{ .unary = .{ .operator = .@"try", .operand = &member } }, .spelling = "try decode().value" },
    };
    // Unresolved decode signatures deliberately exercise distinct parse shapes.
    for (cases) |case| {
        const declaration: zast.FunctionDeclaration = .{
            .return_type = .{ .error_union_type = .{ .error_set = &error_type, .payload_type = &result_type } },
            .body = .{ .statements = &.{.{ .return_value = case.expression }} },
        };
        const expected = try std.fmt.allocPrintSentinel(std.testing.allocator, "pub fn read() anyerror!u32 {{ return {s}; }}", .{case.spelling}, 0);
        defer std.testing.allocator.free(expected);
        try expectRendered(&declaration, "read", expected);
    }
}

test "assignments link target and try nodes in inline and ranged blocks" {
    const allocator = std.testing.allocator;
    const builder: zast.Expression = .{ .identifier = "builder" };
    const decode_function: zast.Expression = .{ .identifier = "decode" };
    const decode_call: zast.Expression = .{ .call = .{
        .callee = &decode_function,
        .arguments = &.{ .{ .identifier = "first" }, .{ .identifier = "second" }, .{ .identifier = "third" } },
    } };
    const assignment: zast.Block.Statement = .{ .assignment = .{
        .target = .{ .field_access = .{ .base = &builder, .name = "force_defaults" } },
        .value = .{ .unary = .{ .operator = .@"try", .operand = &decode_call } },
    } };
    const statements: [3]zast.Block.Statement = @splat(assignment);
    for (1..4) |statement_count| {
        var context: zast.AstContext = .{};
        defer context.deinit(allocator);
        _ = try context.addNode(allocator, .root, 0, undefined);
        const declaration: zast.FunctionDeclaration = .{ .body = .{ .statements = statements[0..statement_count] } };
        try context.emitDecl(allocator, declaration, "write", .public);
        var tree = try context.finish(allocator);
        const source = tree.source;
        defer allocator.free(source);
        defer tree.deinit(allocator);
        const body_node = tree.nodeData(tree.rootDecls()[0]).node_and_node[1];
        const expected_tag: std.zig.Ast.Node.Tag = if (statement_count <= 2) .block_two_semicolon else .block_semicolon;
        try std.testing.expectEqual(expected_tag, tree.nodeTag(body_node));
        var statement_buffer: [2]std.zig.Ast.Node.Index = undefined;
        const statement_nodes = tree.blockStatements(&statement_buffer, body_node).?;
        try std.testing.expectEqual(statement_count, statement_nodes.len);
        for (statement_nodes) |statement_node| {
            try std.testing.expectEqual(.assign, tree.nodeTag(statement_node));
            try std.testing.expectEqual(.equal, tree.tokenTag(tree.nodeMainToken(statement_node)));
            const target_node, const value_node = tree.nodeData(statement_node).node_and_node;
            try std.testing.expectEqual(.field_access, tree.nodeTag(target_node));
            const base_node, const member_token = tree.nodeData(target_node).node_and_token;
            try std.testing.expectEqualStrings("builder", tree.tokenSlice(tree.nodeMainToken(base_node)));
            try std.testing.expectEqualStrings("force_defaults", tree.tokenSlice(member_token));
            try std.testing.expectEqual(.@"try", tree.nodeTag(value_node));
            try std.testing.expectEqual(.keyword_try, tree.tokenTag(tree.nodeMainToken(value_node)));
            const call_node = tree.nodeData(value_node).node;
            var argument_buffer: [1]std.zig.Ast.Node.Index = undefined;
            const arguments = tree.fullCall(&argument_buffer, call_node).?.ast.params;
            try std.testing.expectEqual(@as(usize, 3), arguments.len);
            for (arguments, [_][]const u8{ "first", "second", "third" }) |argument_node, expected_name| {
                try std.testing.expectEqualStrings(expected_name, tree.tokenSlice(tree.nodeMainToken(argument_node)));
            }
            try std.testing.expectEqual(.semicolon, tree.tokenTag(tree.lastToken(statement_node) + 1));
        }
        // Parse raw spellings independently to catch mismatched tokens or links.
        var parsed = try std.zig.Ast.parse(allocator, source, .{});
        defer parsed.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 0), parsed.errors.len);
        try std.testing.expectEqualSlices(std.zig.Token.Tag, parsed.tokens.items(.tag), tree.tokens.items(.tag));
        const rendered = try tree.renderAlloc(allocator);
        defer allocator.free(rendered);
        try helpers.expectFormattedSource(allocator, source, rendered);
        try std.testing.expectEqual(@as(usize, 1), tree.rootDecls().len);
    }
}

test "generic functions compose try in declarations assignments statements and returns" {
    const value_type: zast.Expression = .{ .identifier = "Value" };
    const error_type: zast.Expression = .{ .identifier = "anyerror" };
    const decode_call: zast.Expression = .{ .call = .{
        .callee = &.{ .identifier = "decode" },
        .arguments = &.{value_type},
    } };
    const check_call: zast.Expression = .{ .call = .{
        .callee = &.{ .identifier = "check" },
        .arguments = &.{.{ .identifier = "result" }},
    } };
    const declaration: zast.FunctionDeclaration = .{
        .parameters = &.{.{
            .name = "Value",
            .qualifier = .@"comptime",
            .type_spec = .{ .explicit = .{ .identifier = "type" } },
        }},
        .return_type = .{ .error_union_type = .{ .error_set = &error_type, .payload_type = &value_type } },
        .body = .{ .statements = &.{
            .{ .declaration = .{ .name = "result", .declaration = .{
                .kind = .variable,
                .value = .{ .unary = .{ .operator = .@"try", .operand = &decode_call } },
            } } },
            .{ .assignment = .{
                .target = .{ .identifier = "result" },
                .value = .{ .unary = .{ .operator = .@"try", .operand = &decode_call } },
            } },
            .{ .assignment = .{
                .target = .{ .identifier = "_" },
                .value = .{ .unary = .{ .operator = .@"try", .operand = &decode_call } },
            } },
            .{ .expression = .{ .unary = .{ .operator = .@"try", .operand = &check_call } } },
            .{ .return_value = .{ .unary = .{ .operator = .@"try", .operand = &decode_call } } },
        } },
    };
    try expectRendered(&declaration, "read",
        \\pub fn read(comptime Value: type) anyerror!Value {
        \\    var result = try decode(Value);
        \\    result = try decode(Value);
        \\    _ = try decode(Value);
        \\    try check(result);
        \\    return try decode(Value);
        \\}
    );
}

test "comptime field names determine later parameter types in setters" {
    const record_type: zast.Expression = .{ .identifier = "Record" };
    const byte_type: zast.Expression = .{ .identifier = "u8" };
    const field_name: zast.Expression = .{ .identifier = "field" };
    const declaration: zast.FunctionDeclaration = .{
        .parameters = &.{
            .{
                .name = "Record",
                .qualifier = .@"comptime",
                .type_spec = .{ .explicit = .{ .identifier = "type" } },
            },
            .{
                .name = "record",
                .type_spec = .{ .explicit = .{ .pointer_type = .{ .child_type = &record_type } } },
            },
            .{
                .name = "field",
                .qualifier = .@"comptime",
                .type_spec = .{ .explicit = .{ .pointer_type = .{
                    .kind = .{ .slice = null },
                    .child_type = &byte_type,
                    .is_const = true,
                } } },
            },
            .{ .name = "value", .type_spec = .{ .explicit = .{ .builtin_call = .{
                .name = "@FieldType",
                .arguments = &.{ record_type, field_name },
            } } } },
        },
        .body = .{ .statements = &.{.{ .assignment = .{
            .target = .{ .builtin_call = .{
                .name = "@field",
                .arguments = &.{ .{ .identifier = "record" }, field_name },
            } },
            .value = .{ .identifier = "value" },
        } }} },
    };
    try expectRendered(&declaration, "setField",
        \\pub fn setField(comptime Record: type, record: *Record, comptime field: []const u8, value: @FieldType(Record, field)) void {
        \\    @field(record, field) = value;
        \\}
    );
}

test "try and assignments propagate child emission errors" {
    const invalid: zast.Container = .{
        .kind = .{ .@"enum" = .{ .backing_type = null, .non_exhaustive = true } },
    };
    const invalid_expression = zast.Expression.fromType(&invalid);
    const statements = [_]zast.Block.Statement{
        .{ .expression = .{ .unary = .{ .operator = .@"try", .operand = &invalid_expression } } },
        .{ .assignment = .{ .target = invalid_expression, .value = .{ .integer_literal = "0" } } },
        .{ .assignment = .{
            .target = .{ .identifier = "result" },
            .value = .{ .unary = .{ .operator = .@"try", .operand = &invalid_expression } },
        } },
    };
    for (statements) |statement| {
        var context: zast.AstContext = .{};
        defer context.deinit(std.testing.allocator);
        _ = try context.addNode(std.testing.allocator, .root, 0, undefined);
        try std.testing.expectError(error.MissingBackingType, context.emitNode(std.testing.allocator, statement));
        try std.testing.expectEqual(@as(usize, 0), context.declarations.items.len);
    }
}

const FunctionType = struct {
    declaration: *const zast.FunctionDeclaration,

    pub fn emit(description: FunctionType, allocator: std.mem.Allocator, context: *zast.AstContext, name: []const u8, visibility: zast.Declaration.Visibility) !void {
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

test "emitType embeds anonymous prototypes with named or unnamed parameters" {
    const unnamed: zast.FunctionDeclaration = .{
        .parameters = &.{
            .{ .type_spec = .{ .explicit = .{ .identifier = "u32" } } },
            .{ .type_spec = .{ .explicit = .{ .identifier = "bool" } } },
        },
        .return_type = .{ .identifier = "u32" },
    };
    try expectRendered(FunctionType{ .declaration = &unnamed }, "Callback", "pub const Callback = fn (u32, bool) u32;");
    const named: zast.FunctionDeclaration = .{
        .parameters = &.{.{ .name = "value", .type_spec = .{ .explicit = .{ .identifier = "u32" } } }},
        .return_type = .{ .identifier = "u32" },
    };
    try expectRendered(FunctionType{ .declaration = &named }, "Callback", "pub const Callback = fn (value: u32) u32;");
}

test "emitNode embeds a method whose prototype and body both use extra data" {
    const reading_type: zast.Expression = .{ .identifier = "Reading" };
    const receiver: zast.Expression = .{ .identifier = "self" };
    const field_value: zast.Expression = .{ .field_access = .{ .base = &receiver, .name = "answer" } };
    const amount: zast.Expression = .{ .identifier = "amount" };
    const declaration: zast.FunctionDeclaration = .{
        .parameters = &.{
            .{
                .name = "self",
                .type_spec = .{ .explicit = .{ .pointer_type = .{ .child_type = &reading_type, .is_const = true } } },
            },
            .{ .name = "amount", .type_spec = .{ .explicit = .{ .identifier = "u5" } } },
        },
        .return_type = .{ .identifier = "u32" },
        .body = .{ .statements = &.{
            .{ .declaration = .{ .name = "shifted", .declaration = .{ .value = .{ .binary = .{
                .operator = .shl,
                .left = &field_value,
                .right = &amount,
            } } } } },
            .{ .declaration = .{ .name = "result", .declaration = .{ .value = .{ .identifier = "shifted" } } } },
            .{ .return_value = .{ .identifier = "result" } },
        } },
    };
    const structure: zast.Container = .{
        .kind = .{ .@"struct" = .{} },
        .members = &.{
            .{ .field = .{
                .name = "answer",
                .type_expression = .{ .identifier = "u32" },
                .value = .{ .integer_literal = "65" },
            } },
            .{ .function = .{ .name = "read", .declaration = &declaration, .visibility = .public } },
        },
    };
    try expectRendered(&structure, "Reading",
        \\pub const Reading = struct {
        \\    answer: u32 = 65,
        \\    pub fn read(self: *const Reading, amount: u5) u32 {
        \\        const shifted = self.answer << amount;
        \\        const result = shifted;
        \\        return result;
        \\    }
        \\};
    );
}

test "missing definition parameter names are rejected before any AST writes" {
    const allocator = std.testing.allocator;
    var parameters = [_]zast.FunctionDeclaration.Parameter{.{
        .name = "value",
        .type_spec = .{ .explicit = .{ .identifier = "u32" } },
    }};
    const declaration: zast.FunctionDeclaration = .{ .parameters = &parameters };
    parameters[0].name = null;
    var context: zast.AstContext = .{};
    defer context.deinit(allocator);
    _ = try context.addNode(allocator, .root, 0, undefined);
    try std.testing.expectError(error.MissingParameterName, context.emitMember(allocator, declaration, "invalid", .public));
    try std.testing.expectError(error.MissingParameterName, context.emitDecl(allocator, declaration, "invalid", .public));
    try std.testing.expectEqual(@as(usize, 1), context.nodes.len);
    try std.testing.expectEqual(@as(usize, 0), context.tokens.len);
    try std.testing.expectEqual(@as(usize, 0), context.source.items.len);
    try std.testing.expectEqual(@as(usize, 0), context.extra_data.items.len);
    try std.testing.expectEqual(@as(usize, 0), context.declarations.items.len);
}

fn allocationScenario(backing_allocator: std.mem.Allocator) !void {
    // Force growing buffers to relocate while parent child ranges are live.
    var allocator_state = std.testing.FailingAllocator.init(backing_allocator, .{ .resize_fail_index = 0 });
    const allocator = allocator_state.allocator();
    const parameters = [_]zast.FunctionDeclaration.Parameter{
        .{ .name = "value", .type_spec = .{ .explicit = .{ .identifier = "u32" } } },
        .{ .name = "_", .qualifier = .@"comptime", .type_spec = .{ .explicit = .{ .identifier = "bool" } } },
        .{ .name = "_", .type_spec = .{ .explicit = .{ .identifier = "void" } } },
    };
    const decode_call: zast.Expression = .{ .call = .{
        .callee = &.{ .identifier = "decode" },
        .arguments = &.{ .{ .identifier = "value" }, .{ .integer_literal = "0" }, .{ .integer_literal = "1" } },
    } };
    const inner: zast.Block = .{ .statements = &.{
        .{ .declaration = .{ .name = "first", .declaration = .{ .kind = .variable, .value = .{ .identifier = "value" } } } },
        .{ .assignment = .{
            .target = .{ .identifier = "first" },
            .value = .{ .unary = .{ .operator = .@"try", .operand = &decode_call } },
        } },
        .{ .declaration = .{ .name = "second", .declaration = .{ .value = .{ .identifier = "first" } } } },
        .{ .return_value = .{ .identifier = "second" } },
    } };
    const declaration: zast.FunctionDeclaration = .{
        .parameters = &parameters,
        .return_type = .{ .identifier = "u32" },
        .body = .{ .statements = &.{.{ .block = &inner }} },
    };
    const rendered = try helpers.renderNamedDescription(allocator, &declaration, "identity", .public);
    defer allocator.free(rendered);
    const rendered_type = try helpers.renderNamedDescription(allocator, FunctionType{ .declaration = &declaration }, "Callback", .public);
    defer allocator.free(rendered_type);
}

test "function and block emission clean up allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationScenario, .{});
}

fn expectProtoLayout(
    tree: *const std.zig.Ast,
    proto_node: std.zig.Ast.Node.Index,
    expected_tag: std.zig.Ast.Node.Tag,
    expected_typed_len: usize,
) !void {
    try std.testing.expectEqual(expected_tag, tree.nodeTag(proto_node));
    var param_buffer: [1]std.zig.Ast.Node.Index = undefined;
    const full = tree.fullFnProto(&param_buffer, proto_node).?;
    try std.testing.expectEqual(expected_typed_len, full.ast.params.len);
}

test "function modifiers emit valid ASTs at root scope and as struct members" {
    const allocator = std.testing.allocator;
    const testing = std.testing;
    const word_type: zast.Expression = .{ .identifier = "u32" };
    const one_param = [_]zast.FunctionDeclaration.Parameter{
        .{ .name = "value", .type_spec = .{ .explicit = word_type } },
    };
    const return_value: zast.Block = .{
        .statements = &.{.{ .return_value = .{ .identifier = "value" } }},
    };

    const ModifierCase = struct {
        modifier: zast.FunctionDeclaration.Modifier,
        body: zast.Block,
        visibility: zast.Declaration.Visibility,
        is_extern: bool,
        source: [:0]const u8,
    };
    const cases = [_]ModifierCase{
        .{
            .modifier = .@"inline",
            .body = return_value,
            .visibility = .public,
            .is_extern = false,
            .source = "pub inline fn target(value: u32) u32 { return value; }",
        },
        .{
            .modifier = .@"noinline",
            .body = return_value,
            .visibility = .public,
            .is_extern = false,
            .source = "pub noinline fn target(value: u32) u32 { return value; }",
        },
        .{
            .modifier = .@"export",
            .body = return_value,
            .visibility = .public,
            .is_extern = false,
            .source = "pub export fn target(value: u32) u32 { return value; }",
        },
        .{
            .modifier = .{ .@"extern" = null },
            .body = .{},
            .visibility = .public,
            .is_extern = true,
            .source = "pub extern fn target(value: u32) u32;",
        },
        .{
            .modifier = .{ .@"extern" = "\"c\"" },
            .body = .{},
            .visibility = .private,
            .is_extern = true,
            .source = "extern \"c\" fn target(value: u32) u32;",
        },
    };

    for (cases) |case| {
        const declaration: zast.FunctionDeclaration = .{
            .modifier = case.modifier,
            .parameters = &one_param,
            .return_type = word_type,
            .body = case.body,
        };
        var owned = try helpers.emitOwnedDeclaration(
            allocator,
            &declaration,
            "target",
            case.visibility,
        );
        defer owned.deinit(allocator);
        const root_decl = owned.tree.rootDecls()[0];
        const proto_node = if (case.is_extern)
            root_decl
        else
            owned.tree.nodeData(root_decl).node_and_node[0];
        if (!case.is_extern) {
            try testing.expectEqual(std.zig.Ast.Node.Tag.fn_decl, owned.tree.nodeTag(root_decl));
        }
        try expectProtoLayout(&owned.tree, proto_node, .fn_proto_simple, 1);
        try helpers.expectConstructedAst(allocator, &owned.tree, case.source);
    }

    // Struct members: extern fn as final member must select .container_decl_trailing.
    const inline_method: zast.FunctionDeclaration = .{
        .modifier = .@"inline",
        .parameters = &one_param,
        .return_type = word_type,
        .body = return_value,
    };
    const noinline_method: zast.FunctionDeclaration = .{
        .modifier = .@"noinline",
        .parameters = &one_param,
        .return_type = word_type,
        .body = return_value,
    };
    const export_method: zast.FunctionDeclaration = .{
        .modifier = .@"export",
        .parameters = &one_param,
        .return_type = word_type,
        .body = return_value,
    };
    const bare_extern: zast.FunctionDeclaration = .{
        .modifier = .{ .@"extern" = null },
        .parameters = &one_param,
        .return_type = word_type,
    };
    const c_extern: zast.FunctionDeclaration = .{
        .modifier = .{ .@"extern" = "\"c\"" },
        .parameters = &one_param,
        .return_type = word_type,
    };

    const struct_cases = [_]struct {
        name: []const u8,
        declaration: zast.Container,
        tag: std.zig.Ast.Node.Tag,
        extern_members: []const usize = &.{},
        source: [:0]const u8,
    }{
        .{
            .name = "Bridge",
            .declaration = .{ .kind = .{ .@"struct" = .{} }, .members = &.{
                .{ .field = .{ .name = "seed", .type_expression = word_type } },
                .{ .function = .{
                    .name = "fast",
                    .declaration = &inline_method,
                    .visibility = .public,
                } },
                .{ .function = .{ .name = "slow", .declaration = &noinline_method } },
                .{ .function = .{
                    .name = "entry",
                    .declaration = &export_method,
                    .visibility = .public,
                } },
                .{ .function = .{
                    .name = "native",
                    .declaration = &bare_extern,
                    .visibility = .public,
                } },
                .{ .function = .{
                    .name = "libc",
                    .declaration = &c_extern,
                    .visibility = .public,
                } },
            } },
            .tag = .container_decl_trailing,
            .extern_members = &.{ 4, 5 },
            .source =
            \\pub const Bridge = struct {
            \\    seed: u32,
            \\    pub inline fn fast(value: u32) u32 {
            \\        return value;
            \\    }
            \\    noinline fn slow(value: u32) u32 {
            \\        return value;
            \\    }
            \\    pub export fn entry(value: u32) u32 {
            \\        return value;
            \\    }
            \\    pub extern fn native(value: u32) u32;
            \\    pub extern "c" fn libc(value: u32) u32;
            \\};
            ,
        },
        .{
            .name = "BareBridge",
            .declaration = .{ .kind = .{ .@"struct" = .{} }, .members = &.{
                .{ .function = .{ .name = "native", .declaration = &bare_extern } },
            } },
            .tag = .container_decl_trailing,
            .extern_members = &.{0},
            .source =
            \\pub const BareBridge = struct {
            \\    extern fn native(value: u32) u32;
            \\};
            ,
        },
        .{
            .name = "Mixed",
            .declaration = .{ .kind = .{ .@"struct" = .{} }, .members = &.{
                .{ .function = .{ .name = "native", .declaration = &bare_extern } },
                .{ .function = .{
                    .name = "fast",
                    .declaration = &inline_method,
                    .visibility = .public,
                } },
            } },
            .tag = .container_decl,
            .extern_members = &.{0},
            .source =
            \\pub const Mixed = struct {
            \\    extern fn native(value: u32) u32;
            \\    pub inline fn fast(value: u32) u32 {
            \\        return value;
            \\    }
            \\};
            ,
        },
    };

    for (struct_cases) |case| {
        var owned = try helpers.emitOwnedDeclaration(
            allocator,
            &case.declaration,
            case.name,
            .public,
        );
        defer owned.deinit(allocator);
        const struct_node =
            owned.tree.fullVarDecl(owned.tree.rootDecls()[0]).?.ast.init_node.unwrap().?;
        try testing.expectEqual(case.tag, owned.tree.nodeTag(struct_node));
        var member_buf: [2]std.zig.Ast.Node.Index = undefined;
        const container = owned.tree.fullContainerDecl(&member_buf, struct_node).?;
        for (case.extern_members) |member_index| {
            try expectProtoLayout(
                &owned.tree,
                container.ast.members[member_index],
                .fn_proto_simple,
                1,
            );
        }
        try helpers.expectConstructedAst(allocator, &owned.tree, case.source);
    }
}

test "noalias parameters and inferred vs explicit error union return types match parser" {
    const allocator = std.testing.allocator;
    const testing = std.testing;
    const word_type: zast.Expression = .{ .identifier = "u32" };
    const elem_type: zast.Expression = .{ .identifier = "T" };
    const err_set: zast.Expression = .{ .identifier = "Fault" };
    const const_ptr: zast.Expression = .{
        .pointer_type = .{ .child_type = &word_type, .is_const = true },
    };
    const mut_ptr: zast.Expression = .{ .pointer_type = .{ .child_type = &word_type } };
    const explicit_err_ret: zast.Expression = .{
        .error_union_type = .{ .error_set = &err_set, .payload_type = &word_type },
    };

    const inferred_fn: zast.FunctionDeclaration = .{
        .modifier = .@"inline",
        .parameters = &.{
            .{
                .name = "T",
                .qualifier = .@"comptime",
                .type_spec = .{ .explicit = .{ .identifier = "type" } },
            },
            .{
                .name = "src",
                .qualifier = .@"noalias",
                .type_spec = .{ .explicit = const_ptr },
            },
            .{ .name = "ctx", .qualifier = .@"noalias", .type_spec = .@"anytype" },
        },
        .return_type = elem_type,
        .inferred_error_set = true,
        .body = .{ .statements = &.{.{ .return_value = .{ .integer_literal = "0" } }} },
    };
    var inferred_owned = try helpers.emitOwnedDeclaration(
        allocator,
        &inferred_fn,
        "combine",
        .public,
    );
    defer inferred_owned.deinit(allocator);
    const inferred_proto =
        inferred_owned.tree.nodeData(inferred_owned.tree.rootDecls()[0]).node_and_node[0];
    try expectProtoLayout(&inferred_owned.tree, inferred_proto, .fn_proto_multi, 2);
    try helpers.expectConstructedAst(
        allocator,
        &inferred_owned.tree,
        "pub inline fn combine(comptime T: type, noalias src: *const u32, " ++
            "noalias ctx: anytype) !T {\n    return 0;\n}",
    );

    const explicit_fn: zast.FunctionDeclaration = .{
        .parameters = &.{.{
            .name = "dst",
            .qualifier = .@"noalias",
            .type_spec = .{ .explicit = mut_ptr },
        }},
        .return_type = explicit_err_ret,
        .body = .{ .statements = &.{.{ .return_value = .{ .deref = &.{ .identifier = "dst" } } }} },
    };
    var explicit_owned = try helpers.emitOwnedDeclaration(
        allocator,
        &explicit_fn,
        "loadWord",
        .public,
    );
    defer explicit_owned.deinit(allocator);
    const explicit_proto =
        explicit_owned.tree.nodeData(explicit_owned.tree.rootDecls()[0]).node_and_node[0];
    try expectProtoLayout(&explicit_owned.tree, explicit_proto, .fn_proto_simple, 1);
    var param_buffer: [1]std.zig.Ast.Node.Index = undefined;
    const explicit_full = explicit_owned.tree.fullFnProto(&param_buffer, explicit_proto).?;
    try testing.expectEqual(
        std.zig.Ast.Node.Tag.error_union,
        explicit_owned.tree.nodeTag(explicit_full.ast.return_type.unwrap().?),
    );
    try helpers.expectConstructedAst(
        allocator,
        &explicit_owned.tree,
        \\pub fn loadWord(noalias dst: *u32) Fault!u32 {
        \\    return dst.*;
        \\}
        ,
    );

    // Anonymous function type with unnamed noalias typed and noalias anytype parameters.
    const anon_sig: zast.FunctionDeclaration = .{
        .parameters = &.{
            .{ .qualifier = .@"noalias", .type_spec = .{ .explicit = mut_ptr } },
            .{ .qualifier = .@"noalias", .type_spec = .@"anytype" },
        },
        .return_type = .{ .identifier = "void" },
    };
    var anon_owned = try helpers.emitOwnedDeclaration(
        allocator,
        zast.Declaration{ .value = zast.Expression.fromType(&anon_sig) },
        "Callback",
        .public,
    );
    defer anon_owned.deinit(allocator);
    const anon_proto =
        anon_owned.tree.fullVarDecl(anon_owned.tree.rootDecls()[0]).?.ast.init_node.unwrap().?;
    try expectProtoLayout(&anon_owned.tree, anon_proto, .fn_proto_simple, 1);
    try helpers.expectConstructedAst(
        allocator,
        &anon_owned.tree,
        "pub const Callback = fn (noalias *u32, noalias anytype) void;",
    );
}

test "align and callconv select fn_proto_simple, fn_proto_multi, fn_proto_one, and fn_proto" {
    const allocator = std.testing.allocator;
    const word_type: zast.Expression = .{ .identifier = "u32" };
    const align_16: zast.Expression = .{ .integer_literal = "16" };
    const callconv_c: zast.Expression = .{ .enum_literal = "c" };
    const callconv_inline: zast.Expression = .{ .enum_literal = "@\"inline\"" };

    const params_zero: []const zast.FunctionDeclaration.Parameter = &.{};
    const params_one = [_]zast.FunctionDeclaration.Parameter{
        .{ .name = "first", .type_spec = .{ .explicit = word_type } },
    };
    const params_one_sparse = [_]zast.FunctionDeclaration.Parameter{
        .{ .name = "first", .type_spec = .{ .explicit = word_type } },
        .{ .name = "extra", .type_spec = .@"anytype" },
    };
    const params_two = [_]zast.FunctionDeclaration.Parameter{
        .{ .name = "first", .type_spec = .{ .explicit = word_type } },
        .{ .name = "second", .type_spec = .{ .explicit = word_type } },
    };
    const params_three = [_]zast.FunctionDeclaration.Parameter{
        .{ .name = "first", .type_spec = .{ .explicit = word_type } },
        .{ .name = "second", .type_spec = .{ .explicit = word_type } },
        .{ .name = "third", .type_spec = .{ .explicit = word_type } },
    };

    const ProtoLayoutCase = struct {
        params: []const zast.FunctionDeclaration.Parameter,
        typed_len: usize,
        alignment: ?zast.Expression = null,
        calling_convention: ?zast.Expression = null,
        inferred_error: bool = false,
        tag: std.zig.Ast.Node.Tag,
        source: [:0]const u8,
    };
    const cases = [_]ProtoLayoutCase{
        .{
            .params = params_zero,
            .typed_len = 0,
            .tag = .fn_proto_simple,
            .source = "pub fn step() void {}",
        },
        .{
            .params = &params_one,
            .typed_len = 1,
            .tag = .fn_proto_simple,
            .source = "pub fn step(first: u32) void {}",
        },
        .{
            .params = &params_two,
            .typed_len = 2,
            .tag = .fn_proto_multi,
            .source = "pub fn step(first: u32, second: u32) void {}",
        },
        .{
            .params = params_zero,
            .typed_len = 0,
            .alignment = align_16,
            .tag = .fn_proto_one,
            .source = "pub fn step() align(16) void {}",
        },
        .{
            .params = params_zero,
            .typed_len = 0,
            .calling_convention = callconv_c,
            .tag = .fn_proto_one,
            .source = "pub fn step() callconv(.c) void {}",
        },
        .{
            .params = params_zero,
            .typed_len = 0,
            .alignment = align_16,
            .calling_convention = callconv_inline,
            .inferred_error = true,
            .tag = .fn_proto_one,
            .source = "pub fn step() align(16) callconv(.@\"inline\") !void {}",
        },
        .{
            .params = &params_one,
            .typed_len = 1,
            .alignment = align_16,
            .tag = .fn_proto_one,
            .source = "pub fn step(first: u32) align(16) void {}",
        },
        .{
            .params = &params_one,
            .typed_len = 1,
            .calling_convention = callconv_c,
            .tag = .fn_proto_one,
            .source = "pub fn step(first: u32) callconv(.c) void {}",
        },
        .{
            .params = &params_one_sparse,
            .typed_len = 1,
            .alignment = align_16,
            .calling_convention = callconv_inline,
            .tag = .fn_proto_one,
            .source = "pub fn step(first: u32, extra: anytype) " ++
                "align(16) callconv(.@\"inline\") void {}",
        },
        .{
            .params = &params_two,
            .typed_len = 2,
            .alignment = align_16,
            .tag = .fn_proto,
            .source = "pub fn step(first: u32, second: u32) align(16) void {}",
        },
        .{
            .params = &params_two,
            .typed_len = 2,
            .calling_convention = callconv_c,
            .tag = .fn_proto,
            .source = "pub fn step(first: u32, second: u32) callconv(.c) void {}",
        },
        .{
            .params = &params_three,
            .typed_len = 3,
            .alignment = align_16,
            .calling_convention = callconv_inline,
            .inferred_error = true,
            .tag = .fn_proto,
            .source = "pub fn step(first: u32, second: u32, third: u32) " ++
                "align(16) callconv(.@\"inline\") !void {}",
        },
    };

    for (cases) |case| {
        const declaration: zast.FunctionDeclaration = .{
            .parameters = case.params,
            .inferred_error_set = case.inferred_error,
            .alignment = case.alignment,
            .calling_convention = case.calling_convention,
        };
        var owned = try helpers.emitOwnedDeclaration(allocator, &declaration, "step", .public);
        defer owned.deinit(allocator);
        const proto_node = owned.tree.nodeData(owned.tree.rootDecls()[0]).node_and_node[0];
        try expectProtoLayout(&owned.tree, proto_node, case.tag, case.typed_len);
        try helpers.expectConstructedAst(allocator, &owned.tree, case.source);
    }

    // Anonymous function types select fn_proto_one and fn_proto for callconv (no align/!T in Zig).
    const unnamed_one = [_]zast.FunctionDeclaration.Parameter{.{
        .type_spec = .{ .explicit = word_type },
    }};
    const unnamed_two = [_]zast.FunctionDeclaration.Parameter{
        .{ .type_spec = .{ .explicit = word_type } },
        .{ .type_spec = .{ .explicit = word_type } },
    };
    const type_cases = [_]struct {
        params: []const zast.FunctionDeclaration.Parameter,
        tag: std.zig.Ast.Node.Tag,
        source: [:0]const u8,
    }{
        .{
            .params = &unnamed_one,
            .tag = .fn_proto_one,
            .source = "pub const Handler = fn (u32) callconv(.c) void;",
        },
        .{
            .params = &unnamed_two,
            .tag = .fn_proto,
            .source = "pub const Handler = fn (u32, u32) callconv(.c) void;",
        },
    };
    for (type_cases) |case| {
        const signature: zast.FunctionDeclaration = .{
            .parameters = case.params,
            .calling_convention = callconv_c,
        };
        var owned = try helpers.emitOwnedDeclaration(
            allocator,
            zast.Declaration{ .value = zast.Expression.fromType(&signature) },
            "Handler",
            .public,
        );
        defer owned.deinit(allocator);
        const proto_node =
            owned.tree.fullVarDecl(owned.tree.rootDecls()[0]).?.ast.init_node.unwrap().?;
        try expectProtoLayout(&owned.tree, proto_node, case.tag, case.params.len);
        try helpers.expectConstructedAst(allocator, &owned.tree, case.source);
    }
}

fn expectNamedHeaderRejected(
    bad_fn: *const zast.FunctionDeclaration,
    expected_error: anyerror,
    expected_slot: []const u8,
    expected_member_path: []const u8,
) !void {
    const allocator = std.testing.allocator;
    const testing = std.testing;
    const bad_struct: zast.Container = .{
        .kind = .{ .@"struct" = .{} },
        .members = &.{.{ .function = .{ .name = "bad", .declaration = bad_fn } }},
    };

    var raw_ctx = try zast.AstContext.init(allocator);
    defer raw_ctx.deinit(allocator);
    try testing.expectError(expected_error, raw_ctx.emitDecl(allocator, bad_fn, "bad", .public));
    try testing.expectError(expected_error, raw_ctx.emitMember(allocator, bad_fn, "bad", .public));
    try testing.expectError(expected_error, raw_ctx.emitDecl(allocator, bad_struct, "Bad", .public));
    try testing.expectError(expected_error, raw_ctx.emitType(allocator, bad_struct));
    try helpers.expectUntouchedContext(&raw_ctx);

    try helpers.expectValidationRejected(
        bad_fn,
        expected_error,
        .invalid_descriptor,
        expected_slot,
    );
    try helpers.expectValidationRejected(
        &bad_struct,
        expected_error,
        .invalid_descriptor,
        expected_member_path,
    );
    try helpers.expectCheckedRejected(bad_fn, "bad", expected_error);
    try helpers.expectCheckedRejected(&bad_struct, "Bad", expected_error);
}

fn expectAstGenClean(allocator: std.mem.Allocator, tree: std.zig.Ast) !void {
    var zir = try std.zig.AstGen.generate(allocator, tree);
    defer zir.deinit(allocator);
    try std.testing.expect(!zir.hasCompileErrors());
}

test "modifier and parameter errors fail pre-write with Validation and Diagnostics parity" {
    const allocator = std.testing.allocator;
    const testing = std.testing;
    const callconv_c: zast.Expression = .{ .enum_literal = "c" };

    // inline + callconv and extern + !T report exact diagnostic slot paths.
    try expectNamedHeaderRejected(
        &.{ .modifier = .@"inline", .calling_convention = callconv_c },
        error.InvalidFunctionModifier,
        "calling_convention",
        "member(\"bad\") -> calling_convention",
    );
    const extern_mods = [_]zast.FunctionDeclaration.Modifier{
        .{ .@"extern" = null },
        .{ .@"extern" = "\"c\"" },
    };
    for (extern_mods) |modifier| {
        try expectNamedHeaderRejected(
            &.{ .modifier = modifier, .inferred_error_set = true },
            error.InvalidFunctionModifier,
            "inferred_error_set",
            "member(\"bad\") -> inferred_error_set",
        );
    }

    // 3. extern with non-empty or labeled body -> UnexpectedFunctionBody across emitters & Builder.
    var builder = zast.Builder.init(allocator);
    defer builder.deinit();
    const builder_ret = try builder.stmtReturn(null);
    for ([_]?[]const u8{ null, "\"c\"" }) |quoted_lib| {
        try testing.expectError(
            error.UnexpectedFunctionBody,
            builder.func(&.{}, null, &.{builder_ret}, .{
                .modifier = .{ .@"extern" = quoted_lib },
            }),
        );
    }
    const bad_bodies = [_]zast.Block{
        .{ .statements = &.{.{ .return_value = null }} },
        .{ .label = "body_blk", .statements = &.{} },
    };
    for (extern_mods) |modifier| {
        for (bad_bodies) |bad_body| {
            try expectNamedHeaderRejected(
                &.{ .modifier = modifier, .body = bad_body },
                error.UnexpectedFunctionBody,
                "body",
                "member(\"bad\") -> body",
            );
        }
    }

    // 4. Malformed, empty, or NUL-containing extern library names -> InvalidLiteral everywhere.
    const bad_quoted_libs = [_][]const u8{
        "c",
        "",
        "\"unterminated",
        "\"\"",
        "\"a\\x00\"",
        "\"\\u{0}\"",
    };
    for (bad_quoted_libs) |bad_lib| {
        const bad_extern: zast.FunctionDeclaration = .{
            .modifier = .{ .@"extern" = bad_lib },
        };
        const bad_struct: zast.Container = .{
            .kind = .{ .@"struct" = .{} },
            .members = &.{.{ .function = .{ .name = "native", .declaration = &bad_extern } }},
        };
        try helpers.expectValidationRejected(
            &bad_extern,
            error.InvalidLiteral,
            .invalid_literal,
            "modifier.extern",
        );
        try helpers.expectValidationRejected(
            &bad_struct,
            error.InvalidLiteral,
            .invalid_literal,
            "member(\"native\") -> modifier.extern",
        );
        try helpers.expectCheckedRejected(&bad_extern, "native", error.InvalidLiteral);
        try testing.expectError(
            error.InvalidLiteral,
            builder.make(zast.Container.Member, .{
                .function = .{ .name = "native", .declaration = &bad_extern, .visibility = .public },
            }),
        );
        try testing.expectError(
            error.InvalidLiteral,
            builder.func(&.{}, null, &.{}, .{
                .modifier = .{ .@"extern" = bad_lib },
            }),
        );
    }
}

test "modifier, !T, align, and callconv matrix matches Zig AstGen" {
    const allocator = std.testing.allocator;
    const testing = std.testing;
    const word_type: zast.Expression = .{ .identifier = "u32" };
    const align_16: zast.Expression = .{ .integer_literal = "16" };
    const callconv_c: zast.Expression = .{ .enum_literal = "c" };
    const named_param = [_]zast.FunctionDeclaration.Parameter{
        .{ .name = "value", .type_spec = .{ .explicit = word_type } },
    };
    const unnamed_param = [_]zast.FunctionDeclaration.Parameter{
        .{ .type_spec = .{ .explicit = word_type } },
    };
    const return_value: zast.Block = .{
        .statements = &.{.{ .return_value = .{ .identifier = "value" } }},
    };

    const modifiers = [_]struct {
        modifier: zast.FunctionDeclaration.Modifier,
        prefix: []const u8,
    }{
        .{ .modifier = .none, .prefix = "" },
        .{ .modifier = .@"inline", .prefix = "inline " },
        .{ .modifier = .@"noinline", .prefix = "noinline " },
        .{ .modifier = .@"export", .prefix = "export " },
        .{ .modifier = .{ .@"extern" = null }, .prefix = "extern " },
        .{ .modifier = .{ .@"extern" = "\"c\"" }, .prefix = "extern \"c\" " },
    };

    var builder = zast.Builder.init(allocator);
    defer builder.deinit();
    const builder_word = try builder.identRaw("u32");
    const builder_align = try builder.uint(16);
    const builder_cc = try builder.enumLit("c");
    const builder_param = try builder.param("value", builder_word, .{});
    const builder_ret = try builder.stmtReturn(try builder.ident("value"));

    var accepted: usize = 0;
    var rejected: usize = 0;

    for ([_]bool{ true, false }) |is_named| {
        for (modifiers) |entry| {
            const is_extern = entry.modifier == .@"extern";
            for ([_]bool{ false, true }) |inferred_err| {
                for ([_]bool{ false, true }) |has_align| {
                    for ([_]bool{ false, true }) |has_callconv| {
                        const align_str = if (has_align) "align(16) " else "";
                        const cc_str = if (has_callconv) "callconv(.c) " else "";
                        const bang_str = if (inferred_err) "!" else "";
                        const oracle_source = if (is_named)
                            try std.fmt.allocPrintSentinel(
                                allocator,
                                "pub {s}fn target(value: u32) {s}{s}{s}u32{s}",
                                .{
                                    entry.prefix,
                                    align_str,
                                    cc_str,
                                    bang_str,
                                    if (is_extern) ";" else " { return value; }",
                                },
                                0,
                            )
                        else
                            try std.fmt.allocPrintSentinel(
                                allocator,
                                "pub const Target = {s}fn (u32) {s}{s}{s}u32;",
                                .{ entry.prefix, align_str, cc_str, bang_str },
                                0,
                            );
                        defer allocator.free(oracle_source);

                        var parsed = try std.zig.Ast.parse(
                            allocator,
                            oracle_source,
                            .{ .mode = .zig },
                        );
                        defer parsed.deinit(allocator);
                        const zig_accepts = parsed.errors.len == 0 and astgen_blk: {
                            var zir = try std.zig.AstGen.generate(allocator, parsed);
                            defer zir.deinit(allocator);
                            break :astgen_blk !zir.hasCompileErrors();
                        };

                        const declaration: zast.FunctionDeclaration = .{
                            .modifier = entry.modifier,
                            .parameters = if (is_named) &named_param else &unnamed_param,
                            .return_type = word_type,
                            .inferred_error_set = inferred_err,
                            .alignment = if (has_align) align_16 else null,
                            .calling_convention = if (has_callconv) callconv_c else null,
                            .body = if (is_named and !is_extern) return_value else .{},
                        };
                        const builder_opts: zast.Builder.FuncOptions = .{
                            .modifier = entry.modifier,
                            .inferred_error_set = inferred_err,
                            .alignment = if (has_align) builder_align else null,
                            .calling_convention = if (has_callconv) builder_cc else null,
                        };
                        const builder_body: []const zast.Block.Statement =
                            if (is_extern) &.{} else &.{builder_ret};

                        if (zig_accepts) {
                            accepted += 1;
                            var owned = if (is_named)
                                try helpers.emitOwnedDeclaration(
                                    allocator,
                                    &declaration,
                                    "target",
                                    .public,
                                )
                            else
                                try helpers.emitOwnedDeclaration(
                                    allocator,
                                    zast.Declaration{
                                        .value = zast.Expression.fromType(&declaration),
                                    },
                                    "Target",
                                    .public,
                                );
                            defer owned.deinit(allocator);
                            try helpers.expectConstructedAst(
                                allocator,
                                &owned.tree,
                                oracle_source,
                            );
                            try expectAstGenClean(allocator, owned.tree);
                            if (is_named) {
                                _ = try builder.func(
                                    &.{builder_param},
                                    builder_word,
                                    builder_body,
                                    builder_opts,
                                );
                            }
                        } else {
                            rejected += 1;
                            var raw_ctx = try zast.AstContext.init(allocator);
                            defer raw_ctx.deinit(allocator);
                            if (is_named) {
                                try testing.expectError(
                                    error.InvalidFunctionModifier,
                                    raw_ctx.emitDecl(allocator, declaration, "target", .public),
                                );
                                try testing.expectError(
                                    error.InvalidFunctionModifier,
                                    raw_ctx.emitMember(allocator, declaration, "target", .public),
                                );
                                try helpers.expectUntouchedContext(&raw_ctx);
                                try testing.expectError(
                                    error.InvalidFunctionModifier,
                                    zast.Validation.validate(allocator, &declaration, .{}, null),
                                );
                                try helpers.expectCheckedRejected(
                                    &declaration,
                                    "target",
                                    error.InvalidFunctionModifier,
                                );
                                try testing.expectError(
                                    error.InvalidFunctionModifier,
                                    builder.func(
                                        &.{builder_param},
                                        builder_word,
                                        builder_body,
                                        builder_opts,
                                    ),
                                );
                            } else {
                                try testing.expectError(
                                    error.InvalidFunctionModifier,
                                    raw_ctx.emitType(allocator, declaration),
                                );
                                try helpers.expectUntouchedContext(&raw_ctx);
                                var checked = try zast.AstContext.init(allocator);
                                defer checked.deinit(allocator);
                                try testing.expectError(
                                    error.InvalidFunctionModifier,
                                    checked.emitChecked(
                                        allocator,
                                        zast.Declaration{
                                            .value = zast.Expression.fromType(&declaration),
                                        },
                                        "Target",
                                        .public,
                                    ),
                                );
                                try testing.expectEqual(
                                    zast.AstContext.LifecycleState.building,
                                    checked.state,
                                );
                                try helpers.expectUntouchedContext(&checked);
                            }
                        }
                    }
                }
            }
        }
    }

    try testing.expectEqual(@as(usize, 38), accepted);
    try testing.expectEqual(@as(usize, 58), rejected);
}

test "Builder.func formats extern libraries, noalias, !T, align, and callconv" {
    const allocator = std.testing.allocator;
    var builder = zast.Builder.init(allocator);
    defer builder.deinit();

    const type_id = try builder.identRaw("type");
    const elem_type = try builder.ident("T");
    const word_type = try builder.identRaw("u32");
    const arr_type = try builder.expr(.array_type, .{
        .length = try builder.uint(4),
        .child_type = elem_type,
    });
    const src_type = try builder.expr(.pointer_type, .{
        .kind = .single,
        .child_type = arr_type,
        .is_const = true,
    });
    const dst_type = try builder.expr(.pointer_type, .{
        .kind = .single,
        .child_type = arr_type,
    });

    const src_first = try builder.index(
        try builder.deref(try builder.ident("src")),
        try builder.uint(0),
    );
    const inline_fn = try builder.func(&.{
        try builder.param("T", type_id, .{ .qualifier = .@"comptime" }),
        try builder.param("src", src_type, .{ .qualifier = .@"noalias" }),
        try builder.param("dst", dst_type, .{ .qualifier = .@"noalias" }),
    }, elem_type, &.{
        try builder.stmtReturn(src_first),
    }, .{
        .modifier = .@"inline",
        .inferred_error_set = true,
        .alignment = try builder.uint(16),
    });

    var owned_inline = try helpers.emitOwnedDeclaration(allocator, inline_fn, "readLane", .public);
    defer owned_inline.deinit(allocator);
    try helpers.expectConstructedAst(
        allocator,
        &owned_inline.tree,
        "pub inline fn readLane(comptime T: type, noalias src: *const [4]T, " ++
            "noalias dst: *[4]T) align(16) !T {\n    return src.*[0];\n}",
    );

    // Quoted library name from builder.string(raw) is copied independently of caller stack memory.
    var raw_lib = [_]u8{'c'};
    const quoted_lib = (try builder.string(&raw_lib)).string_literal;
    raw_lib[0] = 'z';
    const extern_fn = try builder.func(&.{
        try builder.param("count", word_type, .{}),
        try builder.param("mask", word_type, .{}),
    }, word_type, &.{}, .{
        .modifier = .{ .@"extern" = quoted_lib },
        .alignment = try builder.uint(16),
        .calling_convention = try builder.enumLit("c"),
    });

    var owned_extern = try helpers.emitOwnedDeclaration(allocator, extern_fn, "cMix", .public);
    defer owned_extern.deinit(allocator);
    try expectProtoLayout(&owned_extern.tree, owned_extern.tree.rootDecls()[0], .fn_proto, 2);
    try helpers.expectConstructedAst(
        allocator,
        &owned_extern.tree,
        "pub extern \"c\" fn cMix(count: u32, mask: u32) align(16) callconv(.c) u32;",
    );

    // Arbitrary raw library names with special characters work cleanly via builder.string(...).
    const quoted_special = (try builder.string("my\"lib")).string_literal;
    const special_extern = try builder.func(&.{}, null, &.{}, .{
        .modifier = .{ .@"extern" = quoted_special },
    });
    var owned_special = try helpers.emitOwnedDeclaration(
        allocator,
        special_extern,
        "specialMix",
        .public,
    );
    defer owned_special.deinit(allocator);
    try helpers.expectConstructedAst(
        allocator,
        &owned_special.tree,
        "pub extern \"my\\\"lib\" fn specialMix() void;",
    );

    // Arena-owned extern FunctionDeclaration also round-trips cleanly through Builder.create.
    const extern_holder = try builder.create(zast.Container, .{
        .kind = .{ .@"struct" = .{} },
        .members = &.{
            .{ .function = .{ .name = "cMix", .declaration = extern_fn, .visibility = .public } },
        },
    });
    var owned_holder = try helpers.emitOwnedDeclaration(
        allocator,
        extern_holder,
        "Native",
        .public,
    );
    defer owned_holder.deinit(allocator);
    try helpers.expectConstructedAst(
        allocator,
        &owned_holder.tree,
        \\pub const Native = struct {
        \\    pub extern "c" fn cMix(count: u32, mask: u32) align(16) callconv(.c) u32;
        \\};
        ,
    );

    const bare_extern = try builder.func(&.{}, null, &.{}, .{
        .modifier = .{ .@"extern" = null },
        .calling_convention = try builder.enumLit("inline"),
    });
    var owned_bare = try helpers.emitOwnedDeclaration(allocator, bare_extern, "barrier", .private);
    defer owned_bare.deinit(allocator);
    try expectProtoLayout(&owned_bare.tree, owned_bare.tree.rootDecls()[0], .fn_proto_one, 0);
    try helpers.expectConstructedAst(
        allocator,
        &owned_bare.tree,
        "extern fn barrier() callconv(.@\"inline\") void;",
    );
}

fn modifierAllocationScenario(backing_allocator: std.mem.Allocator) !void {
    var allocator_state = std.testing.FailingAllocator.init(
        backing_allocator,
        .{ .resize_fail_index = 0 },
    );
    const allocator = allocator_state.allocator();

    var builder = zast.Builder.init(allocator);
    defer builder.deinit();

    const word_type = try builder.identRaw("u32");
    const ptr_type = try builder.expr(.pointer_type, .{
        .kind = .single,
        .child_type = word_type,
        .is_const = true,
    });
    const inline_fn = try builder.func(&.{
        try builder.param("src", ptr_type, .{ .qualifier = .@"noalias" }),
        try builder.param("scale", word_type, .{}),
    }, word_type, &.{
        try builder.stmtReturn(try builder.binary(
            .add_wrap,
            try builder.deref(try builder.ident("src")),
            try builder.ident("scale"),
        )),
    }, .{
        .modifier = .@"inline",
        .inferred_error_set = true,
        .alignment = try builder.uint(16),
    });
    const extern_fn = try builder.func(&.{
        try builder.param("value", word_type, .{}),
    }, word_type, &.{}, .{
        .modifier = .{ .@"extern" = "\"c\"" },
        .alignment = try builder.uint(16),
        .calling_convention = try builder.enumLit("c"),
    });

    const rendered_inline = try helpers.renderNamedDescription(
        allocator,
        inline_fn,
        "step",
        .public,
    );
    defer allocator.free(rendered_inline);
    const rendered_extern = try helpers.renderNamedDescription(
        allocator,
        extern_fn,
        "nativeStep",
        .public,
    );
    defer allocator.free(rendered_extern);
}

test "Builder.func and modified function emission clean up allocation failures" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        modifierAllocationScenario,
        .{},
    );
}
