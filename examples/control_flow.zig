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
const Expr = zast.Expression;
const Param = zast.FunctionDeclaration.Parameter;
const Stmt = zast.Block.Statement;

fn addToTotal(comptime rhs: Expr) Stmt {
    return Stmt.assign(Expr.ident("total"), ast.bin(.add, Expr.ident("total"), rhs));
}

pub fn main(init: std.process.Init) !void {
    const uint_type = Expr.ident("usize");
    const uint_ptr = Expr.identPtr("usize");
    const zero = Expr.int(0);
    const one = Expr.int(1);
    const two = Expr.int(2);
    const slot_deref = ast.deref(Expr.ident("slot"));
    const return_err: Expr = .{ .@"return" = Expr.identPtr("err") };
    const add_one_body = ast.block(&.{addToTotal(one)});
    const else_if_limit = ast.ifStmt(
        ast.ref(ast.bin(.equal_equal, Expr.ident("limit"), zero)),
        ast.block(&.{ast.ret(zero)}),
        add_one_body,
    );
    const advance_fn: zast.FunctionDeclaration = .{
        .parameters = &.{Param.typed("index", Expr.ptrTo(uint_ptr))},
        .body = .{ .statements = &.{ast.assign(.add, ast.deref(Expr.ident("index")), one)} },
    };
    const accumulate: zast.FunctionDeclaration = .{
        .parameters = &.{
            Param.typed("items", Expr.sliceOf(uint_ptr)),
            Param.typed("limit", uint_type),
            Param.typed("seed", .{ .optional_type = uint_ptr }),
            Param.typed("step", .{ .error_union_type = .{
                .error_set = Expr.identPtr("anyerror"),
                .payload_type = uint_ptr,
            } }),
        },
        .inferred_error_set = true,
        .return_type = uint_type,
        .body = .{ .statements = &.{
            ast.localVar("total", uint_type, .{ .@"if" = &.{
                .condition = Expr.identPtr("step"),
                .payload_capture = .{ .name = "extra" },
                .then_expression = Expr.identPtr("extra"),
                .else_capture = "err",
                .else_expression = &return_err,
            } }),
            .{ .@"if" = &.{
                .condition = Expr.identPtr("seed"),
                .payload_capture = .{ .name = "bonus" },
                .then_body = ast.block(&.{addToTotal(Expr.ident("bonus"))}),
                .else_branch = .{ .body = .{ .statement = &else_if_limit } },
            } },
            .{ .@"while" = &.{
                .condition = Expr.identPtr("step"),
                .payload_capture = .{ .name = "extra" },
                .body = ast.block(&.{
                    addToTotal(Expr.ident("extra")),
                    .{ .expression = .{ .@"break" = &.{} } },
                }),
                .else_branch = .{
                    .capture = "err",
                    .body = ast.block(&.{.{ .expression = return_err }}),
                },
            } },
            .{ .@"for" = &.{
                .inputs = &.{
                    .{ .expression = Expr.ident("items") },
                    .{ .range = .{ .start = zero, .end = null } },
                },
                .captures = &.{ .{ .name = "slot", .by_pointer = true }, .{ .name = "index" } },
                .body = ast.block(&.{
                    ast.ifStmt(
                        ast.ref(ast.bin(.equal_equal, Expr.ident("index"), zero)),
                        .{ .statement = &.{ .expression = .{ .@"continue" = &.{} } } },
                        null,
                    ),
                    Stmt.assign(slot_deref, .{ .@"if" = &.{
                        .condition = ast.ref(ast.bin(.equal_equal, slot_deref, zero)),
                        .then_expression = Expr.intPtr(1),
                        .else_expression = ast.ref(slot_deref),
                    } }),
                }),
                .else_body = add_one_body,
            } },
            .{ .@"for" = &.{
                .is_inline = true,
                .inputs = &.{.{ .range = .{ .start = zero, .end = two } }},
                .captures = &.{.{ .name = "offset" }},
                .body = ast.block(&.{addToTotal(Expr.ident("offset"))}),
            } },
            .{ .declaration = .{
                .name = "stage",
                .kind = .variable,
                .is_comptime = true,
                .type_expression = uint_ptr,
                .value = Expr.intPtr(0),
            } },
            .{ .@"while" = &.{
                .is_inline = true,
                .condition = ast.ref(ast.bin(.less_than, Expr.ident("stage"), two)),
                .continue_expression = &.{ .assignment = .{
                    .operator = .add,
                    .target = Expr.ident("stage"),
                    .value = one,
                } },
                .body = ast.block(&.{addToTotal(Expr.ident("stage"))}),
            } },
            ast.localVar("count", uint_type, zero),
            .{ .@"while" = &.{
                .condition = ast.ref(ast.bin(.less_than, Expr.ident("count"), Expr.ident("limit"))),
                .continue_expression = &.{ .expression = .{ .call = .{
                    .callee = Expr.identPtr("advance"),
                    .arguments = &.{ast.unary(.address_of, Expr.ident("count"))},
                } } },
                .body = ast.block(&.{ast.ifStmt(
                    ast.ref(ast.bin(.equal_equal, Expr.ident("count"), Expr.int(4))),
                    ast.block(&.{.{ .expression = .{ .@"break" = &.{} } }}),
                    ast.block(&.{addToTotal(Expr.ident("count"))}),
                )}),
                .else_branch = .{ .body = add_one_body },
            } },
            Stmt.ret(Expr.identPtr("total")),
        } },
    };
    try support.printDeclarations(init, .{
        .{ &advance_fn, "advance", .private },
        .{ &accumulate, "accumulate", .public },
    });
}
