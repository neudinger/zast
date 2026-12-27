//! Run with `zig build run-function-types`.
//! Function type parameters omit names; the default callback is callable.
//!
//! Expected output:
//! ```zig
//! pub const Handler = struct {
//!     callback: *const fn (u32, u5) u32 = shift,
//!     fn shift(value: u32, amount: u5) u32 {
//!         return value << amount;
//!     }
//! };
//! ```

const std = @import("std");
const zast = @import("zast");
const printDeclaration = @import("support.zig").printDeclaration;

pub fn main(init: std.process.Init) !void {
    const value_type: zast.Expression = .{ .identifier = "u32" };
    const amount_type: zast.Expression = .{ .identifier = "u5" };
    const signature: zast.FunctionDeclaration = .{
        .parameters = &.{
            .{ .type_spec = .{ .explicit = value_type } },
            .{ .type_spec = .{ .explicit = amount_type } },
        },
        .return_type = value_type,
    };
    const shift: zast.FunctionDeclaration = .{
        .parameters = &.{
            .{ .name = "value", .type_spec = .{ .explicit = value_type } },
            .{ .name = "amount", .type_spec = .{ .explicit = amount_type } },
        },
        .return_type = value_type,
        .body = .{ .statements = &.{.{ .expression = .{ .@"return" = &.{ .binary = .{
            .operator = .shl,
            .left = &.{ .identifier = "value" },
            .right = &.{ .identifier = "amount" },
        } } } }} },
    };
    const handler: zast.Container = .{ .kind = .{ .@"struct" = .{} }, .members = &.{
        .{ .field = .{
            .name = "callback",
            .type_expression = .{ .pointer_type = &.{
                .child_type = &.{ .function_type = &signature },
                .is_const = true,
            } },
            .value = .{ .identifier = "shift" },
        } },
        .{ .function = .{ .name = "shift", .declaration = &shift } },
    } };
    try printDeclaration(init, &handler, "Handler", .public);
}
