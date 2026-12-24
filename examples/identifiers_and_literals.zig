//! Run with `zig build run-identifiers-and-literals`.
//! Demonstrates standalone `Identifier`, `NameScope`, and `Literal` APIs directly
//! with borrowed descriptors and an arena allocator, without using `Builder`.
//!
//! Expected output:
//! ```zig
//! // decoded: lane-id | contains("slot_0"): true | fresh("slot"): slot_1
//! // validate: keyword_rejected=true builtin_ok=true float_int_rejected=true
//! pub const TokenDemo = struct {
//!     @"const": bool = true,
//!     @"lane-id": ?u8 = null,
//!     pub const decimal_max: u128 = 340282366920938463463374607431768211455;
//!     pub const min_wide: i128 = -170141183460469231731687303715884105728;
//!     pub const hex_tag: u64 = 0xfeed_face_cafe_beef;
//!     pub const small_hex: u16 = 0x2a;
//!     pub const count: u8 = 4;
//!     pub const message: []const u8 = "tab\tline";
//!     pub const newline_byte: u8 = '\n';
//! };
//! pub fn inspectSlots(_: u8, @"error": u8) u8 {
//!     var scratch: u8 = undefined;
//!     scratch = @"error";
//!     const slot_1 = scratch;
//!     return slot_1;
//! }
//! ```

const std = @import("std");
const zast = @import("zast");
const printDeclaration = @import("support.zig").printDeclaration;

fn pubConst(
    name: []const u8,
    type_expression: zast.Expression,
    value: zast.Expression,
) zast.Container.Member {
    return .{ .declaration = .{
        .name = name,
        .visibility = .public,
        .declaration = .{ .type_expression = type_expression, .value = value },
    } };
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const desc_alloc = arena.allocator();

    // 1. Escape external identifiers and captures; decode and validate spellings directly.
    const escaped_const = try zast.Identifier.escape(desc_alloc, "const");
    const escaped_lane = try zast.Identifier.escape(desc_alloc, "lane-id");
    const discard_param = try zast.Identifier.escapeCapture(desc_alloc, "_");
    const escaped_error = try zast.Identifier.escapeCapture(desc_alloc, "error");
    const decoded_lane = try zast.Identifier.decode(desc_alloc, escaped_lane);

    try zast.Identifier.validate(escaped_const);
    const keyword_check = zast.Identifier.validate("const");
    const keyword_rejected = if (keyword_check) false else |err| err == error.InvalidIdentifier;
    const builtin_ok = if (zast.Identifier.validateBuiltin("@sizeOf")) true else |_| false;

    // 2. Normalize reserved names in `NameScope` so quoted and bare spellings cannot collide.
    var scope: zast.NameScope = .empty;
    defer scope.deinit(allocator);
    _ = try scope.reserve(allocator, "scratch");
    _ = try scope.reserveRaw(allocator, "@\"slot_0\"");
    const has_slot_zero = scope.contains("slot_0");
    const fresh_slot = try scope.fresh(allocator, "slot");

    // 3. Validate raw literal spellings directly before constructing typed literals.
    try zast.Literal.validateNumberLiteral("1.5");
    const float_int_check = zast.Literal.validateIntegerLiteral("1.5");
    const float_int_rejected = if (float_int_check) false else |err| err == error.InvalidLiteral;
    try zast.Literal.validateStringLiteral("\"tab\\tline\"");
    try zast.Literal.validateCharLiteral("'\\n'");

    const summary = try std.fmt.allocPrint(
        allocator,
        "// decoded: {s} | contains(\"slot_0\"): {} | fresh(\"slot\"): {s}\n" ++
            "// validate: keyword_rejected={} builtin_ok={} float_int_rejected={}\n",
        .{
            decoded_lane,
            has_slot_zero,
            fresh_slot,
            keyword_rejected,
            builtin_ok,
            float_int_rejected,
        },
    );
    defer allocator.free(summary);
    try std.Io.File.stdout().writeStreamingAll(init.io, summary);

    // 4. Construct borrowed descriptors directly from `zast.Literal` and escaped names.
    const byte_type: zast.Expression = .{ .identifier = "u8" };
    const text_type: zast.Expression = .{ .pointer_type = .{
        .kind = .{ .slice = null },
        .child_type = &byte_type,
        .is_const = true,
    } };
    const token_demo: zast.Container = .{ .kind = .{ .@"struct" = .{} }, .members = &.{
        .{ .field = .{
            .name = escaped_const,
            .type_expression = .{ .identifier = "bool" },
            .value = zast.Literal.boolean(true),
        } },
        .{ .field = .{
            .name = escaped_lane,
            .type_expression = .{ .optional_type = &byte_type },
            .value = zast.Literal.null_value,
        } },
        pubConst("decimal_max", .{ .identifier = "u128" }, try zast.Literal.bigUintDecimal(
            desc_alloc,
            "340282366920938463463374607431768211455",
        )),
        pubConst(
            "min_wide",
            .{ .identifier = "i128" },
            try zast.Literal.int(desc_alloc, std.math.minInt(i128)),
        ),
        pubConst(
            "hex_tag",
            .{ .identifier = "u64" },
            try zast.Literal.bigUintHex(desc_alloc, "feed_face_cafe_beef"),
        ),
        pubConst(
            "small_hex",
            .{ .identifier = "u16" },
            try zast.Literal.uintHex(desc_alloc, @as(u16, 42)),
        ),
        pubConst("count", byte_type, try zast.Literal.uint(desc_alloc, @as(u8, 4))),
        pubConst("message", text_type, try zast.Literal.string(desc_alloc, "tab\tline")),
        pubConst("newline_byte", byte_type, try zast.Literal.char(desc_alloc, '\n')),
    } };

    const inspect_slots: zast.FunctionDeclaration = .{
        .parameters = &.{
            .{ .name = discard_param, .type_spec = .{ .explicit = byte_type } },
            .{ .name = escaped_error, .type_spec = .{ .explicit = byte_type } },
        },
        .return_type = byte_type,
        .body = .{ .statements = &.{
            .{ .declaration = .{ .name = "scratch", .declaration = .{
                .kind = .variable,
                .type_expression = byte_type,
                .value = zast.Literal.undefined_value,
            } } },
            .{ .assignment = .{
                .target = .{ .identifier = "scratch" },
                .value = .{ .identifier = escaped_error },
            } },
            .{ .declaration = .{ .name = fresh_slot, .declaration = .{
                .value = .{ .identifier = "scratch" },
            } } },
            .{ .return_value = .{ .identifier = fresh_slot } },
        } },
    };

    try printDeclaration(init, &token_demo, "TokenDemo", .public);
    try printDeclaration(init, &inspect_slots, "inspectSlots", .public);
}
