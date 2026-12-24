//! Enum declarations and construction from `examples/json_schema/main.zig`.
//!
//! ## Coverage
//!
//! - Borrowed list and array fields, pointer constness, and deferred assignment.
//! - Empty and inferred enums, explicit backing types, and computed values.
//! - Schema-derived catch-all fields at the 255/256-value boundary.
//! - Missing backing types rejected before any AST storage is changed.
//! - Rendered output matched with parsed expectations and reparsed token source.
//!
//! These assertions check builder behavior, syntax, and formatting; they do
//! not compile or type-check the generated enum declarations.
//!
//! Run the component tests with the full suite from `zast/`:
//!
//! ```sh
//! zig build test
//! ```

const std = @import("std");
const zast = @import("zast");
const reflection = @import("reflection");
const helpers = @import("helpers.zig");

/// Compare formatted output with parsed expectations, then reparse emitted tokens.
/// Require the reparsed source to render identically to the manually built AST.
fn expectRenderedEnum(
    declaration: *const zast.Container,
    name: []const u8,
    expected_source: []const u8,
) !void {
    const allocator = std.testing.allocator;
    var context: zast.AstContext = .{};
    defer context.deinit(allocator);
    _ = try context.addNode(allocator, .root, 0, undefined);
    try context.emitDecl(allocator, declaration, name, .public);

    var generated_tree = try context.finish(allocator);
    const generated_source = generated_tree.source;
    defer allocator.free(generated_source);
    defer generated_tree.deinit(allocator);
    const generated_rendered = try generated_tree.renderAlloc(allocator);
    defer allocator.free(generated_rendered);

    const expected_terminated = try allocator.dupeSentinel(u8, expected_source, 0);
    defer allocator.free(expected_terminated);
    try helpers.expectFormattedSource(allocator, expected_terminated, generated_rendered);

    // Reparse the emitted token source to verify that it agrees with the hand-built tree.
    var reparsed_tree = try std.zig.Ast.parse(allocator, generated_source, .{ .mode = .zig });
    defer reparsed_tree.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), reparsed_tree.errors.len);
    const reparsed_rendered = try reparsed_tree.renderAlloc(allocator);
    defer allocator.free(reparsed_rendered);
    try std.testing.expectEqualStrings(generated_rendered, reparsed_rendered);
}

test "ArrayList fields create an inferred enum" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const builder_allocator = arena.allocator();
    var enum_members: std.ArrayList(zast.Container.Member) = .empty;
    try enum_members.append(builder_allocator, .{ .field = .{ .name = "unknown" } });
    try enum_members.append(builder_allocator, .{ .field = .{ .name = "ok" } });

    const enum_decl: zast.Container = .{
        .kind = .{ .@"enum" = .{} },
        .members = enum_members.items,
    };
    try std.testing.expect(enum_decl.members.ptr == enum_members.items.ptr);
    try expectRenderedEnum(&enum_decl, "Status", "pub const Status = enum { unknown, ok, };");
}

test "fixed-array fields create an inferred enum" {
    const enum_members = [_]zast.Container.Member{
        .{ .field = .{ .name = "unknown" } },
        .{ .field = .{ .name = "ok" } },
    };

    const enum_decl: zast.Container = .{
        .kind = .{ .@"enum" = .{} },
        .members = &enum_members,
    };
    try std.testing.expect(enum_decl.members.ptr == enum_members[0..].ptr);
    try expectRenderedEnum(&enum_decl, "enumName0", "pub const enumName0 = enum { unknown, ok, };");
}

test "fields assigned after initialization support negative values and shifts" {
    const literal_one: zast.Expression = .{ .integer_literal = "1" };
    const shift_amount: zast.Expression = .{ .integer_literal = "4" };
    const shifted_value: zast.Expression = .{
        .binary = .{ .operator = .shl, .left = &literal_one, .right = &shift_amount },
    };

    var enum_decl: zast.Container = .{
        .kind = .{ .@"enum" = .{ .backing_type = .{ .identifier = "i16" } } },
    };
    enum_decl.members = &.{
        .{ .field = .{ .name = "negative", .value = .{ .unary = .{ .operator = .negation, .operand = &literal_one } } } },
        .{ .field = .{ .name = "flag", .value = shifted_value } },
        .{ .field = .{ .name = "negative_flag", .value = .{ .unary = .{ .operator = .negation, .operand = &shifted_value } } } },
    };
    try expectRenderedEnum(&enum_decl, "ComputedStatus",
        \\pub const ComputedStatus = enum(i16) {
        \\    negative = -1,
        \\    flag = 1 << 4,
        \\    negative_flag = -(1 << 4),
        \\};
    );
}

