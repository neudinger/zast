//! Run with `zig build run-function`.
//!
//! Expected output:
//! ```zig
//! pub fn identity(value: u32) u32 {
//!     return value;
//! }
//! ```

const std = @import("std");
const zast = @import("zast");
const printDeclaration = @import("support.zig").printDeclaration;

pub fn main(init: std.process.Init) !void {
    const declaration: zast.FunctionDeclaration = .{
        .parameters = &.{.{
            .name = "value",
            .type_spec = .{ .explicit = .{ .identifier = "u32" } },
        }},
        .return_type = .{ .identifier = "u32" },
        .body = .{ .statements = &.{
            .{ .expression = .{ .@"return" = &.{ .identifier = "value" } } },
        } },
    };
    try printDeclaration(init, &declaration, "identity", .public);
}
