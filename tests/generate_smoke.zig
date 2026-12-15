//! Shared host generator emitting `test_smoke.zig` for compiled runtime tests.
//!
//! Invoked by `build.zig` to produce the `generated_smoke` test module, verifying
//! compiled operator precedence/associativity as well as array indexing, slicing,
//! dereference, optional unwrap, call chaining, and lvalue writes at runtime.

const std = @import("std");
const zast = @import("zast");
const Block = zast.Block;
const Expression = zast.Expression;
const FunctionDeclaration = zast.FunctionDeclaration;
const Parameter = FunctionDeclaration.Parameter;

fn ref(comptime expr: Expression) *const Expression {
    const Holder = struct {
        const node = expr;
    };
    return &Holder.node;
}

fn ident(comptime name: []const u8) *const Expression {
    return ref(.{ .identifier = name });
}

fn asType(comptime spec: anytype) Expression {
    return if (@TypeOf(spec) == Expression) spec else .{ .identifier = spec };
}

fn bin(
    comptime operator: zast.BinaryOperator,
    comptime left: *const Expression,
    comptime right: *const Expression,
) *const Expression {
    return ref(.{ .binary = .{ .operator = operator, .left = left, .right = right } });
}

fn unr(
    comptime operator: zast.UnaryOperator,
    comptime operand: *const Expression,
) *const Expression {
    return ref(.{ .unary = .{ .operator = operator, .operand = operand } });
}

fn idx(comptime base: *const Expression, comptime index: *const Expression) *const Expression {
    return ref(.{ .array_access = .{ .base = base, .index = index } });
}

fn slc(
    comptime base: *const Expression,
    comptime start: *const Expression,
    comptime end: ?*const Expression,
    comptime sentinel: ?*const Expression,
) *const Expression {
    return ref(.{ .slice = .{ .base = base, .start = start, .end = end, .sentinel = sentinel } });
}

fn params(comptime specs: anytype) []const Parameter {
    const Holder = struct {
        const items = items_blk: {
            var result: [specs.len]Parameter = undefined;
            for (specs, 0..) |spec, pos| {
                result[pos] = .{ .name = spec[0], .type_expression = asType(spec[1]) };
            }
            break :items_blk result;
        };
    };
    return &Holder.items;
}

fn makeFn(
    comptime func_params: anytype,
    comptime return_type: anytype,
    comptime statement: Block.Statement,
) FunctionDeclaration {
    const Holder = struct {
        const statements = [_]Block.Statement{statement};
    };
    return .{
        .parameters = if (@TypeOf(func_params) == []const Parameter)
            func_params
        else
            params(func_params),
        .return_type = asType(return_type),
        .body = .{ .statements = &Holder.statements },
    };
}

fn retFn(
    comptime func_params: anytype,
    comptime return_type: anytype,
    comptime value: *const Expression,
) FunctionDeclaration {
    return makeFn(func_params, return_type, .{ .return_value = value.* });
}

fn setFn(
    comptime func_params: anytype,
    comptime target: *const Expression,
    comptime value: *const Expression,
) FunctionDeclaration {
    const stmt: Block.Statement = .{ .assignment = .{ .target = target.*, .value = value.* } };
    return makeFn(func_params, "void", stmt);
}

const lhs = ident("left");
const mid = ident("middle");
const rhs = ident("right");
const vals = ident("values");
const txt = ident("text");
const off = ident("offset");
const beg = ident("start");
const end_id = ident("end");
const opt = ident("maybe");
const zero = ref(.{ .integer_literal = "0" });
const one = ref(.{ .integer_literal = "1" });
const two = ref(.{ .integer_literal = "2" });

const const_u64s: Expression = .{ .slice_type = .{ .child_type = ident("u64"), .is_const = true } };
const mut_u64s: Expression = .{ .slice_type = .{ .child_type = ident("u64") } };
const trace_ty: Expression = .{
    .slice_type = .{ .child_type = ref(.{
        .array_type = .{ .length = two, .child_type = ident("u64") },
    }) },
};
const sent_u8s: Expression = .{
    .slice_type = .{ .child_type = ident("u8"), .sentinel = zero, .is_const = true },
};
const ptr_u64: Expression = .{ .pointer_type = .{ .child_type = ident("u64") } };
const opt_u64: Expression = .{ .optional_type = ident("u64") };
const opt_ptr_u64: Expression = .{ .optional_type = ref(ptr_u64) };

const signed_triple = params(.{ .{ "left", "i64" }, .{ "middle", "i64" }, .{ "right", "i64" } });
const shift_triple = params(.{ .{ "left", "u64" }, .{ "middle", "u64" }, .{ "right", "u6" } });
const bool_triple = params(.{ .{ "left", "bool" }, .{ "middle", "bool" }, .{ "right", "bool" } });
const vals_off = params(.{ .{ "values", const_u64s }, .{ "offset", "usize" } });
const vals_beg = params(.{ .{ "values", const_u64s }, .{ "start", "usize" } });
const vals_rng = params(.{ .{ "values", const_u64s }, .{ "start", "usize" }, .{ "end", "usize" } });
const txt_beg = params(.{ .{ "text", sent_u8s }, .{ "start", "usize" } });
const txt_rng = params(.{ .{ "text", sent_u8s }, .{ "start", "usize" }, .{ "end", "usize" } });