test "default fields emit an empty inferred enum" {
    const enum_decl: zast.Container = .{ .kind = .{ .@"enum" = .{} } };
    try expectRenderedEnum(&enum_decl, "enumName1", "pub const enumName1 = enum {};");
}

test "default fields allow assigning inferred fields before emission" {
    var enum_decl: zast.Container = .{ .kind = .{ .@"enum" = .{} } };
    enum_decl.members = &.{
        .{ .field = .{ .name = "unknown" } },
        .{ .field = .{ .name = "ok" } },
    };

    try expectRenderedEnum(&enum_decl, "enumName", "pub const enumName = enum { unknown, ok, };");
}

test "JSON schema values generate an explicitly backed non-exhaustive enum" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const builder_allocator = arena.allocator();
    const json =
        \\{
        \\  "objects": [],
        \\  "enums": [{
        \\    "name": "Status",
        \\    "values": [
        \\      {"name": "Unknown", "value": 0},
        \\      {"name": "Ok", "value": 1},
        \\      {"name": "Warning", "value": 2}
        \\    ],
        \\    "underlying_type": {"base_type": "UByte"}
        \\  }]
        \\}
    ;
    const parsed = try std.json.parseFromSlice(reflection.Schema, allocator, json, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed.value.enums.len);

    for (parsed.value.enums) |schema_enum| {
        var enum_decl: zast.Container = .{
            .kind = .{ .@"enum" = .{
                .backing_type = .{ .identifier = "u8" },
                .non_exhaustive = schema_enum.values.len < 256,
            } },
        };
        var enum_members: std.ArrayList(zast.Container.Member) = .empty;
        defer enum_members.deinit(allocator);
        for (schema_enum.values) |enum_value| {
            const value_spelling = try std.fmt.allocPrint(builder_allocator, "{d}", .{enum_value.value});
            try enum_members.append(allocator, .{ .field = .{
                .name = enum_value.name,
                .value = .{ .integer_literal = value_spelling },
            } });
        }
        enum_decl.members = enum_members.items;

        try expectRenderedEnum(&enum_decl, schema_enum.name,
            \\pub const Status = enum(u8) {
            \\    Unknown = 0,
            \\    Ok = 1,
            \\    Warning = 2,
            \\    _,
            \\};
        );
    }
}

test "schema generation includes a catch-all for 255 values and omits it for 256" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const builder_allocator = arena.allocator();
    var schema_values: [256]reflection.EnumVal = undefined;
    for (&schema_values, 0..) |*enum_value, value_index| {
        enum_value.* = .{
            .name = try std.fmt.allocPrint(builder_allocator, "value_{d}", .{value_index}),
            .value = @intCast(value_index),
        };
    }

    for ([_]usize{ 255, 256 }) |value_count| {
        const schema_enum: reflection.Enum = .{
            .name = "BoundaryStatus",
            .values = schema_values[0..value_count],
            .underlying_type = &.{ .base_type = .UByte },
        };
        var enum_decl: zast.Container = .{
            .kind = .{ .@"enum" = .{
                .backing_type = .{ .identifier = "u8" },
                .non_exhaustive = schema_enum.values.len < 256,
            } },
        };
        var enum_members: std.ArrayList(zast.Container.Member) = .empty;
        defer enum_members.deinit(allocator);
        var expected_source: std.ArrayList(u8) = .empty;
        defer expected_source.deinit(allocator);
        try expected_source.appendSlice(allocator, "pub const BoundaryStatus = enum(u8) {");

        for (schema_enum.values) |enum_value| {
            const value_spelling = try std.fmt.allocPrint(builder_allocator, "{d}", .{enum_value.value});
            try enum_members.append(allocator, .{ .field = .{
                .name = enum_value.name,
                .value = .{ .integer_literal = value_spelling },
            } });
            const expected_field = try std.fmt.allocPrint(builder_allocator, "{s} = {d},", .{ enum_value.name, enum_value.value });
            try expected_source.appendSlice(allocator, expected_field);
        }
        enum_decl.members = enum_members.items;
        if (value_count == 255) try expected_source.appendSlice(allocator, "_,");
        try expected_source.appendSlice(allocator, "};");

        try expectRenderedEnum(&enum_decl, schema_enum.name, expected_source.items);
    }
}

