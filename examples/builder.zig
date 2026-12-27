//! Run with `zig build run-builder`.
//! `Builder` owns generated descriptors in an arena (`create`, `make`, `expr`,
//! `stmt`, `reset`, `allocator`), escapes keywords, punctuation, and captures
//! (`escape`, `escapeCapture`), formats wide typed literals (`bigUintDecimal`,
//! `bigUintHex`, `int`, `string`, `char`, `boolean`, `undefExpr`), and produces
//! deterministic fresh names via `NameScope`.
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
const ast = support.ast;
const Bld = support.Bld;

pub fn main(init: std.process.Init) !void {
    var builder = zast.Builder.init(init.gpa);
    defer builder.deinit();
    const bld: Bld = .{ .inner = &builder };

    const byte_type = try builder.identRaw("u8");
    const word_type = try builder.identRaw("u64");
    const wide_type = try builder.identRaw("u256");
    const text_type = try bld.slice(byte_type, true);
    const min_i64 = try builder.int(std.math.minInt(i64));
    const literals = try builder.create(zast.Container, .{
        .kind = .{ .@"struct" = .{} },
        .members = &.{
            .{ .field = try builder.make(zast.Field, .{
                .name = try builder.escape("const"),
                .type_expression = (try builder.identRaw("bool")).*,
                .value = zast.Builder.boolean(true).*,
            }) },
            ast.fieldMem(try builder.escape("lane-id"), byte_type.*, (try builder.uint(0)).*),
            Bld.pubConst("prime", word_type, try builder.uintHex(@as(u64, 0xffffffff00000001))),
            Bld.pubConst(
                "decimal_wide",
                wide_type,
                try builder.bigUintDecimal("123456789012345678901234567890"),
            ),
            Bld.pubConst(
                "wide",
                wide_type,
                try builder.bigUintHex("100000000000000000000000000000001"),
            ),
            Bld.pubConst("min_signed", try builder.identRaw("i64"), min_i64),
            Bld.pubConst("label", text_type, try builder.string("line1\nline2")),
            Bld.pubConst("separator", byte_type, try builder.char('\n')),
        },
    });
    try support.printDeclaration(init, literals, "Literals", .public);

    // Release the previous arena and `NameScope` before building the next declaration.
    _ = builder.reset(.retain_capacity);

    const lane_word = try builder.identRaw("u64");
    const opt_word = try builder.expr(.optional_type, lane_word);
    // Reserve existing bindings so `freshName` deterministically skips `stage_0`.
    _ = try builder.reserveName("values");
    _ = try builder.reserveName("stage_0");

    const values = try builder.ident("values");
    const scratch = try builder.ident("scratch");
    const first_lane = try bld.index(values, try builder.uint(0));
    const escaped_capture = try builder.escapeCapture("var");

    const arena = builder.allocator();
    var statements: std.ArrayList(zast.Block.Statement) = .empty;
    try statements.append(arena, try builder.stmt(.declaration, .{
        .name = "scratch",
        .declaration = .{
            .kind = .variable,
            .type_expression = lane_word.*,
            .value = zast.Builder.undefExpr().*,
        },
    }));
    const inv_cap = try builder.expr(.unary, .{
        .operator = .bit_not,
        .operand = try builder.identRaw(escaped_capture),
    });
    try statements.append(arena, try builder.stmt(.@"if", .{
        .condition = try builder.ident("seed"),
        .payload_capture = .{ .name = escaped_capture },
        .then_body = ast.block(&.{ast.assign(null, scratch.*, inv_cap.*)}),
        .else_branch = .{ .body = ast.block(&.{ast.assign(null, scratch.*, first_lane.*)}) },
    }));

    var running = scratch;
    for (1..3) |index| {
        const step_name = try builder.freshName("stage");
        const lane = try bld.index(values, try builder.uint(index));
        const sum = try bld.bin(.add_wrap, running, lane);
        try statements.append(arena, ast.localVal(step_name, sum.*));
        running = try builder.identRaw(step_name);
    }

    // Punctuated fresh names are escaped once; `identRaw` avoids double-escaping.
    const final_name = try builder.freshName("lane-mix");
    try statements.appendSlice(arena, &.{
        ast.localVal(final_name, (try bld.bin(.add_wrap, running, first_lane)).*),
        ast.retPtr(try builder.identRaw(final_name)),
    });

    const input_type = try bld.ptr(.{ .child_type = try bld.arr(3, lane_word), .is_const = true });
    const mix_lanes = try builder.create(zast.FunctionDeclaration, .{
        .parameters = &.{ Bld.param("values", input_type), Bld.param("seed", opt_word) },
        .return_type = lane_word.*,
        .body = .{ .statements = statements.items },
    });
    try support.printDeclaration(init, mix_lanes, "mixLanes", .public);
}
