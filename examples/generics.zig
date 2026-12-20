//! Run with `zig build run-generics`.
//! Generic functions mix `comptime` type parameters, `anytype` parameters
//! (including `comptime` and `noalias` `anytype`), and dependent parameter or
//! return types.
//!
//! Expected output:
//! ```zig
//! pub fn readFirst(comptime Item: type, source: anytype, fallback: Item) Item {
//!     if (source.len() == 0) return fallback;
//!     return source.get(0);
//! }
//! pub fn forwardAll(writer: anytype, items: anytype) void {
//!     writer.write(items);
//! }
//! pub fn copyTagged(comptime label: anytype, noalias target: anytype, source: anytype) void {
//!     target.writeTagged(label, source);
//! }
//! ```

const std = @import("std");
const zast = @import("zast");
const printDeclaration = @import("support.zig").printDeclaration;

pub fn main(init: std.process.Init) !void {
    const item_type: zast.Expression = .{ .identifier = "Item" };
    const source: zast.Expression = .{ .identifier = "source" };
    const source_len: zast.Expression = .{ .call = .{
        .callee = &.{ .field_access = .{ .base = &source, .name = "len" } },
    } };
    const zero: zast.Expression = .{ .integer_literal = "0" };
    const is_empty: zast.Expression = .{ .binary = .{
        .operator = .equal_equal,
        .left = &source_len,
        .right = &zero,
    } };
    const return_fallback: zast.Block.Statement = .{
        .return_value = .{ .identifier = "fallback" },
    };
    const read_first: zast.FunctionDeclaration = .{
        .parameters = &.{
            .{ .name = "Item", .is_comptime = true, .type_expression = .{ .identifier = "type" } },
            .{ .name = "source", .is_anytype = true },
            .{ .name = "fallback", .type_expression = item_type },
        },
        .return_type = item_type,
        .body = .{ .statements = &.{
            .{ .@"if" = .{
                .condition = &is_empty,
                .then_body = .{ .statement = &return_fallback },
            } },
            .{ .return_value = .{ .call = .{
                .callee = &.{ .field_access = .{ .base = &source, .name = "get" } },
                .arguments = &.{zero},
            } } },
        } },
    };

    const writer: zast.Expression = .{ .identifier = "writer" };
    const forward_all: zast.FunctionDeclaration = .{
        .parameters = &.{
            .{ .name = "writer", .is_anytype = true },
            .{ .name = "items", .is_anytype = true },
        },
        .body = .{ .statements = &.{.{ .expression = .{ .call = .{
            .callee = &.{ .field_access = .{ .base = &writer, .name = "write" } },
            .arguments = &.{.{ .identifier = "items" }},
        } } }} },
    };

    const target: zast.Expression = .{ .identifier = "target" };
    const copy_tagged: zast.FunctionDeclaration = .{
        .parameters = &.{
            .{ .name = "label", .is_comptime = true, .is_anytype = true },
            .{ .name = "target", .is_noalias = true, .is_anytype = true },
            .{ .name = "source", .is_anytype = true },
        },
        .body = .{ .statements = &.{.{ .expression = .{ .call = .{
            .callee = &.{ .field_access = .{ .base = &target, .name = "writeTagged" } },
            .arguments = &.{ .{ .identifier = "label" }, source },
        } } }} },
    };

    try printDeclaration(init, &read_first, "readFirst", .public);
    try printDeclaration(init, &forward_all, "forwardAll", .public);
    try printDeclaration(init, &copy_tagged, "copyTagged", .public);
}
