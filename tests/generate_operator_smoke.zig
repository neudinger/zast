//! Host generator emitting `operator_smoke.zig` to verify compiled operator semantics.
//!
//! Invoked by `build.zig` to produce the `generated_operator_smoke` test module,
//! exercising precedence, associativity, unary grouping, bitwise mixing, comparison
//! chaining, and `%` remainder emission at runtime. Uses `AstContext.init`,
//! `emitChecked`, `finishOwned`, and `renderAlloc` with only `std` and `zast`.

const std = @import("std");
const zast = @import("zast");
const Expression = zast.Expression;
const FunctionDeclaration = zast.FunctionDeclaration;
const Parameter = FunctionDeclaration.Parameter;

fn params(comptime specs: []const [2][]const u8) [specs.len]Parameter {
    var result: [specs.len]Parameter = undefined;
    for (specs, &result) |spec, *slot| {
        slot.* = .{ .name = spec[0], .type_expression = .{ .identifier = spec[1] } };
    }
    return result;
}

fn binary(
    comptime operator: zast.BinaryOperator,
    comptime left_expr: *const Expression,
    comptime right_expr: *const Expression,
) *const Expression {
    const Holder = struct {
        const node: Expression = .{
            .binary = .{ .operator = operator, .left = left_expr, .right = right_expr },
        };
    };
    return &Holder.node;
}

fn unary(
    comptime operator: zast.UnaryOperator,
    comptime operand: *const Expression,
) *const Expression {
    const Holder = struct {
        const node: Expression = .{ .unary = .{ .operator = operator, .operand = operand } };
    };
    return &Holder.node;
}

const left: Expression = .{ .identifier = "left" };
const middle: Expression = .{ .identifier = "middle" };
const right: Expression = .{ .identifier = "right" };
const shift: Expression = .{ .identifier = "shift" };
const first: Expression = .{ .identifier = "first" };
const second: Expression = .{ .identifier = "second" };
const third: Expression = .{ .identifier = "third" };
const expected: Expression = .{ .identifier = "expected" };
const dividend: Expression = .{ .identifier = "dividend" };
const divisor: Expression = .{ .identifier = "divisor" };

const signed_triple = params(&.{ .{ "left", "i64" }, .{ "middle", "i64" }, .{ "right", "i64" } });
const shift_triple = params(&.{ .{ "left", "u64" }, .{ "middle", "u64" }, .{ "shift", "u6" } });
const bool_triple = params(&.{ .{ "first", "bool" }, .{ "second", "bool" }, .{ "third", "bool" } });
const unsigned_pair = params(&.{ .{ "left", "u32" }, .{ "right", "u32" } });
const unsigned_triple = params(&.{ .{ "left", "u32" }, .{ "middle", "u32" }, .{ "right", "u32" } });
const cmp_triple = params(&.{ .{ "left", "u32" }, .{ "middle", "u32" }, .{ "expected", "bool" } });
const remainder_pair = params(&.{ .{ "dividend", "u64" }, .{ "divisor", "u64" } });

const and_or_expr = binary(.bool_and, &first, binary(.bool_or, &second, &third));
const wrap_neg_expr = unary(.negation_wrap, binary(.add_wrap, &left, &right));
const bit_mix_expr = binary(.bit_or, binary(.bit_and, &left, &middle), unary(.bit_not, &right));
const eq_chain_expr = binary(.equal_equal, binary(.equal_equal, &left, &middle), &expected);

const SmokeEntry = struct { []const u8, []const Parameter, []const u8, *const Expression };

const smoke_functions = [_]SmokeEntry{
    .{ "subRight", &signed_triple, "i64", binary(.sub, &left, binary(.sub, &middle, &right)) },
    .{ "subLeft", &signed_triple, "i64", binary(.sub, binary(.sub, &left, &middle), &right) },
    .{ "mulGroupedAdd", &signed_triple, "i64", binary(.mul, &left, binary(.add, &middle, &right)) },
    .{ "mulThenAdd", &signed_triple, "i64", binary(.add, binary(.mul, &left, &middle), &right) },
    .{ "addShifted", &shift_triple, "u64", binary(.add, &left, binary(.shl, &middle, &shift)) },
    .{ "shiftedSum", &shift_triple, "u64", binary(.shl, binary(.add, &left, &middle), &shift) },
    .{ "andOrGuard", &bool_triple, "bool", and_or_expr },
    .{ "wrapNegatedSum", &unsigned_pair, "u32", wrap_neg_expr },
    .{ "bitwiseMix", &unsigned_triple, "u32", bit_mix_expr },
    .{ "nestedEqual", &cmp_triple, "bool", eq_chain_expr },
    .{ "remainderOp", &remainder_pair, "u64", binary(.mod, &dividend, &divisor) },
};

/// Emit the compiled operator smoke module to stdout for `build.zig` capture.
pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    var context = try zast.AstContext.init(allocator);
    defer context.deinit(allocator);

    for (smoke_functions) |entry| {
        const statements = [_]zast.Block.Statement{.{ .return_value = entry[3].* }};
        const function_decl: FunctionDeclaration = .{
            .parameters = entry[1],
            .return_type = .{ .identifier = entry[2] },
            .body = .{ .statements = &statements },
        };
        try context.emitChecked(allocator, function_decl, entry[0], .public);
    }

    var owned = try context.finishOwned(allocator);
    defer owned.deinit(allocator);
    const rendered = try owned.renderAlloc(allocator);
    defer allocator.free(rendered);
    try std.Io.File.stdout().writeStreamingAll(init.io, rendered);
}
