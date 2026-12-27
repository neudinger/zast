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
const Expr = zast.Expression;

pub fn main(init: std.process.Init) !void {
    var builder = zast.Builder.init(init.gpa);
    defer builder.deinit();

    const generic_space = try builder.enumLit("generic");
    const c_callconv = try builder.enumLit("c");
    const c_lib = Expr.str("c").string_literal;
    const word_ty = Expr.ident("u32");

    var frame = builder.structBuilder(.{});
    try frame.field("version", Expr.ident("u8"), 1, .{
        .doc_comment = "Compile-time protocol version tag.",
        .is_comptime = true,
    });
    try frame.field("payload", word_ty, 0, .{
        .doc_comment = "Aligned payload word.",
        .alignment = Expr.intPtr(8),
    });

    const generic_sig = try builder.typeOf(fn (u32) callconv(.c) u32);
    var step_body = builder.blockBuilder(null);
    try step_body.append(.{ .declaration = .{
        .name = "scratch",
        .declaration = .{
            .kind = .variable,
            .alignment = Expr.int(8),
            .value = (try builder.deref(Expr.ident("ptr"))).*,
        },
    } });
    try step_body.opAssign(.add_wrap, Expr.ident("scratch"), 1);
    try step_body.ret(Expr.ident("scratch"));

    const Decl = zast.Declaration;
    const generic_ptr_ty = try builder.ptr(word_ty, .{ .@"addrspace" = generic_space });
    const generic_fn_ty = try builder.ptr(generic_sig, .{
        .@"addrspace" = generic_space,
        .is_const = true,
    });
    try support.printDeclarations(init, .{
        .{ try frame.finish(), "Frame", .public },
        .{ Decl{ .value = generic_ptr_ty.* }, "GenericPtr", .public },
        .{ Decl{ .value = generic_fn_ty.* }, "GenericFn", .public },
        .{ Decl{
            .kind = .variable,
            .modifier = .@"export",
            .type_expression = word_ty,
            .alignment = Expr.int(16),
            .value = Expr.int(0),
        }, "exported_count", .public },
        .{ Decl{
            .kind = .variable,
            .is_threadlocal = true,
            .type_expression = word_ty,
            .alignment = Expr.int(8),
            .value = Expr.int(0),
        }, "lane_state", .public },
        .{ Decl{
            .kind = .variable,
            .modifier = .{ .@"extern" = c_lib },
            .type_expression = word_ty,
        }, "foreign_flag", .public },
        .{ Decl{
            .type_expression = word_ty,
            .@"addrspace" = generic_space.*,
            .@"linksection" = Expr.str(".rodata"),
            .value = Expr.int(7),
        }, "placed_word", .public },
        .{ try builder.func(&.{
            try builder.param("fmt", try builder.typeOf([*:0]const u8), .{}),
        }, Expr.ident("c_int"), &.{}, .{
            .doc_comment = "External C variadic logger prototype.",
            .modifier = .{ .@"extern" = c_lib },
            .is_var_args = true,
            .calling_convention = c_callconv,
        }), "logFormatted", .public },
        .{ try builder.func(&.{
            try builder.param("ptr", Expr.ident("GenericPtr"), .{}),
        }, word_ty, &step_body, .{
            .doc_comment = "Section-placed function with an explicit address space.",
            .alignment = Expr.intPtr(16),
            .@"addrspace" = generic_space,
            .@"linksection" = try builder.string(".text"),
        }), "placedStep", .public },
    });
}
