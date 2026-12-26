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
const printDeclaration = @import("support.zig").printDeclaration;

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    var builder = zast.Builder.init(allocator);
    defer builder.deinit();

    const byte_type = try builder.identRaw("u8");
    const word_type = try builder.identRaw("u32");
    const zero = try builder.uint(0);
    const one = try builder.uint(1);
    const eight = try builder.uint(8);
    const sixteen = try builder.uint(16);
    const generic_space = try builder.enumLit("generic");
    const c_callconv = try builder.enumLit("c");
    const c_lib = (try builder.string("c")).string_literal;

    const frame = try builder.create(zast.Container, .{
        .kind = .{ .@"struct" = .{} },
        .members = &.{
            .{ .field = try builder.make(zast.Field, .{
                .doc_comment = "Compile-time protocol version tag.",
                .is_comptime = true,
                .name = "version",
                .type_expression = byte_type,
                .value = one,
            }) },
            .{ .field = .{
                .doc_comment = "Aligned payload word.",
                .name = "payload",
                .type_expression = word_type,
                .alignment = eight,
                .value = zero,
            } },
        },
    });

    const generic_ptr = try builder.create(zast.Declaration, .{
        .value = try builder.expr(.pointer_type, .{
            .child_type = word_type,
            .@"addrspace" = generic_space,
        }),
    });
    const generic_sig = try builder.func(&.{
        try builder.param(null, word_type, .{}),
    }, word_type, &.{}, .{
        .calling_convention = c_callconv,
    });
    const generic_fn = try builder.create(zast.Declaration, .{
        .value = try builder.expr(.pointer_type, .{
            .child_type = try builder.fromType(generic_sig),
            .@"addrspace" = generic_space,
            .is_const = true,
        }),
    });

    const exported_count = try builder.create(zast.Declaration, .{
        .kind = .variable,
        .modifier = .@"export",
        .type_expression = word_type,
        .alignment = sixteen,
        .value = zero,
    });
    const lane_state = try builder.create(zast.Declaration, .{
        .kind = .variable,
        .is_threadlocal = true,
        .type_expression = word_type,
        .alignment = eight,
        .value = zero,
    });
    const foreign_flag = try builder.create(zast.Declaration, .{
        .kind = .variable,
        .modifier = .{ .@"extern" = c_lib },
        .type_expression = word_type,
    });
    const placed_word = try builder.create(zast.Declaration, .{
        .type_expression = word_type,
        .@"addrspace" = generic_space,
        .@"linksection" = try builder.string(".rodata"),
        .value = try builder.uint(7),
    });

    const fmt_type = try builder.expr(.pointer_type, .{
        .kind = .{ .many = zero },
        .child_type = byte_type,
        .is_const = true,
    });
    const log_formatted = try builder.func(&.{
        try builder.param("fmt", fmt_type, .{}),
    }, try builder.identRaw("c_int"), &.{}, .{
        .doc_comment = "External C variadic logger prototype.",
        .modifier = .{ .@"extern" = c_lib },
        .is_var_args = true,
        .calling_convention = c_callconv,
    });

    const scratch = try builder.ident("scratch");
    const placed_step = try builder.func(&.{
        try builder.param("ptr", try builder.ident("GenericPtr"), .{}),
    }, word_type, &.{
        try builder.stmt(.declaration, .{
            .name = "scratch",
            .declaration = .{
                .kind = .variable,
                .alignment = eight,
                .value = try builder.deref(try builder.ident("ptr")),
            },
        }),
        try builder.stmt(.assignment, .{ .operator = .add_wrap, .target = scratch, .value = one }),
        try builder.stmtReturn(scratch),
    }, .{
        .doc_comment = "Section-placed function with an explicit address space.",
        .alignment = sixteen,
        .@"addrspace" = generic_space,
        .@"linksection" = try builder.string(".text"),
    });

    try printDeclaration(init, frame, "Frame", .public);
    try printDeclaration(init, generic_ptr, "GenericPtr", .public);
    try printDeclaration(init, generic_fn, "GenericFn", .public);
    try printDeclaration(init, exported_count, "exported_count", .public);
    try printDeclaration(init, lane_state, "lane_state", .public);
    try printDeclaration(init, foreign_flag, "foreign_flag", .public);
    try printDeclaration(init, placed_word, "placed_word", .public);
    try printDeclaration(init, log_formatted, "logFormatted", .public);
    try printDeclaration(init, placed_step, "placedStep", .public);
}
