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
const Expr = zast.Expression;

pub fn main(init: std.process.Init) !void {
    var builder = zast.Builder.init(init.gpa);
    defer builder.deinit();

    const err_word = try builder.typeOf(anyerror!u32);
    const out_deref = try builder.deref(Expr.ident("out"));
    const step = Expr.identPtr("step");
    const slot = Expr.identPtr("slot");

    const size_of_word = try builder.builtinCall("@sizeOf", .{Expr.ident("u32")});
    const compile_err = try builder.builtinCall(
        "@compileError",
        .{Expr.str("expected 32-bit word")},
    );
    const step_block = try builder.expr(.block, &.{
        .label = "step_blk",
        .statements = &.{
            try builder.stmtDecl(.constant, "raw", null, Expr{ .@"catch" = .{
                .left = step,
                .capture = "err",
                .right = try builder.expr(.@"return", Expr.identPtr("err")),
            } }),
            .{ .expression = .{ .@"break" = &.{
                .label = "step_blk",
                .value = (try builder.binary(.add_wrap, Expr.ident("raw"), 1)).*,
            } } },
        },
    });
    const lane_as_word = try builder.builtinCall("@as", .{ Expr.ident("u32"), Expr.ident("lane") });

    var body = builder.blockBuilder(null);
    try body.append(try builder.stmt(.@"comptime", try builder.body(&.{try builder.stmt(.@"if", .{
        .condition = try builder.binary(.bang_equal, size_of_word, 4),
        .then_body = try builder.body(zast.Block.Statement{ .expression = compile_err.* }),
    })})));
    try body.append(try builder.stmtDecl(
        .constant,
        "word_bytes",
        Expr.ident("u32"),
        Expr{ .@"comptime" = size_of_word },
    ));
    const base = try body.let(
        "base",
        try builder.binary(.@"orelse", Expr.ident("seed"), Expr.ident("word_bytes")),
    );
    const backup = try body.let("backup", Expr{ .@"catch" = .{
        .left = step,
        .right = Expr.intPtr(1),
    } });
    try body.append(.{
        .@"defer" = try builder.body(try builder.stmtAssign(try builder.index(out_deref, 3), base)),
    });
    try body.append(.{ .@"errdefer" = try builder.body(&.{
        try builder.stmtAssign(try builder.index(out_deref, 0), 0),
        try builder.stmtAssign(try builder.index(out_deref, 1), 0),
    }) });
    const delta = try body.let("delta", step_block);
    try body.append(.{ .declaration = .{
        .name = "slot",
        .declaration = .{
            .kind = .variable,
            .is_comptime = true,
            .type_expression = Expr.ident("usize"),
            .value = Expr.int(0),
        },
    } });
    try body.append(try builder.stmt(.@"for", .{
        .is_inline = true,
        .inputs = &.{.{ .range = .{ .start = Expr.int(0), .end = Expr.int(4) } }},
        .captures = &.{.{ .name = "lane" }},
        .body = try builder.body(&.{
            try builder.stmtOpAssign(
                .add_wrap,
                try builder.index(out_deref, slot),
                try builder.binary(.add_wrap, delta, lane_as_word),
            ),
            try builder.stmtOpAssign(.add, slot, 1),
        }),
    }));
    const lane_index = try body.varDecl("lane_index", Expr.ident("usize"), 0);
    try body.append(try builder.stmt(.@"while", .{
        .condition = try builder.binary(.less_than, lane_index, 4),
        .continue_expression = &.{ .assignment = .{
            .operator = .add,
            .target = lane_index.*,
            .value = Expr.int(1),
        } },
        .body = try builder.body(&.{
            try builder.stmtOpAssign(.bit_or, try builder.index(out_deref, lane_index), backup),
        }),
    }));
    const out_two = try builder.index(out_deref, 2);
    try body.ret(try builder.foldBinary(.add_wrap, .{ base, delta, out_two }));

    const eval_opcode = try builder.func(&.{
        try builder.param("seed", try builder.typeOf(?u32), .{}),
        try builder.param("step", err_word, .{}),
        try builder.param("out", try builder.typeOf(*[4]u32), .{}),
    }, err_word, &body, .{});
    try support.printDeclaration(init, eval_opcode, "evalOpcode", .public);
}
