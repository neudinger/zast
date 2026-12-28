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
//!     pub const ratio: f64 = 1.5;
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
const support = @import("support.zig");
const ast = support.ast;
const Expr = zast.Expression;
const Param = zast.FunctionDeclaration.Parameter;
const Stmt = zast.Block.Statement;
const Member = zast.Container.Member;
const Ident = zast.Identifier;
const Lit = zast.Literal;

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const desc = arena.allocator();

    // 1. Escape external identifiers and captures; decode and validate spellings directly.
    const escaped_const = try Ident.escape(desc, "const", .{});
    const escaped_lane = try Ident.escape(desc, "lane-id", .{});
    const cap_flags: std.zig.FormatId.Flags = .{ .allow_underscore = true };
    const discard_param = try Ident.escape(desc, "_", cap_flags);
    const escaped_error = try Ident.escape(desc, "error", cap_flags);
    const decoded_lane = try Ident.decode(desc, escaped_lane);

    try Ident.validateRaw("slot_0");
    try Ident.validate(.identifier, escaped_const);
    const kw_rejected = Ident.validate(.identifier, "const") == error.InvalidIdentifier;
    const builtin_ok = !std.meta.isError(Ident.validate(.builtin, "@sizeOf"));

    // 2. Normalize reserved names in `NameScope` so quoted and bare spellings cannot collide.
    var scope: Ident.NameScope = .empty;
    defer scope.deinit(allocator);
    _ = try scope.reserve(allocator, "scratch");
    _ = try scope.reserveRaw(allocator, "@\"slot_0\"");
    const has_slot_zero = scope.contains("slot_0");
    const fresh_slot = try scope.fresh(allocator, "slot");

    // 3. Validate raw literal spellings directly before constructing typed literals.
    try Lit.validate(.number, "1.5");
    const float_int_rejected = Lit.validate(.integer, "1.5") == error.InvalidLiteral;
    try Lit.validate(.string, "\"tab\\tline\"");
    try Lit.validate(.char, "'\\n'");

    try support.printFmt(
        init,
        "// decoded: {s} | contains(\"slot_0\"): {} | fresh(\"slot\"): {s}\n" ++
            "// validate: keyword_rejected={} builtin_ok={} float_int_rejected={}\n",
        .{ decoded_lane, has_slot_zero, fresh_slot, kw_rejected, builtin_ok, float_int_rejected },
    );

    // 4. Construct borrowed descriptors directly from `zast.Literal` and escaped names.
    const u8_ty = Expr.ident("u8");
    const u128_max = "340282366920938463463374607431768211455";
    const big_dec = try Lit.bigUint(desc, .decimal, u128_max);
    const min_i128 = try Lit.int(desc, std.math.minInt(i128));
    const hex_tag = try Lit.bigUint(desc, .hex, "feed_face_cafe_beef");
    const decls = [_]zast.Declaration{
        .{ .type_expression = Expr.ident("u128"), .value = big_dec },
        .{ .type_expression = Expr.ident("i128"), .value = min_i128 },
        .{ .type_expression = Expr.ident("u64"), .value = hex_tag },
        .{ .type_expression = Expr.ident("u16"), .value = try Lit.uint(desc, .hex, @as(u16, 42)) },
        .{ .type_expression = u8_ty, .value = try Lit.uint(desc, .decimal, @as(u8, 4)) },
        .{ .type_expression = Expr.ident("f64"), .value = try Lit.float(desc, @as(f64, 1.5)) },
        .{ .type_expression = Expr.typeOf([]const u8), .value = try Lit.string(desc, "tab\tline") },
        .{ .type_expression = u8_ty, .value = try Lit.char(desc, '\n') },
    };
    const token_demo: zast.Container = .{ .kind = .{ .@"struct" = .{} }, .members = &.{
        ast.fieldMem(escaped_const, Expr.ident("bool"), Lit.boolean(true)),
        ast.fieldMem(escaped_lane, Expr.typeOf(?u8), Lit.null_value),
        Member.pubConst("decimal_max", &decls[0]),
        Member.pubConst("min_wide", &decls[1]),
        Member.pubConst("hex_tag", &decls[2]),
        Member.pubConst("small_hex", &decls[3]),
        Member.pubConst("count", &decls[4]),
        Member.pubConst("ratio", &decls[5]),
        Member.pubConst("message", &decls[6]),
        Member.pubConst("newline_byte", &decls[7]),
    } };

    const return_slot: Expr = .{ .identifier = fresh_slot };
    const inspect_slots: zast.FunctionDeclaration = .{
        .parameters = &.{ Param.typed(discard_param, u8_ty), Param.typed(escaped_error, u8_ty) },
        .return_type = u8_ty,
        .body = .{ .statements = &.{
            ast.localVar("scratch", u8_ty, Lit.undefined_value),
            Stmt.assign(Expr.ident("scratch"), .{ .identifier = escaped_error }),
            Stmt.let(fresh_slot, Expr.identPtr("scratch")),
            Stmt.ret(&return_slot),
        } },
    };

    try support.printDeclarations(init, .{
        .{ &token_demo, "TokenDemo", .public },
        .{ &inspect_slots, "inspectSlots", .public },
    });
}
