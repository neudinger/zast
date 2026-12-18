//! Run with `zig build run-extended-control-flow`.
//! Demonstrates compound assignments (`+%=`, `+=`), `comptime` blocks and
//! `comptime var`, labeled block expressions with `break :label value`,
//! `switch` with ranges (`1...3`), `orelse`, `catch |err|`, `defer`, and
//! `errdefer` built via `Builder` and `AstContext`.
//!
//! Expected output:
//! ```zig
//! pub fn evalOpcode(opcode: u8, seed: ?u32, step: anyerror!u32, out: *[4]u32) anyerror!u32 {
//!     comptime {
//!         if (@sizeOf(u32) != 4) @compileError("expected 32-bit word");
//!     }
//!     const base = seed orelse 1;
//!     defer out.*[3] = base;
//!     errdefer out.*[0] = 0;
//!     const delta = step_blk: {
//!         const raw = step catch |err| return err;
//!         break :step_blk raw +% 1;
//!     };
//!     comptime var slot: usize = 0;
//!     inline for (0..4) |lane| {
//!         out.*[slot] +%= delta +% @as(u32, lane);
//!         slot += 1;
//!     }
//!     return switch (opcode) {
//!         0 => base,
//!         1...3 => base +% delta,
//!         else => out.*[2],
//!     };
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
    const size_type = try builder.identRaw("usize");
    const anyerr_type = try builder.identRaw("anyerror");
    const err_word = try builder.errorUnionType(anyerr_type, word_type);
    const opt_word = try builder.optType(word_type);
    const out_arr = try builder.arrayType(try builder.uint(4), word_type, null);
    const out_type = try builder.ptrType(out_arr, .{});

    const opcode = try builder.ident("opcode");
    const seed = try builder.ident("seed");
    const step = try builder.ident("step");
    const out = try builder.ident("out");
    const out_deref = try builder.deref(out);
    const base = try builder.ident("base");
    const delta = try builder.ident("delta");
    const raw = try builder.ident("raw");
    const err_id = try builder.ident("err");
    const slot = try builder.ident("slot");
    const lane = try builder.ident("lane");
    const zero = try builder.uint(0);
    const one = try builder.uint(1);
    const two = try builder.uint(2);
    const three = try builder.uint(3);
    const four = try builder.uint(4);

    const size_check = try builder.binary(
        .bang_equal,
        try builder.builtinCall("@sizeOf", &.{word_type}),
        four,
    );
    const compile_err = try builder.stmtExpr(
        try builder.builtinCall("@compileError", &.{try builder.string("expected 32-bit word")}),
    );
    const comptime_guard = try builder.stmtComptime(try builder.bodyBlock(&.{
        try builder.stmtIf(size_check, try builder.bodyStmt(compile_err), .{}),
    }));

    const step_block = try builder.labeledBlock("step_blk", &.{
        try builder.stmtDecl(
            .constant,
            "raw",
            null,
            try builder.catchExpr(step, "err", try builder.returnExpr(err_id)),
        ),
        try builder.stmtLabeledBreak("step_blk", try builder.binary(.add_wrap, raw, one)),
    });

    const lane_u32 = try builder.builtinCall("@as", &.{ word_type, lane });
    const lane_term = try builder.binary(.add_wrap, delta, lane_u32);
    const unrolled = try builder.stmtFor(
        &.{try builder.forInputRange(zero, four)},
        &.{.{ .name = "lane" }},
        try builder.bodyBlock(&.{
            try builder.stmtCompoundAssign(
                .add_wrap,
                try builder.index(out_deref, slot),
                lane_term,
            ),
            try builder.stmtCompoundAssign(.add, slot, one),
        }),
        .{ .is_inline = true },
    );

    const result_switch = try builder.switchExpr(opcode, &.{
        try builder.switchProng(
            &.{try builder.switchItemExpr(zero)},
            try builder.bodyExpr(base),
            .{},
        ),
        try builder.switchProng(
            &.{try builder.switchItemRange(one, three)},
            try builder.bodyExpr(try builder.binary(.add_wrap, base, delta)),
            .{},
        ),
        try builder.switchElse(try builder.bodyExpr(try builder.index(out_deref, two)), .{}),
    }, .{});

    const eval_opcode = try builder.func(&.{
        try builder.param("opcode", byte_type, .{}),
        try builder.param("seed", opt_word, .{}),
        try builder.param("step", err_word, .{}),
        try builder.param("out", out_type, .{}),
    }, err_word, &.{
        comptime_guard,
        try builder.stmtDecl(.constant, "base", null, try builder.orelseExpr(seed, one)),
        try builder.stmtDefer(try builder.bodyStmt(
            try builder.stmtAssign(try builder.index(out_deref, three), base),
        )),
        try builder.stmtErrdefer(try builder.bodyStmt(
            try builder.stmtAssign(try builder.index(out_deref, zero), zero),
        )),
        try builder.stmtDecl(.constant, "delta", null, try builder.blockExpr(step_block)),
        try builder.stmtComptimeVar("slot", size_type, zero),
        unrolled,
        try builder.stmtReturn(result_switch),
    });

    try printDeclaration(init, eval_opcode, "evalOpcode", .public);
}
