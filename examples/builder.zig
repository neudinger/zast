//! Run with `zig build run-builder`.
//! `Builder` owns generated descriptors in an arena (`containerBuilder`,
//! `blockBuilder`, `typeOf`, `reset`), escapes keywords, punctuation, and
//! captures (`escape`, `escapeCapture`), formats wide typed literals
//! (`bigUintDecimal`, `bigUintHex`, `int`, `float`, `string`, `char`, `boolean`,
//! `undefExpr`), and produces deterministic fresh names via `NameScope`.
//!
//! Expected output:
//! ```zig
//! pub const Literals = struct {
//!     @"const": bool = true,
//!     @"lane-id": u8 = 0,
//!     pub const prime: u64 = 0xffffffff00000001;
//!     pub const decimal_wide: u256 = 123456789012345678901234567890;
//!     pub const wide: u256 = 0x100000000000000000000000000000001;
//!     pub const min_signed: i64 = -9223372036854775808;
//!     pub const scale: f64 = 1.5;
//!     pub const label: []const u8 = "line1\nline2";
//!     pub const separator: u8 = '\n';
//! };
//! pub fn mixLanes(values: *const [3]u64, seed: ?u64) u64 {
//!     var scratch: u64 = undefined;
//!     if (seed) |@"var"| {
//!         scratch = ~@"var";
//!     } else {
//!         scratch = values[0];
//!     }
//!     const stage_1 = scratch +% values[1];
//!     const stage_2 = stage_1 +% values[2];
//!     const @"lane-mix_0" = stage_2 +% values[0];
//!     return @"lane-mix_0";
//! }
//! ```

const std = @import("std");
const zast = @import("zast");
const support = @import("support.zig");
const Expr = zast.Expression;

pub fn main(init: std.process.Init) !void {
    var bld = zast.Builder.init(init.gpa);
    defer bld.deinit();

    const u256_ty = Expr.ident("u256");
    var literals = bld.containerBuilder(.{ .@"struct" = .{} }, null);
    try literals.field("const", Expr.ident("bool"), true, .{});
    try literals.field("lane-id", Expr.ident("u8"), 0, .{});
    const prime_hex = try bld.uintHex(@as(u64, 0xffffffff00000001));
    try literals.constDecl(.public, "prime", Expr.ident("u64"), prime_hex);
    try literals.constDecl(
        .public,
        "decimal_wide",
        u256_ty,
        try bld.bigUintDecimal("123456789012345678901234567890"),
    );
    try literals.constDecl(
        .public,
        "wide",
        u256_ty,
        try bld.bigUintHex("100000000000000000000000000000001"),
    );
    try literals.constDecl(.public, "min_signed", Expr.ident("i64"), std.math.minInt(i64));
    try literals.constDecl(.public, "scale", Expr.ident("f64"), try bld.float(@as(f64, 1.5)));
    const label_val = try bld.string("line1\nline2");
    try literals.constDecl(.public, "label", try bld.typeOf([]const u8), label_val);
    try literals.constDecl(.public, "separator", Expr.ident("u8"), try bld.char('\n'));
    try support.printDeclaration(init, try literals.finish(), "Literals", .public);

    // Release the previous arena and `NameScope` before building the next declaration.
    _ = bld.reset(.retain_capacity);

    // Reserve existing bindings so `freshName` deterministically skips `stage_0`.
    _ = try bld.reserveName("values");
    _ = try bld.reserveName("stage_0");

    const values = Expr.identPtr("values");
    const first_lane = try bld.index(values, 0);
    const escaped_capture = try bld.escapeCapture("var");

    var body = bld.blockBuilder(null);
    const scratch = try body.varDecl("scratch", Expr.ident("u64"), zast.Builder.undefExpr());
    const inv_cap = try bld.unary(.bit_not, try bld.identRaw(escaped_capture));
    try body.ifStmt(
        Expr.ident("seed"),
        .{try bld.stmtAssign(scratch, inv_cap)},
        .{try bld.stmtAssign(scratch, first_lane)},
        .{ .payload_capture = .{ .name = escaped_capture } },
    );

    var running = scratch;
    for (1..3) |lane_idx| {
        const lane = try bld.index(values, lane_idx);
        running = try body.letFresh("stage", try bld.binary(.add_wrap, running, lane));
    }

    // Punctuated fresh names are escaped once without double-escaping.
    const final_ref = try body.letFresh("lane-mix", try bld.binary(.add_wrap, running, first_lane));
    try body.ret(final_ref);

    const mix_lanes = try bld.func(&.{
        try bld.param("values", try bld.typeOf(*const [3]u64), .{}),
        try bld.param("seed", try bld.typeOf(?u64), .{}),
    }, Expr.ident("u64"), &body, .{});
    try support.printDeclaration(init, mix_lanes, "mixLanes", .public);
}
