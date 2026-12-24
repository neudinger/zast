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
const printDeclaration = @import("support.zig").printDeclaration;

pub fn main(init: std.process.Init) !void {
    const fields = [_]zast.Field{
        .{ .name = "none" },
        .{ .name = "number", .type_expression = .{ .identifier = "u32" } },
        .{ .name = "boolean", .type_expression = .{ .identifier = "bool" } },
    };
    const declaration: zast.UnionDeclaration = .{
        .tag_type = .inferred,
        .fields = &fields,
    };
    try printDeclaration(init, &declaration, "Payload", .public);

    // Untagged fields require explicit payload types; omit the implicit void case.
    const raw: zast.UnionDeclaration = .{
        .tag_type = .untagged,
        .fields = fields[1..],
    };
    try printDeclaration(init, &raw, "RawPayload", .public);

    const tags = [_]zast.Field{
        .{ .name = "none" },
        .{ .name = "number" },
        .{ .name = "boolean" },
    };
    const kind: zast.EnumDeclaration = .{ .fields = &tags };
    try printDeclaration(init, &kind, "Kind", .public);

    const named: zast.UnionDeclaration = .{
        .tag_type = .{ .enum_type = .{ .identifier = "Kind" } },
        .fields = &fields,
    };
    try printDeclaration(init, &named, "NamedPayload", .public);

    const sized: zast.UnionDeclaration = .{
        .tag_type = .{ .backing_type = .{ .identifier = "u8" } },
        .fields = &fields,
    };
    try printDeclaration(init, &sized, "SizedPayload", .public);
}