test "enum validation rejects invalid inferred types before emitting any syntax" {
    const allocator = std.testing.allocator;
    for (0..3) |invalid_case| {
        const invalid_members = [_]zast.Container.Member{.{ .field = .{
            .name = if (invalid_case == 2) "_" else "value",
            .value = if (invalid_case == 1) .{ .integer_literal = "0" } else null,
        } }};
        const description: zast.Container = .{
            .kind = .{ .@"enum" = .{ .non_exhaustive = invalid_case == 0 } },
            .members = &invalid_members,
        };
        var context: zast.AstContext = .{};
        defer context.deinit(allocator);
        _ = try context.addNode(allocator, .root, 0, undefined);

        try std.testing.expectError(error.MissingBackingType, context.emitType(allocator, description));
        try std.testing.expectError(error.MissingBackingType, context.emitDecl(allocator, description, "Invalid", .public));
        try std.testing.expectEqual(@as(usize, 0), context.source.items.len);
        try std.testing.expectEqual(@as(usize, 0), context.tokens.len);
        try std.testing.expectEqual(@as(usize, 1), context.nodes.len);
        try std.testing.expectEqual(@as(usize, 0), context.extra_data.items.len);
        try std.testing.expectEqual(@as(usize, 0), context.declarations.items.len);
    }
}

test "enum descriptor borrows predefined fields" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const builder_allocator = arena.allocator();
    var mutable_enum: zast.Container = .{ .kind = .{ .@"enum" = .{} } };
    mutable_enum.members = &.{.{ .field = .{ .name = "unknown" } }};
    try std.testing.expectEqualStrings("unknown", mutable_enum.members[0].field.name);

    var initial_members: std.ArrayList(zast.Container.Member) = .empty;
    try initial_members.append(builder_allocator, .{ .field = .{ .name = "unknown" } });
    const fixed_enum: zast.Container = .{
        .kind = .{ .@"enum" = .{} },
        .members = initial_members.items,
    };
    initial_members.items[0].field.name = "changed";
    try expectRenderedEnum(&fixed_enum, "Generated", "pub const Generated = enum { changed, };");

    const array_members = [_]zast.Container.Member{.{ .field = .{ .name = "ok" } }};
    const array_enum: zast.Container = .{
        .kind = .{ .@"enum" = .{} },
        .members = &array_members,
    };
    try std.testing.expectEqualStrings("ok", array_enum.members[0].field.name);
    const empty_enum: zast.Container = .{ .kind = .{ .@"enum" = .{} }, .members = &.{} };
    try std.testing.expectEqual(@as(usize, 0), empty_enum.members.len);
}

test "unified container enum supports qualified backing expression and method members" {
    const tags_ident: zast.Expression = .{ .identifier = "tags" };
    const self_ident: zast.Expression = .{ .identifier = "self" };
    const ok_enum: zast.Expression = .{ .enum_literal = "ok" };
    const is_ok: zast.FunctionDeclaration = .{
        .parameters = &.{.{
            .name = "self",
            .type_spec = .{ .explicit = .{ .builtin_call = .{ .name = "@This" } } },
        }},
        .return_type = .{ .identifier = "bool" },
        .body = .{ .statements = &.{.{ .return_value = .{ .binary = .{
            .operator = .equal_equal,
            .left = &self_ident,
            .right = &ok_enum,
        } } }} },
    };
    const enum_decl: zast.Container = .{
        .kind = .{ .@"enum" = .{
            .backing_type = .{ .field_access = .{ .base = &tags_ident, .name = "Raw" } },
        } },
        .members = &.{
            .{ .field = .{ .name = "ok", .value = .{ .integer_literal = "0" } } },
            .{ .declaration = .{
                .name = "default_status",
                .visibility = .public,
                .declaration = .{ .value = .{ .enum_literal = "ok" } },
            } },
            .{ .function = .{ .name = "isOk", .declaration = &is_ok, .visibility = .public } },
        },
    };
    try expectRenderedEnum(&enum_decl, "Status",
        \\pub const Status = enum(tags.Raw) {
        \\    ok = 0,
        \\    pub const default_status = .ok;
        \\    pub fn isOk(self: @This()) bool {
        \\        return self == .ok;
        \\    }
        \\};
    );
}
