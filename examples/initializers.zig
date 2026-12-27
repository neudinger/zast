//! Run with `zig build run-initializers`.
//!
//! Expected output:
//! ```zig
//! pub const Options = struct {
//!     required: bool,
//! };
//! pub const descriptor = .{
//!     .options = Options{ .required = true },
//!     .defaults = .{},
//!     .status = .unknown,
//!     .kind = .string,
//!     .values = .{ 1, 2, 3 },
//!     .bytes = [2]u8{ 4, 5 },
//! };
//! ```

const std = @import("std");
const zast = @import("zast");
const printDeclarations = @import("support.zig").printDeclarations;

pub fn main(init: std.process.Init) !void {
    const options_struct: zast.Container = .{
        .kind = .{ .@"struct" = .{} },
        .members = &.{.{ .field = .{
            .name = "required",
            .type_expression = .{ .identifier = "bool" },
        } }},
    };
    const descriptor: zast.Expression = .{ .initializer = &.{
        .entries = .{ .fields = &.{
            .{ .name = "options", .value = .{ .initializer = &.{
                .type_expression = &.{ .identifier = "Options" },
                .entries = .{ .fields = &.{
                    .{ .name = "required", .value = .{ .identifier = "true" } },
                } },
            } } },
            .{ .name = "defaults", .value = .{ .initializer = &.{} } },
            .{ .name = "status", .value = .{ .enum_literal = "unknown" } },
            .{ .name = "kind", .value = .{ .enum_literal = "string" } },
            .{ .name = "values", .value = .{ .initializer = &.{ .entries = .{ .elements = &.{
                .{ .integer_literal = "1" },
                .{ .integer_literal = "2" },
                .{ .integer_literal = "3" },
            } } } } },
            .{ .name = "bytes", .value = .{ .initializer = &.{
                .type_expression = &.{ .array_type = .{
                    .length = &.{ .integer_literal = "2" },
                    .child_type = &.{ .identifier = "u8" },
                } },
                .entries = .{ .elements = &.{
                    .{ .integer_literal = "4" },
                    .{ .integer_literal = "5" },
                } },
            } } },
        } },
        .trailing_comma = true,
    } };
    try printDeclarations(init, .{
        .{ &options_struct, "Options", .public },
        .{ zast.Declaration{ .value = descriptor }, "descriptor", .public },
    });
}
