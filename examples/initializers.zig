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
const support = @import("support.zig");
const Expr = zast.Expression;

pub fn main(init: std.process.Init) !void {
    const options_struct: zast.Container = .{
        .kind = .{ .@"struct" = .{} },
        .members = &.{support.ast.fieldMem("required", Expr.ident("bool"), null)},
    };
    const descriptor: Expr = .{ .initializer = &.{
        .entries = .{ .fields = &.{
            .{ .name = "options", .value = .{ .initializer = &.{
                .type_expression = Expr.identPtr("Options"),
                .entries = .{ .fields = &.{.{ .name = "required", .value = Expr.ident("true") }} },
            } } },
            .{ .name = "defaults", .value = .{ .initializer = &.{} } },
            .{ .name = "status", .value = Expr.tag("unknown") },
            .{ .name = "kind", .value = Expr.tag("string") },
            .{ .name = "values", .value = .{ .initializer = &.{
                .entries = .{ .elements = &.{ Expr.int(1), Expr.int(2), Expr.int(3) } },
            } } },
            .{ .name = "bytes", .value = .{ .initializer = &.{
                .type_expression = Expr.typeOfPtr([2]u8),
                .entries = .{ .elements = &.{ Expr.int(4), Expr.int(5) } },
            } } },
        } },
        .trailing_comma = true,
    } };
    try support.printDeclarations(init, .{
        .{ &options_struct, "Options", .public },
        .{ zast.Declaration{ .value = descriptor }, "descriptor", .public },
    });
}
