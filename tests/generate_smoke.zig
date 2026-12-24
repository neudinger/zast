//! Shared host generator emitting `test_smoke.zig` for compiled runtime tests.
//!
//! Invoked by `build.zig` to produce the `generated_smoke` test module, verifying
//! compiled operator precedence/associativity, array indexing, slicing,
//! dereference, optional unwrap, call chaining, lvalue writes, control flow
//! (`if`/`else`, value `if`, `for`, `inline for`, `while`, `break`, `continue`),
//! and generic `anytype` function signatures.

const std = @import("std");
const zast = @import("zast");
const Block = zast.Block;
const ControlFlow = zast.ControlFlow;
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
                result[pos] = .{ .name = spec[0], .type_spec = .{ .explicit = asType(spec[1]) } };
            }
            break :items_blk result;
        };
    };
    return &Holder.items;
}

fn fnBody(
    comptime func_params: anytype,
    comptime return_type: anytype,
    comptime statements: []const Block.Statement,
) FunctionDeclaration {
    return .{
        .parameters = if (@TypeOf(func_params) == []const Parameter)
            func_params
        else
            params(func_params),
        .return_type = asType(return_type),
        .body = .{ .statements = statements },
    };
}

fn makeFn(
    comptime func_params: anytype,
    comptime return_type: anytype,
    comptime statement: Block.Statement,
) FunctionDeclaration {
    return fnBody(func_params, return_type, &.{statement});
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
    return makeFn(func_params, "void", assignStmt(target, value));
}

fn declStmt(
    comptime name: []const u8,
    comptime mutable: bool,
    comptime type_spec: anytype,
    comptime value: *const Expression,
) Block.Statement {
    return .{ .declaration = .{
        .name = name,
        .declaration = .{
            .kind = if (mutable) .variable else .constant,
            .type_expression = if (@TypeOf(type_spec) == @TypeOf(null)) null else asType(type_spec),
            .value = value.*,
        },
    } };
}

fn assignStmt(
    comptime target: *const Expression,
    comptime value: *const Expression,
) Block.Statement {
    return .{ .assignment = .{ .target = target.*, .value = value.* } };
}

fn blkBody(comptime statements: []const Block.Statement) ControlFlow.Body {
    return .{ .block = .{ .statements = statements } };
}

fn stmtBody(comptime statement: Block.Statement) ControlFlow.Body {
    const Holder = struct {
        const item = statement;
    };
    return .{ .statement = &Holder.item };
}

fn ifExpr(
    comptime cond: *const Expression,
    comptime then_expr: *const Expression,
    comptime else_expr: *const Expression,
) *const Expression {
    return ref(.{ .@"if" = &.{
        .condition = cond,
        .then_expression = then_expr,
        .else_expression = else_expr,
    } });
}

