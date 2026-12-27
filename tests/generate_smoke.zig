//! Shared host generator emitting `test_smoke.zig` for compiled runtime tests.
//!
//! Invoked by `build.zig` to produce the `generated_smoke` test module, verifying
//! compiled operator precedence/associativity, array indexing, slicing,
//! dereference, optional unwrap, call chaining, lvalue writes, control flow
//! (`if`/`else`, value `if`, `for`, `inline for`, `while`, `break`, `continue`),
//! and generic `anytype` function signatures.

const std = @import("std");
const zast = @import("zast");
const dsl = @import("dsl.zig");
const Block = zast.Block;
const ControlFlow = zast.ControlFlow;
const Expr = zast.Expression;
const FnDecl = zast.FunctionDeclaration;
const Param = FnDecl.Parameter;
const Stmt = Block.Statement;

const bin = dsl.bin;
const unr = dsl.unr;
const index = dsl.index;
const setStmt = dsl.setStmt;
const retStmt = dsl.retStmt;
const blockBody = dsl.blockBody;

fn asType(comptime spec: anytype) Expr {
    return if (@TypeOf(spec) == Expr) spec else Expr.ident(spec);
}

fn params(comptime specs: anytype) []const Param {
    return &struct {
        const items = items_blk: {
            var result: [specs.len]Param = undefined;
            for (specs, 0..) |spec, pos| result[pos] = dsl.param(spec[0], asType(spec[1]));
            break :items_blk result;
        };
    }.items;
}

fn fnBody(comptime sig: anytype, comptime ret: anytype, comptime stmts: []const Stmt) FnDecl {
    return .{
        .parameters = if (@TypeOf(sig) == []const Param) sig else params(sig),
        .return_type = asType(ret),
        .body = .{ .statements = stmts },
    };
}

fn retFn(comptime sig: anytype, comptime ret: anytype, comptime val: Expr) FnDecl {
    return fnBody(sig, ret, &.{retStmt(val)});
}

fn setFn(comptime sig: anytype, comptime target: Expr, comptime val: Expr) FnDecl {
    return fnBody(sig, "void", &.{setStmt(target, val)});
}

fn varDecl(comptime name: []const u8, comptime typ: []const u8, comptime val: Expr) Stmt {
    return comptime .{ .declaration = .{
        .name = name,
        .kind = .variable,
        .type_expression = dsl.ref(Expr.ident(typ)),
        .value = dsl.ref(val),
    } };
}

fn asU64(comptime val: Expr) Expr {
    return comptime dsl.builtinCall("@as", &.{ u64_ty, val });
}

const lhs = Expr.ident("left");
const mid = Expr.ident("middle");
const rhs = Expr.ident("right");
const vals = Expr.ident("values");
const txt = Expr.ident("text");
const off = Expr.ident("offset");
const beg = Expr.ident("start");
const end_id = Expr.ident("end");
const opt = Expr.ident("maybe");
const idx_id = Expr.ident("index");
const sum_id = Expr.ident("total");
const out_id = Expr.ident("out");
const val_id = Expr.ident("value");
const flag_id = Expr.ident("flag");
const elem_id = Expr.ident("elem");
const zero = dsl.zero;
const one = dsl.one;
const two = dsl.two;
const four = dsl.four;
const u64_ty = dsl.u64_ty;
const brk_body = dsl.stmtBody(dsl.breakStmt(null, null));
const cnt_body = dsl.stmtBody(dsl.contStmt(null, null));

const const_u64s = dsl.sliceType(u64_ty, true, null);
const mut_u64s = dsl.sliceType(u64_ty, false, null);
const ptr_arr_four = dsl.singlePtr(dsl.arrType(four, u64_ty, null), false);
const trace_ty = dsl.sliceType(dsl.arrType(two, u64_ty, null), false, null);
const sent_u8s = dsl.sliceType(dsl.u8_ty, true, zero);
const ptr_u64 = dsl.singlePtr(u64_ty, false);
const opt_u64 = dsl.optType(u64_ty);
const err_u64 = dsl.errUnion(.{ .error_set_type = &.{"Empty"} }, u64_ty);

const signed_triple = params(.{ .{ "left", "i64" }, .{ "middle", "i64" }, .{ "right", "i64" } });
const shift_triple = params(.{ .{ "left", "u64" }, .{ "middle", "u64" }, .{ "right", "u6" } });
const bool_triple = params(.{ .{ "left", "bool" }, .{ "middle", "bool" }, .{ "right", "bool" } });
const u64_pair = params(.{ .{ "left", "u64" }, .{ "right", "u64" } });
const vals_off = params(.{ .{ "values", const_u64s }, .{ "offset", "usize" } });
const vals_beg = params(.{ .{ "values", const_u64s }, .{ "start", "usize" } });
const vals_rng = params(.{ .{ "values", const_u64s }, .{ "start", "usize" }, .{ "end", "usize" } });
const txt_beg = params(.{ .{ "text", sent_u8s }, .{ "start", "usize" } });
const txt_rng = params(.{ .{ "text", sent_u8s }, .{ "start", "usize" }, .{ "end", "usize" } });

