//! Shared container rendering and allocation-failure checks through enum and union declarations.
//!
//! ## Coverage
//!
//! - Empty bodies and bodies with one, two, or three members.
//! - Exact expected source for inferred enums and inferred tagged unions.
//! - Reparsing the rendered file without syntax errors.
//! - Cleanup when shared container or named-declaration emission cannot allocate.
//!
//! These tests exercise member-storage boundaries through the public generators.
//! Generator-specific behavior belongs in its own test module. Reparsing checks
//! syntax, not semantic validity.
//!
//! Run `zig build test` from the `zast` directory.

const std = @import("std");
const zast = @import("zast");
const helpers = @import("helpers.zig");

test "enum and union bodies preserve source across zero through three members" {
    const allocator = std.testing.allocator;
    const member_descriptions = [_]zast.Container.Member{
        .{ .field = .{ .name = "first" } },
        .{ .field = .{ .name = "second" } },
        .{ .field = .{ .name = "third" } },
    };
    const expected_bodies = [_][]const u8{
        "{};\n",
        "{\n    first,\n};\n",
        "{\n    first,\n    second,\n};\n",
        "{\n    first,\n    second,\n    third,\n};\n",
    };
    const kinds = [_]zast.Container.Kind{
        .{ .@"enum" = .{} },
        .{ .@"union" = .inferred },
    };
    const keywords = [_][]const u8{ "enum", "union(enum)" };
    for (kinds, keywords) |kind, keyword| {
        for (expected_bodies, 0..) |expected_body, member_count| {
            const description: zast.Container = .{
                .kind = kind,
                .members = member_descriptions[0..member_count],
            };

            const rendered = try helpers.renderDescription(allocator, &description);
            defer allocator.free(rendered);
            const expected = try std.fmt.allocPrint(allocator, "pub const Generated = {s} {s}", .{
                keyword, expected_body,
            });
            defer allocator.free(expected);
            try std.testing.expectEqualStrings(expected, rendered);

            const parsed_source = try allocator.dupeSentinel(u8, rendered, 0);
            defer allocator.free(parsed_source);
            var parsed_tree = try std.zig.Ast.parse(allocator, parsed_source, .{ .mode = .zig });
            defer parsed_tree.deinit(allocator);
            try std.testing.expectEqual(@as(usize, 0), parsed_tree.errors.len);
        }
    }
}

fn allocationScenario(allocator: std.mem.Allocator) !void {
    const member_descriptions = [_]zast.Container.Member{
        .{ .field = .{ .name = "first" } },
        .{ .field = .{ .name = "second" } },
        .{ .field = .{ .name = "third" } },
    };
    const containers = [_]zast.Container{
        .{
            .kind = .{ .@"enum" = .{
                .backing_type = .{ .identifier = "u8" },
                .non_exhaustive = true,
            } },
            .members = &member_descriptions,
        },
        .{
            .kind = .{ .@"union" = .inferred },
            .members = &member_descriptions,
        },
    };
    for (&containers) |*description| {
        const rendered = try helpers.renderDescription(allocator, description);
        defer allocator.free(rendered);
    }
}

test "shared container and declaration emission clean up allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationScenario, .{});
}