fn builtinCall(comptime name: []const u8, comptime args: []const Expression) *const Expression {
    return ref(.{ .builtin_call = .{ .name = name, .arguments = args } });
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
const idx_id = ident("index");
const sum_id = ident("total");
const out_id = ident("out");
const zero = ref(.{ .integer_literal = "0" });
const one = ref(.{ .integer_literal = "1" });
const two = ref(.{ .integer_literal = "2" });
const four = ref(.{ .integer_literal = "4" });

const const_u64s: Expression = .{
    .pointer_type = .{ .kind = .{ .slice = null }, .child_type = ident("u64"), .is_const = true },
};
const mut_u64s: Expression = .{
    .pointer_type = .{ .kind = .{ .slice = null }, .child_type = ident("u64") },
};
const arr_four_u64: Expression = .{ .array_type = .{ .length = four, .child_type = ident("u64") } };
const ptr_arr_four: Expression = .{ .pointer_type = .{ .child_type = ref(arr_four_u64) } };
const trace_ty: Expression = .{
    .pointer_type = .{
        .kind = .{ .slice = null },
        .child_type = ref(.{
            .array_type = .{ .length = two, .child_type = ident("u64") },
        }),
    },
};
const sent_u8s: Expression = .{
    .pointer_type = .{ .kind = .{ .slice = zero }, .child_type = ident("u8"), .is_const = true },
};
const ptr_u64: Expression = .{ .pointer_type = .{ .child_type = ident("u64") } };
const opt_u64: Expression = .{ .optional_type = ident("u64") };
const opt_ptr_u64: Expression = .{ .optional_type = ref(ptr_u64) };
const smoke_err_set: Expression = .{ .error_set_type = &.{"Empty"} };
const err_u64: Expression = .{ .error_union_type = .{
    .error_set = ref(smoke_err_set),
    .payload_type = ident("u64"),
} };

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

const value_if_expr = ifExpr(ident("flag"), lhs, rhs);
const else_if_value = ifExpr(
    bin(.less_than, ident("value"), zero),
    one,
    ifExpr(bin(.equal_equal, ident("value"), zero), two, ref(.{ .integer_literal = "3" })),
);
const values_len = ref(.{ .field_access = .{ .base = vals, .name = "len" } });
const item_id = ident("item");
const item_deref = ref(.{ .deref = item_id });
const cur_elem = idx(vals, idx_id);
const index_step: ControlFlow.ContinueExpression = .{
    .assignment = .{ .target = idx_id.*, .value = bin(.add, idx_id, one).* },
};
const index_lt_len = bin(.less_than, idx_id, values_len);
const index_as_u64 = builtinCall("@as", &.{
    ident("u64").*,
    builtinCall("@intCast", &.{idx_id.*}).*,
});
const err_name_len = builtinCall("@as", &.{
    ident("u64").*,
    .{ .field_access = .{
        .base = builtinCall("@errorName", &.{ident("err").*}),
        .name = "len",
    } },
});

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

    // Control flow: value if, if/else if, captures, for, inline for, while, break, continue.
    .{ "selectPlusOne", retFn(
        .{ .{ "flag", "bool" }, .{ "left", "u64" }, .{ "right", "u64" } },
        "u64",
        bin(.add, value_if_expr, one),
    ) },
    .{ "classifyValue", retFn(.{.{ "value", "i64" }}, "u8", else_if_value) },
    .{ "classifyBranch", fnBody(.{.{ "value", "i64" }}, "u8", &.{
        .{ .@"if" = .{
            .condition = bin(.less_than, ident("value"), zero),
            .then_body = stmtBody(.{ .return_value = one.* }),
            .else_branch = .{ .body = stmtBody(.{ .@"if" = .{
                .condition = bin(.equal_equal, ident("value"), zero),
                .then_body = blkBody(&.{.{ .return_value = two.* }}),
                .else_branch = .{
                    .body = blkBody(&.{.{ .return_value = .{ .integer_literal = "3" } }}),
                },
            } }) },
        } },
    }) },
    .{ "optionalFallback", fnBody(
        .{ .{ "maybe", opt_u64 }, .{ "fallback", "u64" } },
        "u64",
        &.{.{ .@"if" = .{
            .condition = opt,
            .payload_capture = .{ .name = "found" },
            .then_body = stmtBody(.{ .return_value = ident("found").* }),
            .else_branch = .{ .body = stmtBody(.{ .return_value = ident("fallback").* }) },
        } }},
    ) },
    .{ "errorFallback", fnBody(
        .{ .{ "result", err_u64 }, .{ "fallback", "u64" } },
        "u64",
        &.{.{ .@"if" = .{
            .condition = ident("result"),
            .payload_capture = .{ .name = "found" },
            .then_body = blkBody(&.{.{ .return_value = ident("found").* }}),
            .else_branch = .{
                .capture = "err",
                .body = blkBody(&.{
                    .{ .return_value = bin(.add, ident("fallback"), err_name_len).* },
                }),
            },
        } }},
    ) },
    .{ "scaleInPlace", fnBody(.{.{ "values", mut_u64s }}, "void", &.{
        .{ .@"for" = .{
            .inputs = &.{
                .{ .expression = vals.* },
                .{ .range = .{ .start = zero.*, .end = null } },
            },
            .captures = &.{ .{ .name = "item", .by_pointer = true }, .{ .name = "index" } },
            .body = blkBody(&.{assignStmt(item_deref, bin(.add, item_deref, index_as_u64))}),
        } },
    }) },
    .{ "unrolledSquares", fnBody(.{.{ "out", ptr_arr_four }}, "void", &.{
        .{ .@"for" = .{
            .is_inline = true,
            .inputs = &.{.{ .range = .{ .start = zero.*, .end = four.* } }},
            .captures = &.{.{ .name = "index" }},
            .body = blkBody(&.{
                assignStmt(idx(out_id, idx_id), bin(.mul, index_as_u64, index_as_u64)),
            }),
        } },
    }) },
    .{ "sumEvenUntilZero", fnBody(.{.{ "values", const_u64s }}, "u64", &.{
        declStmt("total", true, "u64", zero),
        declStmt("index", true, "usize", zero),
        .{ .@"while" = .{
            .condition = index_lt_len,
            .continue_expression = &index_step,
            .body = blkBody(&.{
                declStmt("elem", false, null, cur_elem),
                .{ .@"if" = .{
                    .condition = bin(.equal_equal, ident("elem"), zero),
                    .then_body = stmtBody(.{ .@"break" = .{} }),
                } },
                .{ .@"if" = .{
                    .condition = bin(.bang_equal, bin(.mod, ident("elem"), two), zero),
                    .then_body = stmtBody(.{ .@"continue" = .{} }),
                } },
                assignStmt(sum_id, bin(.add, sum_id, ident("elem"))),
            }),
        } },
        .{ .return_value = sum_id.* },
    }) },
    .{ "findFirstZero", fnBody(.{.{ "values", const_u64s }}, "usize", &.{
        declStmt("index", true, "usize", zero),
        .{ .@"while" = .{
            .condition = index_lt_len,
            .continue_expression = &index_step,
            .body = blkBody(&.{.{ .@"if" = .{
                .condition = bin(.equal_equal, cur_elem, zero),
                .then_body = stmtBody(.{ .@"break" = .{} }),
            } }}),
            .else_branch = .{ .body = blkBody(&.{.{ .return_value = values_len.* }}) },
        } },
        .{ .return_value = idx_id.* },
    }) },
    .{ "writeSelected", setFn(
        .{
            .{ "flag", "bool" },
            .{ "left", ptr_u64 },
            .{ "right", ptr_u64 },
            .{ "value", "u64" },
        },
        ifExpr(ident("flag"), ref(.{ .deref = lhs }), ref(.{ .deref = rhs })),
        ifExpr(ident("flag"), bin(.add, ident("value"), one), bin(.add, ident("value"), two)),
    ) },

    // Generic function signatures: comptime + anytype, multiple anytype, mixed typed/anytype.
    .{ "genericCast", retFn(
        @as([]const Parameter, &.{
            .{
                .name = "Target",
                .qualifier = .@"comptime",
                .type_spec = .{ .explicit = .{ .identifier = "type" } },
            },
            .{ .name = "value", .type_spec = .@"anytype" },
        }),
        "Target",
        builtinCall("@as", &.{ ident("Target").*, ident("value").* }),
    ) },
    .{ "comptimeAnyAdd", retFn(
        @as([]const Parameter, &.{
            .{ .name = "offset", .qualifier = .@"comptime", .type_spec = .@"anytype" },
            .{ .name = "value", .type_spec = .@"anytype" },
        }),
        "u64",
        bin(
            .add,
            builtinCall("@as", &.{ ident("u64").*, ident("offset").* }),
            builtinCall("@as", &.{ ident("u64").*, ident("value").* }),
        ),
    ) },
    .{ "fillFromReader", fnBody(
        @as([]const Parameter, &.{
            .{
                .name = "Elem",
                .qualifier = .@"comptime",
                .type_spec = .{ .explicit = .{ .identifier = "type" } },
            },
            .{ .name = "reader", .type_spec = .@"anytype" },
            .{
                .name = "out",
                .type_spec = .{
                    .explicit = .{
                        .pointer_type = .{ .kind = .{ .slice = null }, .child_type = ident("Elem") },
                    },
                },
            },
            .{ .name = "extra", .type_spec = .@"anytype" },
        }),
        "void",
        &.{.{ .@"for" = .{
            .inputs = &.{
                .{ .expression = out_id.* },
                .{ .range = .{ .start = zero.*, .end = null } },
            },
            .captures = &.{ .{ .name = "item", .by_pointer = true }, .{ .name = "index" } },
            .body = blkBody(&.{assignStmt(
                item_deref,
                bin(
                    .add,
                    ref(.{ .call = .{
                        .callee = ref(.{ .field_access = .{
                            .base = ident("reader"),
                            .name = "at",
                        } }),
                        .arguments = &.{idx_id.*},
                    } }),
                    ident("extra"),
                ),
            )}),
        } }},
    ) },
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