const call_open = ref(.{
    .call = .{ .callee = ident("sliceOpen"), .arguments = &.{ vals.*, one.* } },
});
const eq_chain_body = bin(.equal_equal, bin(.equal_equal, lhs, mid), rhs);
const bit_mix_body = bin(.bit_or, bin(.bit_and, lhs, mid), unr(.bit_not, rhs));
const unwrap_opt = ref(.{ .unwrap_optional = opt });

const smoke_functions = [_]struct { []const u8, FunctionDeclaration }{
    // Operator precedence, associativity, bitwise mixing, comparison chaining, and `%`.
    .{ "subRight", retFn(signed_triple, "i64", bin(.sub, lhs, bin(.sub, mid, rhs))) },
    .{ "subLeft", retFn(signed_triple, "i64", bin(.sub, bin(.sub, lhs, mid), rhs)) },
    .{ "mulGroupedAdd", retFn(signed_triple, "i64", bin(.mul, lhs, bin(.add, mid, rhs))) },
    .{ "mulThenAdd", retFn(signed_triple, "i64", bin(.add, bin(.mul, lhs, mid), rhs)) },
    .{ "addShifted", retFn(shift_triple, "u64", bin(.add, lhs, bin(.shl, mid, rhs))) },
    .{ "shiftedSum", retFn(shift_triple, "u64", bin(.shl, bin(.add, lhs, mid), rhs)) },
    .{ "andOrGuard", retFn(bool_triple, "bool", bin(.bool_and, lhs, bin(.bool_or, mid, rhs))) },
    .{ "wrapNegatedSum", retFn(
        .{ .{ "left", "u32" }, .{ "right", "u32" } },
        "u32",
        unr(.negation_wrap, bin(.add_wrap, lhs, rhs)),
    ) },
    .{ "bitwiseMix", retFn(
        .{ .{ "left", "u32" }, .{ "middle", "u32" }, .{ "right", "u32" } },
        "u32",
        bit_mix_body,
    ) },
    .{ "nestedEqual", retFn(
        .{ .{ "left", "u32" }, .{ "middle", "u32" }, .{ "right", "bool" } },
        "bool",
        eq_chain_body,
    ) },
    .{ "remainderOp", retFn(
        .{ .{ "left", "u64" }, .{ "right", "u64" } },
        "u64",
        bin(.mod, lhs, rhs),
    ) },

    // Indexing, slicing, dereference, optional unwrap, call chaining, and lvalue writes.
    .{ "readIndexed", retFn(vals_off, "u64", idx(vals, bin(.add, off, one))) },
    .{ "writeIndexed", setFn(
        .{ .{ "values", mut_u64s }, .{ "offset", "usize" }, .{ "value", "u64" } },
        idx(vals, off),
        ident("value"),
    ) },
    .{ "copyNested", setFn(
        .{ .{ "trace", trace_ty }, .{ "row", "usize" }, .{ "col", "usize" }, .{ "out", mut_u64s } },
        idx(ident("out"), zero),
        idx(idx(ident("trace"), ident("row")), ident("col")),
    ) },
    .{ "sliceClosed", retFn(vals_rng, const_u64s, slc(vals, beg, end_id, null)) },
    .{ "sliceOpen", retFn(vals_beg, const_u64s, slc(vals, beg, null, null)) },
    .{ "sliceSentinelClosed", retFn(txt_rng, sent_u8s, slc(txt, beg, end_id, zero)) },
    .{ "sliceSentinelOpen", retFn(txt_beg, sent_u8s, slc(txt, beg, null, zero)) },
    .{ "swapDeref", .{
        .parameters = params(.{ .{ "target", ptr_u64 }, .{ "next", "u64" } }),
        .return_type = asType("u64"),
        .body = .{ .statements = &[_]Block.Statement{
            .{ .declaration = .{
                .name = "prev",
                .declaration = .{ .value = .{ .deref = ident("target") } },
            } },
            .{ .assignment = .{
                .target = .{ .deref = ident("target") },
                .value = ident("next").*,
            } },
            .{ .return_value = ident("prev").* },
        } },
    } },
    .{ "unwrapValue", retFn(.{.{ "maybe", opt_u64 }}, "u64", unwrap_opt) },
    .{ "writeOptionalPtr", setFn(
        .{ .{ "maybe", opt_ptr_u64 }, .{ "value", "u64" } },
        ref(.{ .deref = unwrap_opt }),
        ident("value"),
    ) },
    .{ "callThenIndex", retFn(vals_off, "u64", idx(call_open, off)) },
};

/// Emit the unified compiled smoke module to stdout for `build.zig` capture.
pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    var context = try zast.AstContext.init(allocator);
    defer context.deinit(allocator);
    for (smoke_functions) |entry| try context.emitChecked(allocator, entry[1], entry[0], .public);

    var owned = try context.finishOwned(allocator);
    defer owned.deinit(allocator);
    const rendered = try owned.renderAlloc(allocator);
    defer allocator.free(rendered);
    try std.Io.File.stdout().writeStreamingAll(init.io, rendered);
}