const values_len = dsl.field(vals, "len");
const item_deref = dsl.deref(Expr.ident("item"));
const cur_elem = index(vals, idx_id);
const index_step: ControlFlow.ContinueExpression = .{
    .assignment = .{ .target = idx_id, .value = bin(.add, idx_id, one) },
};
const index_lt_len = bin(.less_than, idx_id, values_len);
const index_as_u64 = asU64(dsl.builtinCall("@intCast", &.{idx_id}));
const err_name_len = asU64(dsl.field(dsl.builtinCall("@errorName", &.{Expr.ident("err")}), "len"));
const call_open = dsl.callExpr(Expr.ident("sliceOpen"), &.{ vals, one });
const read_item = dsl.callExpr(dsl.field(Expr.ident("reader"), "get"), &.{idx_id});

const smoke_functions = [_]struct { []const u8, FnDecl }{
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
        bin(.bit_or, bin(.bit_and, lhs, mid), unr(.bit_not, rhs)),
    ) },
    .{ "nestedEqual", retFn(
        .{ .{ "left", "u32" }, .{ "middle", "u32" }, .{ "right", "bool" } },
        "bool",
        bin(.equal_equal, bin(.equal_equal, lhs, mid), rhs),
    ) },
    .{ "remainderOp", retFn(u64_pair, "u64", bin(.mod, lhs, rhs)) },

    // Indexing, slicing, dereference, optional unwrap, call chaining, and lvalue writes.
    .{ "readIndexed", retFn(vals_off, "u64", index(vals, bin(.add, off, one))) },
    .{ "writeIndexed", setFn(
        .{ .{ "values", mut_u64s }, .{ "offset", "usize" }, .{ "value", "u64" } },
        index(vals, off),
        val_id,
    ) },
    .{ "copyNested", setFn(
        .{ .{ "trace", trace_ty }, .{ "row", "usize" }, .{ "col", "usize" }, .{ "out", mut_u64s } },
        index(out_id, zero),
        index(index(Expr.ident("trace"), Expr.ident("row")), Expr.ident("col")),
    ) },
    .{ "sliceClosed", retFn(vals_rng, const_u64s, dsl.slice(vals, beg, end_id, null)) },
    .{ "sliceOpen", retFn(vals_beg, const_u64s, dsl.slice(vals, beg, null, null)) },
    .{ "sliceSentinelClosed", retFn(txt_rng, sent_u8s, dsl.slice(txt, beg, end_id, zero)) },
    .{ "sliceSentinelOpen", retFn(txt_beg, sent_u8s, dsl.slice(txt, beg, null, zero)) },
    .{ "swapDeref", fnBody(.{ .{ "target", ptr_u64 }, .{ "next", "u64" } }, "u64", &.{
        dsl.constDecl("prev", null, dsl.deref(Expr.ident("target"))),
        setStmt(dsl.deref(Expr.ident("target")), Expr.ident("next")),
        retStmt(Expr.ident("prev")),
    }) },
    .{ "unwrapValue", retFn(.{.{ "maybe", opt_u64 }}, "u64", dsl.unwrap(opt)) },
    .{ "writeOptionalPtr", setFn(
        .{ .{ "maybe", dsl.optType(ptr_u64) }, .{ "value", "u64" } },
        dsl.deref(dsl.unwrap(opt)),
        val_id,
    ) },
    .{ "callThenIndex", retFn(vals_off, "u64", index(call_open, off)) },

    // Control flow: value if, if/else if, captures, for, inline for, while, break, continue.
    .{ "selectPlusOne", retFn(
        .{ .{ "flag", "bool" }, .{ "left", "u64" }, .{ "right", "u64" } },
        "u64",
        bin(.add, dsl.ifExpr(flag_id, lhs, rhs), one),
    ) },
    .{ "classifyValue", retFn(
        .{.{ "value", "i64" }},
        "u8",
        dsl.ifExpr(
            bin(.less_than, val_id, zero),
            one,
            dsl.ifExpr(bin(.equal_equal, val_id, zero), two, Expr.int(3)),
        ),
    ) },
    .{ "classifyBranch", fnBody(.{.{ "value", "i64" }}, "u8", &.{dsl.ifStmt(
        bin(.less_than, val_id, zero),
        dsl.stmtBody(retStmt(one)),
        dsl.stmtBody(dsl.ifStmt(
            bin(.equal_equal, val_id, zero),
            blockBody(&.{retStmt(two)}),
            blockBody(&.{retStmt(Expr.int(3))}),
        )),
    )}) },
    .{ "optionalFallback", fnBody(.{ .{ "maybe", opt_u64 }, .{ "fallback", "u64" } }, "u64", &.{
        .{ .@"if" = &.{
            .condition = dsl.ref(opt),
            .payload_capture = dsl.cap("found", false),
            .then_body = dsl.stmtBody(retStmt(Expr.ident("found"))),
            .else_branch = .{ .body = dsl.stmtBody(retStmt(Expr.ident("fallback"))) },
        } },
    }) },
    .{ "errorFallback", fnBody(.{ .{ "result", err_u64 }, .{ "fallback", "u64" } }, "u64", &.{
        .{ .@"if" = &.{
            .condition = dsl.ref(Expr.ident("result")),
            .payload_capture = dsl.cap("found", false),
            .then_body = blockBody(&.{retStmt(Expr.ident("found"))}),
            .else_branch = .{
                .capture = "err",
                .body = blockBody(&.{retStmt(bin(.add, Expr.ident("fallback"), err_name_len))}),
            },
        } },
    }) },
    .{ "scaleInPlace", fnBody(.{.{ "values", mut_u64s }}, "void", &.{dsl.forStmt(
        &.{ .{ .expression = vals }, dsl.rangeInput(zero, null) },
        &.{ dsl.cap("item", true), dsl.cap("index", false) },
        blockBody(&.{setStmt(item_deref, bin(.add, item_deref, index_as_u64))}),
        null,
    )}) },
    .{ "unrolledSquares", fnBody(.{.{ "out", ptr_arr_four }}, "void", &.{.{ .@"for" = &.{
        .is_inline = true,
        .inputs = &.{dsl.rangeInput(zero, four)},
        .captures = &.{dsl.cap("index", false)},
        .body = blockBody(&.{
            setStmt(index(out_id, idx_id), bin(.mul, index_as_u64, index_as_u64)),
        }),
    } }}) },
    .{ "sumEvenUntilZero", fnBody(.{.{ "values", const_u64s }}, "u64", &.{
        varDecl("total", "u64", zero),
        varDecl("index", "usize", zero),
        .{ .@"while" = &.{
            .condition = dsl.ref(index_lt_len),
            .continue_expression = &index_step,
            .body = blockBody(&.{
                dsl.constDecl("elem", null, cur_elem),
                dsl.ifStmt(bin(.equal_equal, elem_id, zero), brk_body, null),
                dsl.ifStmt(bin(.bang_equal, bin(.mod, elem_id, two), zero), cnt_body, null),
                setStmt(sum_id, bin(.add, sum_id, elem_id)),
            }),
        } },
        retStmt(sum_id),
    }) },
    .{ "findFirstZero", fnBody(.{.{ "values", const_u64s }}, "usize", &.{
        varDecl("index", "usize", zero),
        .{ .@"while" = &.{
            .condition = dsl.ref(index_lt_len),
            .continue_expression = &index_step,
            .body = blockBody(&.{dsl.ifStmt(bin(.equal_equal, cur_elem, zero), brk_body, null)}),
            .else_branch = .{ .body = blockBody(&.{retStmt(values_len)}) },
        } },
        retStmt(idx_id),
    }) },
    .{ "writeSelected", setFn(
        .{ .{ "flag", "bool" }, .{ "left", ptr_u64 }, .{ "right", ptr_u64 }, .{ "value", "u64" } },
        dsl.ifExpr(flag_id, dsl.deref(lhs), dsl.deref(rhs)),
        dsl.ifExpr(flag_id, bin(.add, val_id, one), bin(.add, val_id, two)),
    ) },

    // Generic function signatures: comptime + anytype, multiple anytype, mixed typed/anytype.
    .{ "genericCast", retFn(
        @as([]const Param, &.{
            dsl.qualParam("Target", .@"comptime", dsl.type_ty),
            dsl.anyParam("value", .none),
        }),
        "Target",
        dsl.builtinCall("@as", &.{ Expr.ident("Target"), val_id }),
    ) },
    .{ "comptimeAnyAdd", retFn(
        @as([]const Param, &.{
            dsl.anyParam("offset", .@"comptime"),
            dsl.anyParam("value", .none),
        }),
        "u64",
        bin(.add, asU64(off), asU64(val_id)),
    ) },
    .{ "fillFromReader", fnBody(
        @as([]const Param, &.{
            dsl.qualParam("Elem", .@"comptime", dsl.type_ty),
            dsl.anyParam("reader", .none),
            dsl.param("out", dsl.sliceType(Expr.ident("Elem"), false, null)),
            dsl.anyParam("extra", .none),
        }),
        "void",
        &.{dsl.forStmt(
            &.{ .{ .expression = out_id }, dsl.rangeInput(zero, null) },
            &.{ dsl.cap("item", true), dsl.cap("index", false) },
            blockBody(&.{setStmt(item_deref, bin(.add, read_item, Expr.ident("extra")))}),
            null,
        )},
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
