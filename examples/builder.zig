//! Run with `zig build run-builder`.
//! `Builder` owns generated descriptors in an arena, escapes keywords and
//! punctuation, formats wide typed literals, and produces deterministic fresh
//! names via `NameScope`.
//!
//! Expected output:
//! ```zig
//! pub const Literals = struct {
//!     @"const": bool = true,
//!     @"lane-id": u8 = 0,
//!     pub const prime: u64 = 0xffffffff00000001;
//!     pub const wide: u256 = 0x100000000000000000000000000000001;
//!     pub const min_signed: i64 = -9223372036854775808;
//!     pub const label: []const u8 = "line1\nline2";
//!     pub const separator: u8 = '\n';
//! };
//! pub fn mixLanes(values: *const [3]u64) u64 {
//!     const stage_1 = values[0] +% values[1];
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
    const text_type = try builder.sliceType(byte_type, .{ .is_const = true });

    const literals = try builder.structDecl(&.{
        try builder.memberField("const", try builder.identRaw("bool"), zast.Builder.boolean(true)),
        try builder.memberField("lane-id", byte_type, try builder.uint(0)),
        try builder.memberDecl(
            .constant,
            "prime",
            word_type,
            try builder.uintHex(@as(u64, 0xffffffff00000001)),
            .public,
        ),
        try builder.memberDecl(
            .constant,
            "wide",
            try builder.identRaw("u256"),
            try builder.bigUintHex("100000000000000000000000000000001"),
            .public,
        ),
        try builder.memberDecl(
            .constant,
            "min_signed",
            try builder.identRaw("i64"),
            try builder.int(std.math.minInt(i64)),
            .public,
        ),
        try builder.memberDecl(
            .constant,
            "label",
            text_type,
            try builder.string("line1\nline2"),
            .public,
        ),
        try builder.memberDecl(.constant, "separator", byte_type, try builder.char('\n'), .public),
    }, .automatic);

    // Reserve existing bindings so `freshName` deterministically skips `stage_0`.
    _ = try builder.reserveName("values");
    _ = try builder.reserveName("stage_0");

    const values = try builder.ident("values");
    const first_lane = try builder.index(values, try builder.uint(0));
    var running = first_lane;

    var statements: std.ArrayList(zast.Block.Statement) = .empty;
    defer statements.deinit(allocator);

    for (1..3) |lane_index| {
        const step_name = try builder.freshName("stage");
        const lane_value = try builder.index(values, try builder.uint(lane_index));
        const combined = try builder.binary(.add_wrap, running, lane_value);
        try statements.append(
            allocator,
            try builder.stmtDeclRaw(.constant, step_name, null, combined),
        );
        running = try builder.identRaw(step_name);
    }

    // Punctuated fresh names are escaped once; `stmtDeclRaw`/`identRaw` avoid double-escaping.
    const final_name = try builder.freshName("lane-mix");
    const final_sum = try builder.binary(.add_wrap, running, first_lane);
    try statements.append(
        allocator,
        try builder.stmtDeclRaw(.constant, final_name, null, final_sum),
    );
    try statements.append(allocator, try builder.stmtReturn(try builder.identRaw(final_name)));

    const input_array = try builder.arrayType(try builder.uint(3), word_type, null);
    const input_type = try builder.ptrType(input_array, .{ .is_const = true });
    const mix_lanes = try builder.func(&.{
        try builder.param("values", input_type, .{}),
    }, word_type, statements.items);

    try printDeclaration(init, literals, "Literals", .public);
    try printDeclaration(init, mix_lanes, "mixLanes", .public);
}
