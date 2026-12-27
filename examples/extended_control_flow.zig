//! Run with `zig build run-extended-control-flow`.
//! Demonstrates compound assignments (`+%=`, `+=`, `|=` including in a `while`
//! continue clause), `comptime` blocks, expressions, and local `comptime var`,
//! labeled block expressions with `break :label value`, `orelse`, captureless
//! and capturing `catch`, single-statement `defer`, and block-bodied `errdefer`
//! built via `Builder`.
//!
//! Expected output:
//! ```zig
//! pub fn evalOpcode(seed: ?u32, step: anyerror!u32, out: *[4]u32) anyerror!u32 {
//!     comptime {
//!         if (@sizeOf(u32) != 4) @compileError("expected 32-bit word");
//!     }
//!     const word_bytes: u32 = comptime @sizeOf(u32);
//!     const base = seed orelse word_bytes;
//!     const backup = step catch 1;
//!     defer out.*[3] = base;
//!     errdefer {
//!         out.*[0] = 0;
//!         out.*[1] = 0;
//!     }
//!     const delta = step_blk: {
//!         const raw = step catch |err| return err;
//!         break :step_blk raw +% 1;
//!     };
//!     comptime var slot: usize = 0;
//!     inline for (0..4) |lane| {
//!         out.*[slot] +%= delta +% @as(u32, lane);
//!         slot += 1;
//!     }
//!     var lane_index: usize = 0;
//!     while (lane_index < 4) : (lane_index += 1) {
//!         out.*[lane_index] |= backup;
//!     }
//!     return base +% delta +% out.*[2];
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

    const word_type = try builder.identRaw("u32");
    const size_type = try builder.identRaw("usize");
    const err_word = try builder.expr(.error_union_type, .{
        .error_set = try builder.identRaw("anyerror"),
        .payload_type = word_type,
    });
    const out_type = try bld.ptr(.{ .child_type = try bld.arr(4, word_type) });

    const step = try builder.ident("step");
    const out_deref = try bld.derefIdent("out");
    const base = try builder.ident("base");
    const delta = try builder.ident("delta");
    const slot = try builder.ident("slot");
    const lane_index = try builder.ident("lane_index");
    const zero = try builder.uint(0);
    const one = try builder.uint(1);
    const four = try builder.uint(4);

    const size_of_word = try builder.expr(.builtin_call, .{
        .name = "@sizeOf",
        .arguments = &.{word_type.*},
    });
    const compile_err = try builder.expr(.builtin_call, .{
        .name = "@compileError",
        .arguments = &.{(try builder.string("expected 32-bit word")).*},
    });
    const comptime_guard = try builder.stmt(.@"comptime", ast.block(&.{ast.ifStmt(
        try bld.bin(.bang_equal, size_of_word, four),
        try bld.exprBody(compile_err.*),
        null,
    )}));
    const step_block = try builder.expr(.block, &.{
        .label = "step_blk",
        .statements = &.{
            ast.localVal("raw", .{ .@"catch" = .{
                .left = step,
                .capture = "err",
                .right = try builder.expr(.@"return", try builder.ident("err")),
            } }),
            .{ .expression = .{ .@"break" = &.{
                .label = "step_blk",
                .value = (try bld.bin(.add_wrap, try builder.ident("raw"), one)).*,
            } } },
        },
    });
    const lane_as_word = try builder.expr(.builtin_call, .{
        .name = "@as",
        .arguments = &.{ word_type.*, (try builder.ident("lane")).* },
    });
    const unrolled = try builder.stmt(.@"for", .{
        .is_inline = true,
        .inputs = &.{.{ .range = .{ .start = zero.*, .end = four.* } }},
        .captures = &.{.{ .name = "lane" }},
        .body = ast.block(&.{
            ast.assign(
                .add_wrap,
                (try bld.index(out_deref, slot)).*,
                (try bld.bin(.add_wrap, delta, lane_as_word)).*,
            ),
            ast.assign(.add, slot.*, one.*),
        }),
    });
    const out_lane = (try bld.index(out_deref, lane_index)).*;
    const mask_loop = try builder.stmt(.@"while", .{
        .condition = try bld.bin(.less_than, lane_index, four),
        .continue_expression = &.{ .assignment = .{
            .operator = .add,
            .target = lane_index.*,
            .value = one.*,
        } },
        .body = ast.block(&.{ast.assign(.bit_or, out_lane, (try builder.ident("backup")).*)}),
    });
    const out_two = try bld.index(out_deref, try builder.uint(2));
    const eval_opcode = try builder.create(zast.FunctionDeclaration, .{
        .parameters = &.{
            Bld.param("seed", try builder.expr(.optional_type, word_type)),
            Bld.param("step", err_word),
            Bld.param("out", out_type),
        },
        .return_type = err_word.*,
        .body = .{ .statements = &.{
            comptime_guard,
            ast.local("word_bytes", .{
                .type_expression = word_type.*,
                .value = .{ .@"comptime" = size_of_word },
            }),
            ast.localVal("base", (try bld.bin(
                .@"orelse",
                try builder.ident("seed"),
                try builder.ident("word_bytes"),
            )).*),
            ast.localVal("backup", .{ .@"catch" = .{ .left = step, .right = one } }),
            .{ .@"defer" = try bld.stmtBody(
                ast.assign(null, (try bld.index(out_deref, try builder.uint(3))).*, base.*),
            ) },
            .{ .@"errdefer" = ast.block(&.{
                ast.assign(null, (try bld.index(out_deref, zero)).*, zero.*),
                ast.assign(null, (try bld.index(out_deref, one)).*, zero.*),
            }) },
            ast.localVal("delta", step_block.*),
            ast.local("slot", .{
                .kind = .variable,
                .is_comptime = true,
                .type_expression = size_type.*,
                .value = zero.*,
            }),
            unrolled,
            ast.localVar("lane_index", size_type.*, zero.*),
            mask_loop,
            ast.retPtr(try bld.bin(.add_wrap, try bld.bin(.add_wrap, base, delta), out_two)),
        } },
    });
    try support.printDeclaration(init, eval_opcode, "evalOpcode", .public);
}
