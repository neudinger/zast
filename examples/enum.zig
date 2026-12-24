//! Run with `zig build run-enum`.
//!
//! Expected output:
//! ```zig
//! pub const Status = enum(u8) {
//!     unknown = 0,
//!     ok = 1,
//!     warning = 2,
//!     _,
//! };
//! ```

const std = @import("std");
const zast = @import("zast");
const printDeclaration = @import("support.zig").printDeclaration;

pub fn main(init: std.process.Init) !void {
    const members = [_]zast.Container.Member{
        .{ .field = .{ .name = "unknown", .value = .{ .integer_literal = "0" } } },
        .{ .field = .{ .name = "ok", .value = .{ .integer_literal = "1" } } },
        .{ .field = .{ .name = "warning", .value = .{ .integer_literal = "2" } } },
    };
    const declaration: zast.Container = .{
        .kind = .{ .@"enum" = .{
            .backing_type = .{ .identifier = "u8" },
            .non_exhaustive = true,
        } },
        .members = &members,
    };
    try printDeclaration(init, &declaration, "Status", .public);
}
