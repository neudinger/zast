//! Run with `zig build run-struct`.
//!
//! Expected output:
//! ```zig
//! pub const Counter = struct {
//!     count: u32 = 7,
//!     enabled: bool = true,
//!     pub fn getCount(self: *const Counter) u32 {
//!         return self.count;
//!     }
//! };
//! pub const Point = extern struct {
//!     horizontal: f32,
//!     vertical: f32,
//! };
//! pub const Flags = packed struct {
//!     enabled: bool,
//!     priority: u7,
//! };
//! ```

const std = @import("std");
const zast = @import("zast");
const printDeclarations = @import("support.zig").printDeclarations;

pub fn main(init: std.process.Init) !void {
    const get_count: zast.FunctionDeclaration = .{
        .parameters = &.{.{
            .name = "self",
            .type_spec = .{ .explicit = .{
                .pointer_type = &.{ .child_type = &.{ .identifier = "Counter" }, .is_const = true },
            } },
        }},
        .return_type = .{ .identifier = "u32" },
        .body = .{ .statements = &.{.{ .expression = .{ .@"return" = &.{ .postfix = .{
            .base = &.{ .identifier = "self" },
            .operation = .{ .field = "count" },
        } } } }} },
    };
    const counter: zast.Container = .{ .kind = .{ .@"struct" = .{} }, .members = &.{
        .{ .field = .{
            .name = "count",
            .type_expression = .{ .identifier = "u32" },
            .value = .{ .integer_literal = "7" },
        } },
        .{ .field = .{
            .name = "enabled",
            .type_expression = .{ .identifier = "bool" },
            .value = .{ .identifier = "true" },
        } },
        .{ .function = .{ .name = "getCount", .declaration = &get_count, .visibility = .public } },
    } };
    const point: zast.Container = .{
        .kind = .{ .@"struct" = .{ .layout = .@"extern" } },
        .members = &.{
            .{ .field = .{ .name = "horizontal", .type_expression = .{ .identifier = "f32" } } },
            .{ .field = .{ .name = "vertical", .type_expression = .{ .identifier = "f32" } } },
        },
    };
    const flags: zast.Container = .{
        .kind = .{ .@"struct" = .{ .layout = .@"packed" } },
        .members = &.{
            .{ .field = .{ .name = "enabled", .type_expression = .{ .identifier = "bool" } } },
            .{ .field = .{ .name = "priority", .type_expression = .{ .identifier = "u7" } } },
        },
    };
    try printDeclarations(init, .{
        .{ &counter, "Counter", .public },
        .{ &point, "Point", .public },
        .{ &flags, "Flags", .public },
    });
}
