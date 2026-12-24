//! Union declarations built from borrowed fields and explicit tag descriptions.
//!
//! ## Coverage
//!
//! - List and array fields remain borrowed, including mutations through aliases.
//! - Pointer constness, deferred field assignment, and empty declarations.
//! - Untagged, inferred, integer-backed, and named-enum tag syntax.
//! - Missing untagged field types rejected before any AST storage is changed.
//!
//! Expected Zig is parsed and formatted with `std.zig.Ast`, then compared
//! with the generated AST's rendering. This does not type-check the unions.
//!
//! Run the component tests with the full suite from `zast/`:
//!
//! ```sh
//! zig build test
//! ```

const std = @import("std");
const zast = @import("zast");
const helpers = @import("helpers.zig");

fn expectRenderedUnion(declaration: *const zast.Container, expected_source: [:0]const u8) !void {
    const allocator = std.testing.allocator;
    const rendered = try helpers.renderDescription(allocator, declaration);
    defer allocator.free(rendered);
    try helpers.expectFormattedSource(allocator, expected_source, rendered);
}

test "union declaration borrows ArrayList fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const builder_allocator = arena.allocator();
    var union_members: std.ArrayList(zast.Container.Member) = .empty;
    try union_members.append(builder_allocator, .{ .field = .{ .name = "none" } });
    try union_members.append(builder_allocator, .{ .field = .{
        .name = "number",
        .type_expression = .{ .identifier = "u32" },
    } });
    const union_decl: zast.Container = .{
        .kind = .{ .@"union" = .inferred },
        .members = union_members.items,
    };
    try std.testing.expect(union_decl.members.ptr == union_members.items.ptr);

    union_members.items[0].field.name = "changed";
    try expectRenderedUnion(&union_decl, "pub const Generated = union(enum) { changed, number: u32, };");
}

test "union declaration borrows a fixed field array" {
    const union_members = [_]zast.Container.Member{
        .{ .field = .{ .name = "none" } },
        .{ .field = .{ .name = "number", .type_expression = .{ .identifier = "u32" } } },
        .{ .field = .{ .name = "boolean", .type_expression = .{ .identifier = "bool" } } },
    };
    const union_decl: zast.Container = .{
        .kind = .{ .@"union" = .inferred },
        .members = &union_members,
    };
    try std.testing.expect(union_decl.members.ptr == union_members[0..].ptr);
    try expectRenderedUnion(&union_decl,
        \\pub const Generated = union(enum) {
        \\    none,
        \\    number: u32,
        \\    boolean: bool,
        \\};
    );
}

test "union declaration supports deferred field assignment" {
    var union_decl: zast.Container = .{ .kind = .{ .@"union" = .inferred } };
    union_decl.members = &.{
        .{ .field = .{ .name = "none" } },
        .{ .field = .{ .name = "number", .type_expression = .{ .identifier = "u32" } } },
    };
    try expectRenderedUnion(&union_decl, "pub const Generated = union(enum) { none, number: u32, };");
}

test "empty union descriptions render cleanly" {
    const empty_union: zast.Container = .{ .kind = .{ .@"union" = .inferred } };
    try expectRenderedUnion(&empty_union, "pub const Generated = union(enum) {};");
}

test "borrowed fields preserve all four union tag syntaxes" {
    const namespace_expression: zast.Expression = .{ .identifier = "tags" };
    const union_members = [_]zast.Container.Member{
        .{ .field = .{ .name = "none", .type_expression = .{ .identifier = "void" } } },
        .{ .field = .{ .name = "number", .type_expression = .{ .identifier = "u32" } } },
    };
    const tag_types = [_]zast.Container.UnionTag{
        .untagged,
        .inferred,
        .{ .backing_type = .{ .identifier = "u8" } },
        .{ .enum_type = .{ .field_access = .{ .base = &namespace_expression, .name = "Kind" } } },
    };
    const expected_sources = [_][:0]const u8{
        "pub const Generated = union { none: void, number: u32, };",
        "pub const Generated = union(enum) { none: void, number: u32, };",
        "pub const Generated = union(enum(u8)) { none: void, number: u32, };",
        "pub const Generated = union(tags.Kind) { none: void, number: u32, };",
    };
    for (tag_types, expected_sources) |tag_type, expected_source| {
        const union_decl: zast.Container = .{
            .kind = .{ .@"union" = tag_type },
            .members = &union_members,
        };
        try expectRenderedUnion(&union_decl, expected_source);
    }
}

test "untagged unions validate current borrowed fields before emitting any syntax" {
    const allocator = std.testing.allocator;
    var union_members = [_]zast.Container.Member{
        .{ .field = .{ .name = "number", .type_expression = .{ .identifier = "u32" } } },
    };
    const union_decl: zast.Container = .{
        .kind = .{ .@"union" = .untagged },
        .members = &union_members,
    };
    try expectRenderedUnion(&union_decl, "pub const Generated = union { number: u32, };");

    // A const declaration still borrows fields that another reference can change.
    union_members[0].field.type_expression = null;
    var context: zast.AstContext = .{};
    defer context.deinit(allocator);
    _ = try context.addNode(allocator, .root, 0, undefined);
    try std.testing.expectError(error.MissingFieldType, context.emitType(allocator, union_decl));
    try std.testing.expectError(error.MissingFieldType, context.emitDecl(allocator, union_decl, "Invalid", .public));
    try std.testing.expectEqual(@as(usize, 0), context.source.items.len);
    try std.testing.expectEqual(@as(usize, 0), context.tokens.len);
    try std.testing.expectEqual(@as(usize, 1), context.nodes.len);
    try std.testing.expectEqual(@as(usize, 0), context.extra_data.items.len);
    try std.testing.expectEqual(@as(usize, 0), context.declarations.items.len);
}
