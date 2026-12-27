//! Run with `zig build run-union`.
//!
//! Expected output:
//! ```zig
//! pub const Payload = union(enum) {
//!     none,
//!     number: u32,
//!     boolean: bool,
//! };
//! pub const RawPayload = union {
//!     number: u32,
//!     boolean: bool,
//! };
//! pub const Kind = enum {
//!     none,
//!     number,
//!     boolean,
//! };
//! pub const NamedPayload = union(Kind) {
//!     none,
//!     number: u32,
//!     boolean: bool,
//! };
//! pub const SizedPayload = union(enum(u8)) {
//!     none,
//!     number: u32,
//!     boolean: bool,
//! };
//! ```

const std = @import("std");
const zast = @import("zast");
const printDeclarations = @import("support.zig").printDeclarations;

pub fn main(init: std.process.Init) !void {
    const members = [_]zast.Container.Member{
        .{ .field = .{ .name = "none" } },
        .{ .field = .{ .name = "number", .type_expression = .{ .identifier = "u32" } } },
        .{ .field = .{ .name = "boolean", .type_expression = .{ .identifier = "bool" } } },
    };
    const tags = [_]zast.Container.Member{
        .{ .field = .{ .name = "none" } },
        .{ .field = .{ .name = "number" } },
        .{ .field = .{ .name = "boolean" } },
    };
    // Untagged fields require explicit payload types; omit the implicit void case.
    try printDeclarations(init, .{
        .{ zast.Container{
            .kind = .{ .@"union" = .inferred },
            .members = &members,
        }, "Payload", .public },
        .{ zast.Container{
            .kind = .{ .@"union" = .untagged },
            .members = members[1..],
        }, "RawPayload", .public },
        .{ zast.Container{ .kind = .{ .@"enum" = .{} }, .members = &tags }, "Kind", .public },
        .{ zast.Container{
            .kind = .{ .@"union" = .{ .enum_type = .{ .identifier = "Kind" } } },
            .members = &members,
        }, "NamedPayload", .public },
        .{ zast.Container{
            .kind = .{ .@"union" = .{ .backing_type = .{ .identifier = "u8" } } },
            .members = &members,
        }, "SizedPayload", .public },
    });
}
