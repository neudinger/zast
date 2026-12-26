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
const printDeclaration = @import("support.zig").printDeclaration;

fn addToTotal(
    total: *const zast.Expression,
    rhs: *const zast.Expression,
) zast.Block.Statement {
    return .{ .assignment = .{
        .target = total.*,
        .value = .{ .binary = .{ .operator = .add, .left = total, .right = rhs } },
    } };
}

pub fn main(init: std.process.Init) !void {
    const uint_type: zast.Expression = .{ .identifier = "usize" };
    const anyerr_type: zast.Expression = .{ .identifier = "anyerror" };
    const err_uint: zast.Expression = .{ .error_union_type = .{
        .error_set = &anyerr_type,
        .payload_type = &uint_type,
    } };
    const zero: zast.Expression = .{ .integer_literal = "0" };
    const one: zast.Expression = .{ .integer_literal = "1" };
    const two: zast.Expression = .{ .integer_literal = "2" };
    const four: zast.Expression = .{ .integer_literal = "4" };
    const total: zast.Expression = .{ .identifier = "total" };
    const bonus: zast.Expression = .{ .identifier = "bonus" };
    const extra: zast.Expression = .{ .identifier = "extra" };
    const seed: zast.Expression = .{ .identifier = "seed" };
    const step: zast.Expression = .{ .identifier = "step" };
    const index: zast.Expression = .{ .identifier = "index" };
    const offset: zast.Expression = .{ .identifier = "offset" };
    const stage: zast.Expression = .{ .identifier = "stage" };
    const count: zast.Expression = .{ .identifier = "count" };
    const limit: zast.Expression = .{ .identifier = "limit" };
    const slot: zast.Expression = .{ .identifier = "slot" };
    const slot_deref: zast.Expression = .{ .deref = &slot };
    const index_deref: zast.Expression = .{ .deref = &index };
    const advance_callee: zast.Expression = .{ .identifier = "advance" };
    const count_ptr: zast.Expression = .{ .unary = .{
        .operator = .address_of,
        .operand = &count,
    } };

    const err_ident: zast.Expression = .{ .identifier = "err" };
    const return_err: zast.Expression = .{ .@"return" = &err_ident };
    const limit_is_zero: zast.Expression = .{ .binary = .{
        .operator = .equal_equal,
        .left = &limit,
        .right = &zero,
    } };
    const index_is_zero: zast.Expression = .{ .binary = .{
        .operator = .equal_equal,
        .left = &index,
        .right = &zero,
    } };
    const slot_is_zero: zast.Expression = .{ .binary = .{
        .operator = .equal_equal,
        .left = &slot_deref,
        .right = &zero,
    } };
    const stage_lt_two: zast.Expression = .{ .binary = .{
        .operator = .less_than,
        .left = &stage,
        .right = &two,
    } };
    const count_lt_limit: zast.Expression = .{ .binary = .{
        .operator = .less_than,
        .left = &count,
        .right = &limit,
    } };
    const count_is_four: zast.Expression = .{ .binary = .{
        .operator = .equal_equal,
        .left = &count,
        .right = &four,
    } };
    const add_one_body: zast.ControlFlow.Body = .{ .block = .{
        .statements = &.{addToTotal(&total, &one)},
    } };
    const else_if_limit: zast.Block.Statement = .{ .@"if" = .{
        .condition = &limit_is_zero,
        .then_body = .{ .block = .{ .statements = &.{.{ .return_value = zero }} } },
        .else_branch = .{ .body = add_one_body },
    } };
    const skip_first: zast.Block.Statement = .{ .@"continue" = .{} };
    const advance_stage: zast.ControlFlow.ContinueExpression = .{ .assignment = .{
        .operator = .add,
        .target = stage,
        .value = one,
    } };
    const advance_count: zast.ControlFlow.ContinueExpression = .{ .expression = .{ .call = .{
        .callee = &advance_callee,
        .arguments = &.{count_ptr},
    } } };

    const advance_fn: zast.FunctionDeclaration = .{
        .parameters = &.{.{
            .name = "index",
            .type_spec = .{ .explicit = .{ .pointer_type = .{ .child_type = &uint_type } } },
        }},
        .body = .{ .statements = &.{.{ .assignment = .{
            .operator = .add,
            .target = index_deref,
            .value = one,
        } }} },
    };
    const accumulate: zast.FunctionDeclaration = .{
        .parameters = &.{
            .{ .name = "items", .type_spec = .{ .explicit = .{ .pointer_type = .{
                .kind = .{ .slice = null },
                .child_type = &uint_type,
            } } } },
            .{ .name = "limit", .type_spec = .{ .explicit = uint_type } },
            .{ .name = "seed", .type_spec = .{ .explicit = .{ .optional_type = &uint_type } } },
            .{ .name = "step", .type_spec = .{ .explicit = err_uint } },
        },
        .inferred_error_set = true,
        .return_type = uint_type,
        .body = .{ .statements = &.{
            .{ .declaration = .{ .name = "total", .declaration = .{
                .kind = .variable,
                .type_expression = uint_type,
                .value = .{ .@"if" = &.{
                    .condition = &step,
                    .payload_capture = .{ .name = "extra" },
                    .then_expression = &extra,
                    .else_capture = "err",
                    .else_expression = &return_err,
                } },
            } } },
            .{ .@"if" = .{
                .condition = &seed,
                .payload_capture = .{ .name = "bonus" },
                .then_body = .{ .block = .{ .statements = &.{addToTotal(&total, &bonus)} } },
                .else_branch = .{ .body = .{ .statement = &else_if_limit } },
            } },
            .{ .@"while" = .{
                .condition = &step,
                .payload_capture = .{ .name = "extra" },
                .body = .{ .block = .{ .statements = &.{
                    addToTotal(&total, &extra),
                    .{ .@"break" = .{} },
                } } },
                .else_branch = .{
                    .capture = "err",
                    .body = .{ .block = .{ .statements = &.{
                        .{ .return_value = .{ .identifier = "err" } },
                    } } },
                },
            } },
            .{ .@"for" = .{
                .inputs = &.{
                    .{ .expression = .{ .identifier = "items" } },
                    .{ .range = .{ .start = zero, .end = null } },
                },
                .captures = &.{ .{ .name = "slot", .by_pointer = true }, .{ .name = "index" } },
                .body = .{ .block = .{ .statements = &.{
                    .{ .@"if" = .{
                        .condition = &index_is_zero,
                        .then_body = .{ .statement = &skip_first },
                    } },
                    .{ .assignment = .{
                        .target = slot_deref,
                        .value = .{ .@"if" = &.{
                            .condition = &slot_is_zero,
                            .then_expression = &one,
                            .else_expression = &slot_deref,
                        } },
                    } },
                } } },
                .else_body = add_one_body,
            } },
            .{ .@"for" = .{
                .is_inline = true,
                .inputs = &.{.{ .range = .{ .start = zero, .end = two } }},
                .captures = &.{.{ .name = "offset" }},
                .body = .{ .block = .{ .statements = &.{addToTotal(&total, &offset)} } },
            } },
            .{ .declaration = .{ .name = "stage", .declaration = .{
                .kind = .variable,
                .is_comptime = true,
                .type_expression = uint_type,
                .value = zero,
            } } },
            .{ .@"while" = .{
                .is_inline = true,
                .condition = &stage_lt_two,
                .continue_expression = &advance_stage,
                .body = .{ .block = .{ .statements = &.{addToTotal(&total, &stage)} } },
            } },
            .{ .declaration = .{ .name = "count", .declaration = .{
                .kind = .variable,
                .type_expression = uint_type,
                .value = zero,
            } } },
            .{ .@"while" = .{
                .condition = &count_lt_limit,
                .continue_expression = &advance_count,
                .body = .{ .block = .{ .statements = &.{.{ .@"if" = .{
                    .condition = &count_is_four,
                    .then_body = .{ .block = .{ .statements = &.{.{ .@"break" = .{} }} } },
                    .else_branch = .{ .body = .{ .block = .{
                        .statements = &.{addToTotal(&total, &count)},
                    } } },
                } }} } },
                .else_branch = .{ .body = add_one_body },
            } },
            .{ .return_value = total },
        } },
    };
    try printDeclaration(init, &advance_fn, "advance", .private);
    try printDeclaration(init, &accumulate, "accumulate", .public);
}
