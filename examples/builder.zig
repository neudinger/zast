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
const printDeclaration = @import("support.zig").printDeclaration;

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    var builder = zast.Builder.init(allocator);
    defer builder.deinit();

    const byte_type = try builder.identRaw("u8");
    const word_type = try builder.identRaw("u64");
    const wide_type = try builder.identRaw("u256");
    const text_type = try builder.expr(.pointer_type, .{
        .kind = .{ .slice = null },
        .child_type = byte_type,
        .is_const = true,
    });

    const literals = try builder.create(zast.Container, .{
        .kind = .{ .@"struct" = .{} },
        .members = &.{
            .{ .field = try builder.make(zast.Field, .{
                .name = try builder.escape("const"),
                .type_expression = try builder.identRaw("bool"),
                .value = zast.Builder.boolean(true),
            }) },
            .{ .field = .{
                .name = try builder.escape("lane-id"),
                .type_expression = byte_type,
                .value = try builder.uint(0),
            } },
            .{ .declaration = .{
                .name = "prime",
                .declaration = .{
                    .type_expression = word_type,
                    .value = try builder.uintHex(@as(u64, 0xffffffff00000001)),
                },
                .visibility = .public,
            } },
            .{ .declaration = .{
                .name = "decimal_wide",
                .declaration = .{
                    .type_expression = wide_type,
                    .value = try builder.bigUintDecimal("123456789012345678901234567890"),
                },
                .visibility = .public,
            } },
            .{ .declaration = .{
                .name = "wide",
                .declaration = .{
                    .type_expression = wide_type,
                    .value = try builder.bigUintHex("100000000000000000000000000000001"),
                },
                .visibility = .public,
            } },
            .{ .declaration = .{
                .name = "min_signed",
                .declaration = .{
                    .type_expression = try builder.identRaw("i64"),
                    .value = try builder.int(std.math.minInt(i64)),
                },
                .visibility = .public,
            } },
            .{ .declaration = .{
                .name = "label",
                .declaration = .{
                    .type_expression = text_type,
                    .value = try builder.string("line1\nline2"),
                },
                .visibility = .public,
            } },
            .{ .declaration = .{
                .name = "separator",
                .declaration = .{
                    .type_expression = byte_type,
                    .value = try builder.char('\n'),
                },
                .visibility = .public,
            } },
        },
    });
    try printDeclaration(init, literals, "Literals", .public);

    // Release the previous arena and `NameScope` before building the next declaration.
    _ = builder.reset(.retain_capacity);

    const lane_word = try builder.identRaw("u64");
    const opt_word = try builder.expr(.optional_type, lane_word);
    // Reserve existing bindings so `freshName` deterministically skips `stage_0`.
    _ = try builder.reserveName("values");
    _ = try builder.reserveName("stage_0");

    const values = try builder.ident("values");
    const scratch = try builder.ident("scratch");
    const first_lane = try builder.index(values, try builder.uint(0));
    const escaped_capture = try builder.escapeCapture("var");

    const arena = builder.allocator();
    var statements: std.ArrayList(zast.Block.Statement) = .empty;
    try statements.append(
        arena,
        try builder.stmtDecl(.variable, "scratch", lane_word, zast.Builder.undefExpr()),
    );
    try statements.append(arena, try builder.stmt(.@"if", .{
        .condition = try builder.ident("seed"),
        .payload_capture = .{ .name = escaped_capture },
        .then_body = try builder.bodyBlock(&.{
            try builder.stmtAssign(
                scratch,
                try builder.unary(.bit_not, try builder.identRaw(escaped_capture)),
            ),
        }),
        .else_branch = .{ .body = try builder.bodyBlock(&.{
            try builder.stmtAssign(scratch, first_lane),
        }) },
    }));

    var running = scratch;
    for (1..3) |lane_index| {
        const step_name = try builder.freshName("stage");
        const lane_value = try builder.index(values, try builder.uint(lane_index));
        const combined = try builder.binary(.add_wrap, running, lane_value);
        try statements.append(
            arena,
            try builder.stmtDeclRaw(.constant, step_name, null, combined),
        );
        running = try builder.identRaw(step_name);
    }

    // Punctuated fresh names are escaped once; `stmtDeclRaw`/`identRaw` avoid double-escaping.
    const final_name = try builder.freshName("lane-mix");
    const final_sum = try builder.binary(.add_wrap, running, first_lane);
    try statements.append(
        arena,
        try builder.stmtDeclRaw(.constant, final_name, null, final_sum),
    );
    try statements.append(arena, try builder.stmtReturn(try builder.identRaw(final_name)));

    const input_array = try builder.expr(.array_type, .{
        .length = try builder.uint(3),
        .child_type = lane_word,
    });
    const input_type = try builder.expr(.pointer_type, .{
        .kind = .single,
        .child_type = input_array,
        .is_const = true,
    });
    const mix_lanes = try builder.func(&.{
        try builder.param("values", input_type, .{}),
        try builder.param("seed", opt_word, .{}),
    }, lane_word, statements.items, .{});

    try printDeclaration(init, mix_lanes, "mixLanes", .public);
}
