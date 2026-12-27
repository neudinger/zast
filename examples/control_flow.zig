//! Run with `zig build run-control-flow`.
//! Statement `if`/`else if`/`else` with payload and error captures, value-producing
//! `if` with and without payload capture, `for`/`for ... else`/`inline for`,
//! `while`/`inline while` with payload/error captures, assignment and expression
//! continue clauses, `else`, `break`, and `continue` compose inside function blocks.
//!
//! Expected output:
//! ```zig
//! fn advance(index: *usize) void {
//!     index.* += 1;
//! }
//! pub fn accumulate(items: []usize, limit: usize, seed: ?usize, step: anyerror!usize) !usize {
//!     var total: usize = if (step) |extra| extra else |err| return err;
//!     if (seed) |bonus| {
//!         total = total + bonus;
//!     } else if (limit == 0) {
//!         return 0;
//!     } else {
//!         total = total + 1;
//!     }
//!     while (step) |extra| {
//!         total = total + extra;
//!         break;
//!     } else |err| {
//!         return err;
//!     }
//!     for (items, 0..) |*slot, index| {
//!         if (index == 0) continue;
//!         slot.* = if (slot.* == 0) 1 else slot.*;
//!     } else {
//!         total = total + 1;
//!     }
//!     inline for (0..2) |offset| {
//!         total = total + offset;
//!     }
//!     comptime var stage: usize = 0;
//!     inline while (stage < 2) : (stage += 1) {
//!         total = total + stage;
//!     }
//!     var count: usize = 0;
//!     while (count < limit) : (advance(&count)) {
//!         if (count == 4) {
//!             break;
//!         } else {
//!             total = total + count;
//!         }
//!     } else {
//!         total = total + 1;
//!     }
//!     return total;
//! }
//! ```

const std = @import("std");
const zast = @import("zast");
const support = @import("support.zig");
const ast = support.ast;

fn addToTotal(comptime rhs: zast.Expression) zast.Block.Statement {
    return ast.assign(null, ast.ident("total"), ast.bin(.add, ast.ident("total"), rhs));
}

pub fn main(init: std.process.Init) !void {
    const uint_type = ast.ident("usize");
    const zero = ast.int("0");
    const one = ast.int("1");
    const two = ast.int("2");
    const slot_deref = ast.deref(ast.ident("slot"));
    const return_err: zast.Expression = .{ .@"return" = ast.ref(ast.ident("err")) };
    const add_one_body = ast.block(&.{addToTotal(one)});
    const else_if_limit = ast.ifStmt(
        ast.ref(ast.bin(.equal_equal, ast.ident("limit"), zero)),
        ast.block(&.{ast.ret(zero)}),
        add_one_body,
    );
    const advance_fn: zast.FunctionDeclaration = .{
        .parameters = &.{ast.param("index", ast.ptr(uint_type, false))},
        .body = .{ .statements = &.{ast.assign(.add, ast.deref(ast.ident("index")), one)} },
    };
    const accumulate: zast.FunctionDeclaration = .{
        .parameters = &.{
            ast.param("items", ast.sliceOf(uint_type, false, null)),
            ast.param("limit", uint_type),
            ast.param("seed", .{ .optional_type = ast.ref(uint_type) }),
            ast.param("step", .{ .error_union_type = .{
                .error_set = ast.ref(ast.ident("anyerror")),
                .payload_type = ast.ref(uint_type),
            } }),
        },
        .inferred_error_set = true,
        .return_type = uint_type,
        .body = .{ .statements = &.{
            ast.localVar("total", uint_type, .{ .@"if" = &.{
                .condition = ast.ref(ast.ident("step")),
                .payload_capture = .{ .name = "extra" },
                .then_expression = ast.ref(ast.ident("extra")),
                .else_capture = "err",
                .else_expression = &return_err,
            } }),
            .{ .@"if" = .{
                .condition = ast.ref(ast.ident("seed")),
                .payload_capture = .{ .name = "bonus" },
                .then_body = ast.block(&.{addToTotal(ast.ident("bonus"))}),
                .else_branch = .{ .body = .{ .statement = &else_if_limit } },
            } },
            .{ .@"while" = .{
                .condition = ast.ref(ast.ident("step")),
                .payload_capture = .{ .name = "extra" },
                .body = ast.block(&.{
                    addToTotal(ast.ident("extra")),
                    .{ .expression = .{ .@"break" = &.{} } },
                }),
                .else_branch = .{
                    .capture = "err",
                    .body = ast.block(&.{.{ .expression = return_err }}),
                },
            } },
            .{ .@"for" = .{
                .inputs = &.{
                    .{ .expression = ast.ident("items") },
                    .{ .range = .{ .start = zero, .end = null } },
                },
                .captures = &.{ .{ .name = "slot", .by_pointer = true }, .{ .name = "index" } },
                .body = ast.block(&.{
                    ast.ifStmt(
                        ast.ref(ast.bin(.equal_equal, ast.ident("index"), zero)),
                        .{ .statement = &.{ .expression = .{ .@"continue" = &.{} } } },
                        null,
                    ),
                    ast.assign(null, slot_deref, .{ .@"if" = &.{
                        .condition = ast.ref(ast.bin(.equal_equal, slot_deref, zero)),
                        .then_expression = ast.ref(one),
                        .else_expression = ast.ref(slot_deref),
                    } }),
                }),
                .else_body = add_one_body,
            } },
            .{ .@"for" = .{
                .is_inline = true,
                .inputs = &.{.{ .range = .{ .start = zero, .end = two } }},
                .captures = &.{.{ .name = "offset" }},
                .body = ast.block(&.{addToTotal(ast.ident("offset"))}),
            } },
            ast.local("stage", .{
                .kind = .variable,
                .is_comptime = true,
                .type_expression = uint_type,
                .value = zero,
            }),
            .{ .@"while" = .{
                .is_inline = true,
                .condition = ast.ref(ast.bin(.less_than, ast.ident("stage"), two)),
                .continue_expression = &.{ .assignment = .{
                    .operator = .add,
                    .target = ast.ident("stage"),
                    .value = one,
                } },
                .body = ast.block(&.{addToTotal(ast.ident("stage"))}),
            } },
            ast.localVar("count", uint_type, zero),
            .{ .@"while" = .{
                .condition = ast.ref(ast.bin(.less_than, ast.ident("count"), ast.ident("limit"))),
                .continue_expression = &.{ .expression = .{ .call = .{
                    .callee = ast.ref(ast.ident("advance")),
                    .arguments = &.{ast.unary(.address_of, ast.ident("count"))},
                } } },
                .body = ast.block(&.{ast.ifStmt(
                    ast.ref(ast.bin(.equal_equal, ast.ident("count"), ast.int("4"))),
                    ast.block(&.{.{ .expression = .{ .@"break" = &.{} } }}),
                    ast.block(&.{addToTotal(ast.ident("count"))}),
                )}),
                .else_branch = .{ .body = add_one_body },
            } },
            ast.ret(ast.ident("total")),
        } },
    };
    try support.printDeclarations(init, .{
        .{ &advance_fn, "advance", .private },
        .{ &accumulate, "accumulate", .public },
    });
}
