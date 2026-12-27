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
    var bld = zast.Builder.init(init.gpa);
    defer bld.deinit();

    const err_word = Expr.typeOf(anyerror!u32);
    const out_deref = try bld.deref(Expr.ident("out"));
    const step = Expr.identPtr("step");

    const size_of_word = try bld.builtinCall("@sizeOf", .{Expr.ident("u32")});
    const compile_err = try bld.builtinCall("@compileError", .{Expr.str("expected 32-bit word")});
    var step_blk = bld.blockBuilder("step_blk");
    const raw_val = try step_blk.let(
        "raw",
        try bld.catchExpr(step, "err", try bld.expr(.@"return", Expr.identPtr("err"))),
    );
    try step_blk.breakStmt("step_blk", try bld.binary(.add_wrap, raw_val, 1));
    const lane_word = try bld.builtinCall("@as", .{ Expr.ident("u32"), Expr.ident("lane") });

    var body = bld.blockBuilder(null);
    try body.comptimeStmt(.{try bld.stmtIf(
        try bld.binary(.bang_equal, size_of_word, 4),
        compile_err,
        null,
        .{},
    )});
    const word_bytes = try body.letTyped(
        "word_bytes",
        Expr.ident("u32"),
        try bld.comptimeExpr(size_of_word),
    );
    const base = try body.let("base", try bld.orelseExpr(Expr.ident("seed"), word_bytes));
    const backup = try body.let("backup", try bld.catchExpr(step, null, 1));
    try body.deferStmt(try bld.stmtAssign(try bld.index(out_deref, 3), base));
    try body.errdeferStmt(.{
        try bld.stmtAssign(try bld.index(out_deref, 0), 0),
        try bld.stmtAssign(try bld.index(out_deref, 1), 0),
    });
    const delta = try body.let("delta", try bld.blockExpr(&step_blk));
    const slot = try body.localDecl(
        .variable,
        "slot",
        Expr.ident("usize"),
        0,
        .{ .is_comptime = true },
    );
    try body.forStmt(.{try bld.forRange(0, 4)}, &.{.{ .name = "lane" }}, .{
        try bld.stmtOpAssign(
            .add_wrap,
            try bld.index(out_deref, slot),
            try bld.binary(.add_wrap, delta, lane_word),
        ),
        try bld.stmtOpAssign(.add, slot, 1),
    }, .{ .is_inline = true });
    const lane_index = try body.varDecl("lane_index", Expr.ident("usize"), 0);
    try body.whileStmt(try bld.binary(.less_than, lane_index, 4), .{
        try bld.stmtOpAssign(.bit_or, try bld.index(out_deref, lane_index), backup),
    }, .{ .continue_expression = try bld.contOpAssign(.add, lane_index, 1) });
    try body.ret(try bld.foldBinary(.add_wrap, .{ base, delta, try bld.index(out_deref, 2) }));

    const eval_opcode = try bld.func(&.{
        try bld.param("seed", Expr.typeOf(?u32), .{}),
        try bld.param("step", err_word, .{}),
        try bld.param("out", Expr.typeOf(*[4]u32), .{}),
    }, err_word, &body, .{});
    try support.printDeclaration(init, eval_opcode, "evalOpcode", .public);
}
