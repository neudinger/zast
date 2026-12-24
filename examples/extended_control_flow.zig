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
const printDeclaration = @import("support.zig").printDeclaration;

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    var builder = zast.Builder.init(allocator);
    defer builder.deinit();

    const word_type = try builder.identRaw("u32");
    const size_type = try builder.identRaw("usize");
    const err_word = try builder.expr(.error_union_type, .{
        .error_set = try builder.identRaw("anyerror"),
        .payload_type = word_type,
    });
    const out_type = try builder.expr(.pointer_type, .{
        .kind = .single,
        .child_type = try builder.expr(.array_type, .{
            .length = try builder.uint(4),
            .child_type = word_type,
        }),
    });

    const step = try builder.ident("step");
    const out_deref = try builder.deref(try builder.ident("out"));
    const base = try builder.ident("base");
    const delta = try builder.ident("delta");
    const slot = try builder.ident("slot");
    const lane_index = try builder.ident("lane_index");
    const zero = try builder.uint(0);
    const one = try builder.uint(1);
    const four = try builder.uint(4);

    const size_of_word = try builder.builtinCall("@sizeOf", &.{word_type});
    const compile_err = try builder.stmt(
        .expression,
        try builder.builtinCall("@compileError", &.{try builder.string("expected 32-bit word")}),
    );
    const comptime_guard = try builder.stmt(.@"comptime", try builder.bodyBlock(&.{
        try builder.stmt(.@"if", .{
            .condition = try builder.binary(.bang_equal, size_of_word, four),
            .then_body = try builder.bodyStmt(compile_err),
        }),
    }));

    const step_block = try builder.expr(.block, .{
        .label = "step_blk",
        .statements = &.{
            try builder.stmtDecl(
                .constant,
                "raw",
                null,
                try builder.expr(.@"catch", .{
                    .left = step,
                    .capture = "err",
                    .right = try builder.expr(.@"return", try builder.ident("err")),
                }),
            ),
            try builder.stmt(.@"break", .{
                .label = "step_blk",
                .value = try builder.binary(.add_wrap, try builder.ident("raw"), one),
            }),
        },
    });

    const lane_term = try builder.binary(
        .add_wrap,
        delta,
        try builder.builtinCall("@as", &.{ word_type, try builder.ident("lane") }),
    );
    const unrolled = try builder.stmt(.@"for", .{
        .is_inline = true,
        .inputs = &.{.{ .range = .{ .start = zero, .end = four } }},
        .captures = &.{.{ .name = "lane" }},
        .body = try builder.bodyBlock(&.{
            try builder.stmt(.assignment, .{
                .operator = .add_wrap,
                .target = try builder.index(out_deref, slot),
                .value = lane_term,
            }),
            try builder.stmt(.assignment, .{
                .operator = .add,
                .target = slot,
                .value = one,
            }),
        }),
    });

    const mask_loop = try builder.stmt(.@"while", .{
        .condition = try builder.binary(.less_than, lane_index, four),
        .continue_expression = .{ .assignment = .{
            .operator = .add,
            .target = lane_index,
            .value = one,
        } },
        .body = try builder.bodyBlock(&.{
            try builder.stmt(.assignment, .{
                .operator = .bit_or,
                .target = try builder.index(out_deref, lane_index),
                .value = try builder.ident("backup"),
            }),
        }),
    });

    const eval_opcode = try builder.func(&.{
        try builder.param("seed", try builder.expr(.optional_type, word_type), .{}),
        try builder.param("step", err_word, .{}),
        try builder.param("out", out_type, .{}),
    }, err_word, &.{
        comptime_guard,
        try builder.stmtDecl(
            .constant,
            "word_bytes",
            word_type,
            try builder.expr(.@"comptime", size_of_word),
        ),
        try builder.stmtDecl(
            .constant,
            "base",
            null,
            try builder.binary(.@"orelse", try builder.ident("seed"), try builder.ident("word_bytes")),
        ),
        try builder.stmtDecl(
            .constant,
            "backup",
            null,
            try builder.expr(.@"catch", .{ .left = step, .right = one }),
        ),
        try builder.stmt(.@"defer", try builder.bodyStmt(
            try builder.stmtAssign(try builder.index(out_deref, try builder.uint(3)), base),
        )),
        try builder.stmt(.@"errdefer", try builder.bodyBlock(&.{
            try builder.stmtAssign(try builder.index(out_deref, zero), zero),
            try builder.stmtAssign(try builder.index(out_deref, one), zero),
        })),
        try builder.stmtDecl(.constant, "delta", null, step_block),
        try builder.stmt(.declaration, .{
            .name = "slot",
            .declaration = .{
                .kind = .variable,
                .is_comptime = true,
                .type_expression = size_type,
                .value = zero,
            },
        }),
        unrolled,
        try builder.stmtDecl(.variable, "lane_index", size_type, zero),
        mask_loop,
        try builder.stmtReturn(try builder.binary(
            .add_wrap,
            try builder.binary(.add_wrap, base, delta),
            try builder.index(out_deref, try builder.uint(2)),
        )),
    }, .{});

    try printDeclaration(init, eval_opcode, "evalOpcode", .public);
}
