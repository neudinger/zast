//! Run with `zig build run-qualifiers-and-abi`.
//! Demonstrates `Field` `comptime`/`align`, pointer `addrspace`, `Declaration`
//! `export`/`extern`/`threadlocal`/`align`/`addrspace`/`linksection` layouts,
//! and `FunctionDeclaration` variadics (`...`), `addrspace`, `linksection`, and
//! `doc_comment` via `Builder`.
//!
//! Expected output:
//! ```zig
//! pub const Frame = struct {
//!     /// Compile-time protocol version tag.
//!     comptime version: u8 = 1,
//!     /// Aligned payload word.
//!     payload: u32 align(8) = 0,
//! };
//! pub const GenericPtr = *addrspace(.generic) u32;
//! pub const GenericFn = *addrspace(.generic) const fn (u32) callconv(.c) u32;
//! pub export var exported_count: u32 align(16) = 0;
//! pub threadlocal var lane_state: u32 align(8) = 0;
//! pub extern "c" var foreign_flag: u32;
//! pub const placed_word: u32 addrspace(.generic) linksection(".rodata") = 7;
//! /// External C variadic logger prototype.
//! pub extern "c" fn logFormatted(fmt: [*:0]const u8, ...) callconv(.c) c_int;
//! /// Section-placed function with an explicit address space.
//! pub fn placedStep(ptr: GenericPtr) align(16) addrspace(.generic) linksection(".text") u32 {
//!     var scratch align(8) = ptr.*;
//!     scratch +%= 1;
//!     return scratch;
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
    const word_type = try builder.identRaw("u32");
    const zero = try builder.uint(0);
    const one = try builder.uint(1);
    const eight = try builder.uint(8);
    const sixteen = try builder.uint(16);
    const generic_space = try builder.enumLit("generic");
    const c_callconv = try builder.enumLit("c");
    const c_lib = (try builder.string("c")).string_literal;

    const generic_sig = try builder.create(zast.FunctionDeclaration, .{
        .parameters = &.{Bld.param(null, word_type)},
        .calling_convention = c_callconv.*,
        .return_type = word_type.*,
    });
    const fmt_ptr = try bld.ptr(.{
        .kind = .{ .many = zero },
        .child_type = byte_type,
        .is_const = true,
    });
    const scratch = try builder.ident("scratch");
    const decl = zast.Declaration;

    try support.printDeclarations(init, .{
        .{ try builder.create(zast.Container, .{
            .kind = .{ .@"struct" = .{} },
            .members = &.{
                .{ .field = try builder.make(zast.Field, .{
                    .doc_comment = "Compile-time protocol version tag.",
                    .is_comptime = true,
                    .name = "version",
                    .type_expression = byte_type.*,
                    .value = one.*,
                }) },
                .{ .field = .{
                    .doc_comment = "Aligned payload word.",
                    .name = "payload",
                    .type_expression = word_type.*,
                    .alignment = eight.*,
                    .value = zero.*,
                } },
            },
        }), "Frame", .public },
        .{ try builder.create(decl, .{ .value = (try bld.ptr(.{
            .child_type = word_type,
            .@"addrspace" = generic_space,
        })).* }), "GenericPtr", .public },
        .{ try builder.create(decl, .{ .value = (try bld.ptr(.{
            .child_type = try builder.expr(.function_type, generic_sig),
            .@"addrspace" = generic_space,
            .is_const = true,
        })).* }), "GenericFn", .public },
        .{ try builder.create(decl, .{
            .kind = .variable,
            .modifier = .@"export",
            .type_expression = word_type.*,
            .alignment = sixteen.*,
            .value = zero.*,
        }), "exported_count", .public },
        .{ try builder.create(decl, .{
            .kind = .variable,
            .is_threadlocal = true,
            .type_expression = word_type.*,
            .alignment = eight.*,
            .value = zero.*,
        }), "lane_state", .public },
        .{ try builder.create(decl, .{
            .kind = .variable,
            .modifier = .{ .@"extern" = c_lib },
            .type_expression = word_type.*,
        }), "foreign_flag", .public },
        .{ try builder.create(decl, .{
            .type_expression = word_type.*,
            .@"addrspace" = generic_space.*,
            .@"linksection" = (try builder.string(".rodata")).*,
            .value = (try builder.uint(7)).*,
        }), "placed_word", .public },
        .{ try builder.create(zast.FunctionDeclaration, .{
            .doc_comment = "External C variadic logger prototype.",
            .modifier = .{ .@"extern" = c_lib },
            .parameters = &.{Bld.param("fmt", fmt_ptr)},
            .is_var_args = true,
            .calling_convention = c_callconv.*,
            .return_type = (try builder.identRaw("c_int")).*,
        }), "logFormatted", .public },
        .{ try builder.create(zast.FunctionDeclaration, .{
            .doc_comment = "Section-placed function with an explicit address space.",
            .parameters = &.{Bld.param("ptr", try builder.ident("GenericPtr"))},
            .alignment = sixteen.*,
            .@"addrspace" = generic_space.*,
            .@"linksection" = (try builder.string(".text")).*,
            .return_type = word_type.*,
            .body = .{ .statements = &.{
                ast.local("scratch", .{
                    .kind = .variable,
                    .alignment = eight.*,
                    .value = (try bld.derefIdent("ptr")).*,
                }),
                ast.assign(.add_wrap, scratch.*, one.*),
                ast.retPtr(scratch),
            } },
        }), "placedStep", .public },
    });
}
