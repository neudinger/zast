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
const ast = support.ast;
const Bld = support.Bld;

pub fn main(init: std.process.Init) !void {
    var builder = zast.Builder.init(init.gpa);
    defer builder.deinit();
    const bld: Bld = .{ .inner = &builder };

    const byte_type = try builder.identRaw("u8");
    const half_type = try builder.identRaw("u16");
    const word_type = try builder.identRaw("u32");
    const elem_type = try builder.ident("T");
    const header_type = try builder.ident("PacketHeader");
    const c_callconv = try builder.enumLit("c");
    const c_lib = (try builder.string("c")).string_literal;

    const packet_header = try builder.create(zast.Container, .{
        .kind = .{ .@"struct" = .{ .layout = .@"packed", .backing_type = word_type.* } },
        .members = &.{
            ast.fieldMem("version", byte_type.*, null),
            ast.fieldMem("flags", byte_type.*, null),
            ast.fieldMem("length", half_type.*, null),
        },
    });
    const callback_sig = try builder.create(zast.FunctionDeclaration, .{
        .parameters = &.{Bld.param(null, word_type)},
        .return_type = word_type.*,
        .calling_convention = c_callconv.*,
    });
    const callback_alias = try builder.create(zast.Declaration, .{ .value = (try bld.ptr(.{
        .child_type = try builder.expr(.function_type, callback_sig),
        .is_const = true,
    })).* });
    const crc32_step = try builder.create(zast.FunctionDeclaration, .{
        .modifier = .{ .@"extern" = c_lib },
        .parameters = &.{ Bld.param("state", word_type), Bld.param("byte", byte_type) },
        .calling_convention = c_callconv.*,
        .return_type = word_type.*,
    });
    const platform_fence = try builder.create(zast.FunctionDeclaration, .{
        .modifier = .{ .@"extern" = null },
    });

    const lane_array = try bld.arr(4, elem_type);
    const total = try builder.ident("total");
    const lane = try builder.ident("lane");
    const dst_lane = try bld.index(try bld.derefIdent("dst"), lane);
    const src_lane = try bld.index(try bld.derefIdent("src"), lane);
    const zero = try builder.uint(0);

    const add_lanes = try builder.create(zast.FunctionDeclaration, .{
        .modifier = .@"inline",
        .parameters = &.{
            ast.qualParam("T", .@"comptime", (try builder.identRaw("type")).*),
            ast.qualParam("src", .@"noalias", (try bld.ptr(.{
                .child_type = lane_array,
                .is_const = true,
            })).*),
            ast.qualParam("dst", .@"noalias", (try bld.ptr(.{ .child_type = lane_array })).*),
        },
        .inferred_error_set = true,
        .return_type = elem_type.*,
        .body = .{ .statements = &.{
            ast.localVar("total", elem_type.*, zero.*),
            try builder.stmt(.@"for", .{
                .is_inline = true,
                .inputs = &.{.{ .range = .{ .start = zero.*, .end = (try builder.uint(4)).* } }},
                .captures = &.{.{ .name = "lane" }},
                .body = ast.block(&.{
                    ast.assign(.add_wrap, dst_lane.*, src_lane.*),
                    ast.assign(.add_wrap, total.*, dst_lane.*),
                }),
            }),
            ast.retPtr(total),
        } },
    });

    const header_param = try builder.ident("header");
    const header_len = try bld.field(header_param, "length");
    const checksum_call = try builder.expr(.call, .{
        .callee = try builder.ident("crc32Step"),
        .arguments = &.{ header_len.*, (try bld.field(header_param, "flags")).* },
    });
    const compute_checksum = try builder.create(zast.FunctionDeclaration, .{
        .modifier = .@"noinline",
        .parameters = &.{Bld.param("header", header_type)},
        .alignment = (try builder.uint(16)).*,
        .return_type = word_type.*,
        .body = .{ .statements = &.{ast.retPtr(checksum_call)} },
    });
    const header_length = try builder.create(zast.FunctionDeclaration, .{
        .modifier = .@"export",
        .parameters = &.{Bld.param("header", header_type)},
        .calling_convention = c_callconv.*,
        .return_type = half_type.*,
        .body = .{ .statements = &.{ast.retPtr(header_len)} },
    });

    try support.printDeclarations(init, .{
        .{ packet_header, "PacketHeader", .public },
        .{ callback_alias, "CCallback", .public },
        .{ crc32_step, "crc32Step", .public },
        .{ platform_fence, "platformFence", .private },
        .{ add_lanes, "addLanes", .public },
        .{ compute_checksum, "computeChecksum", .public },
        .{ header_length, "headerLength", .public },
    });
}
