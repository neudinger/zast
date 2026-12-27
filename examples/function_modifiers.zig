//! Run with `zig build run-function-modifiers`.
//! Demonstrates `packed struct(u32)` explicit backing integers alongside
//! `inline fn`, `noinline fn`, `export fn`, bare and library-qualified
//! `extern fn`, `noalias` parameters, inferred error sets (`!T`), `align(...)`,
//! and `callconv(.c)` on declarations and function pointer types via `Builder`.
//!
//! Expected output:
//! ```zig
//! pub const PacketHeader = packed struct(u32) {
//!     version: u8,
//!     flags: u8,
//!     length: u16,
//! };
//! pub const CCallback = *const fn (u32) callconv(.c) u32;
//! pub extern "c" fn crc32Step(state: u32, byte: u8) callconv(.c) u32;
//! extern fn platformFence() void;
//! pub inline fn addLanes(comptime T: type, noalias src: *const [4]T, noalias dst: *[4]T) !T {
//!     var total: T = 0;
//!     inline for (0..4) |lane| {
//!         dst.*[lane] +%= src.*[lane];
//!         total +%= dst.*[lane];
//!     }
//!     return total;
//! }
//! pub noinline fn computeChecksum(header: PacketHeader) align(16) u32 {
//!     return crc32Step(header.length, header.flags);
//! }
//! pub export fn headerLength(header: PacketHeader) callconv(.c) u16 {
//!     return header.length;
//! }
//! ```

const std = @import("std");
const zast = @import("zast");
const support = @import("support.zig");
const Expr = zast.Expression;

pub fn main(init: std.process.Init) !void {
    var builder = zast.Builder.init(init.gpa);
    defer builder.deinit();

    const c_callconv = try builder.enumLit("c");
    const c_lib = Expr.str("c").string_literal;
    const elem_ty = Expr.ident("T");
    const header_ty = Expr.ident("PacketHeader");

    var packet_header = builder.containerBuilder(.{ .@"struct" = .{
        .layout = .@"packed",
        .backing_type = Expr.ident("u32"),
    } }, null);
    try packet_header.field("version", Expr.ident("u8"), null, .{});
    try packet_header.field("flags", Expr.ident("u8"), null, .{});
    try packet_header.field("length", Expr.ident("u16"), null, .{});

    const callback_alias: zast.Declaration = .{
        .value = (try builder.typeOf(*const fn (u32) callconv(.c) u32)).*,
    };
    const crc32_step = try builder.func(&.{
        try builder.param("state", Expr.ident("u32"), .{}),
        try builder.param("byte", Expr.ident("u8"), .{}),
    }, Expr.ident("u32"), &.{}, .{
        .modifier = .{ .@"extern" = c_lib },
        .calling_convention = c_callconv,
    });
    const platform_fence = try builder.func(&.{}, null, &.{}, .{
        .modifier = .{ .@"extern" = null },
    });

    const lane_array = try builder.array(4, elem_ty);
    const dst_lane = try builder.index(try builder.deref(Expr.ident("dst")), Expr.ident("lane"));
    const src_lane = try builder.index(try builder.deref(Expr.ident("src")), Expr.ident("lane"));
    var add_body = builder.blockBuilder(null);
    const total = try add_body.varDecl("total", elem_ty, 0);
    try add_body.append(try builder.stmt(.@"for", &.{
        .is_inline = true,
        .inputs = &.{.{ .range = .{ .start = Expr.int(0), .end = Expr.int(4) } }},
        .captures = &.{.{ .name = "lane" }},
        .body = try builder.body(&.{
            try builder.stmtOpAssign(.add_wrap, dst_lane, src_lane),
            try builder.stmtOpAssign(.add_wrap, total, dst_lane),
        }),
    }));
    try add_body.ret(total);

    const add_lanes = try builder.func(&.{
        try builder.param("T", Expr.ident("type"), .{ .qualifier = .@"comptime" }),
        try builder.param("src", try builder.ptr(lane_array, .{ .is_const = true }), .{
            .qualifier = .@"noalias",
        }),
        try builder.param("dst", try builder.ptr(lane_array, .{}), .{ .qualifier = .@"noalias" }),
    }, elem_ty, &add_body, .{
        .modifier = .@"inline",
        .inferred_error_set = true,
    });

    const header_len = try builder.field(Expr.ident("header"), "length");
    const checksum_call = try builder.call(Expr.ident("crc32Step"), .{
        header_len,
        try builder.field(Expr.ident("header"), "flags"),
    });
    const compute_checksum = try builder.func(&.{
        try builder.param("header", header_ty, .{}),
    }, Expr.ident("u32"), &.{try builder.stmtReturn(checksum_call)}, .{
        .modifier = .@"noinline",
        .alignment = Expr.intPtr(16),
    });
    const header_length = try builder.func(&.{
        try builder.param("header", header_ty, .{}),
    }, Expr.ident("u16"), &.{try builder.stmtReturn(header_len)}, .{
        .modifier = .@"export",
        .calling_convention = c_callconv,
    });

    try support.printDeclarations(init, .{
        .{ try packet_header.finish(), "PacketHeader", .public },
        .{ callback_alias, "CCallback", .public },
        .{ crc32_step, "crc32Step", .public },
        .{ platform_fence, "platformFence", .private },
        .{ add_lanes, "addLanes", .public },
        .{ compute_checksum, "computeChecksum", .public },
        .{ header_length, "headerLength", .public },
    });
}
