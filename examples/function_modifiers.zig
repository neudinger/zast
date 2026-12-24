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
const printDeclaration = @import("support.zig").printDeclaration;

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    var builder = zast.Builder.init(allocator);
    defer builder.deinit();

    const byte_type = try builder.identRaw("u8");
    const half_type = try builder.identRaw("u16");
    const word_type = try builder.identRaw("u32");
    const type_keyword = try builder.identRaw("type");
    const elem_type = try builder.ident("T");
    const header_type = try builder.ident("PacketHeader");
    const c_callconv = try builder.enumLit("c");

    const packet_header = try builder.packedStructDecl(&.{
        try builder.memberField("version", byte_type, null),
        try builder.memberField("flags", byte_type, null),
        try builder.memberField("length", half_type, null),
    }, word_type);

    const callback_sig = try builder.funcWithOptions(&.{
        try builder.param(null, word_type, .{}),
    }, word_type, &.{}, .{
        .calling_convention = c_callconv,
    });
    const callback_ptr = try builder.ptrType(
        try builder.fromType(callback_sig),
        .{ .is_const = true },
    );
    const callback_alias = try builder.decl(.constant, null, callback_ptr);

    const crc32_step = try builder.funcWithOptions(&.{
        try builder.param("state", word_type, .{}),
        try builder.param("byte", byte_type, .{}),
    }, word_type, &.{}, .{
        .modifier = .{ .@"extern" = "c" },
        .calling_convention = c_callconv,
    });
    const platform_fence = try builder.funcWithOptions(&.{}, null, &.{}, .{
        .modifier = .{ .@"extern" = null },
    });

    const lane_array = try builder.arrayType(try builder.uint(4), elem_type, null);
    const src_type = try builder.ptrType(lane_array, .{ .is_const = true });
    const dst_type = try builder.ptrType(lane_array, .{});
    const src = try builder.ident("src");
    const dst = try builder.ident("dst");
    const total = try builder.ident("total");
    const lane = try builder.ident("lane");
    const dst_lane = try builder.index(try builder.deref(dst), lane);
    const src_lane = try builder.index(try builder.deref(src), lane);
    const zero = try builder.uint(0);
    const four = try builder.uint(4);

    const lane_loop = try builder.stmtFor(
        &.{try builder.forInputRange(zero, four)},
        &.{.{ .name = "lane" }},
        try builder.bodyBlock(&.{
            try builder.stmtCompoundAssign(.add_wrap, dst_lane, src_lane),
            try builder.stmtCompoundAssign(.add_wrap, total, dst_lane),
        }),
        .{ .is_inline = true },
    );
    const add_lanes = try builder.funcWithOptions(&.{
        try builder.param("T", type_keyword, .{ .qualifier = .@"comptime" }),
        try builder.param("src", src_type, .{ .qualifier = .@"noalias" }),
        try builder.param("dst", dst_type, .{ .qualifier = .@"noalias" }),
    }, elem_type, &.{
        try builder.stmtDecl(.variable, "total", elem_type, zero),
        lane_loop,
        try builder.stmtReturn(total),
    }, .{
        .modifier = .@"inline",
        .inferred_error_set = true,
    });

    const header_param = try builder.ident("header");
    const header_length_field = try builder.field(header_param, "length");
    const compute_checksum = try builder.funcWithOptions(&.{
        try builder.param("header", header_type, .{}),
    }, word_type, &.{
        try builder.stmtReturn(try builder.call(
            try builder.ident("crc32Step"),
            &.{ header_length_field, try builder.field(header_param, "flags") },
        )),
    }, .{
        .modifier = .@"noinline",
        .alignment = try builder.uint(16),
    });

    const header_length = try builder.funcWithOptions(&.{
        try builder.param("header", header_type, .{}),
    }, half_type, &.{
        try builder.stmtReturn(header_length_field),
    }, .{
        .modifier = .@"export",
        .calling_convention = c_callconv,
    });

    try printDeclaration(init, packet_header, "PacketHeader", .public);
    try printDeclaration(init, callback_alias, "CCallback", .public);
    try printDeclaration(init, crc32_step, "crc32Step", .public);
    try printDeclaration(init, platform_fence, "platformFence", .private);
    try printDeclaration(init, add_lanes, "addLanes", .public);
    try printDeclaration(init, compute_checksum, "computeChecksum", .public);
    try printDeclaration(init, header_length, "headerLength", .public);
}
