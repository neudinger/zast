//! Run with `zig build run-control-flow`.
//! Statement `if`/`else if`/`else` with payload and error captures, value-producing
//! `if`, `for`, `inline for`, `while` with continue and `else` clauses, `break`,
//! and `continue` compose inside function blocks.
//!
//! Expected output:
//! ```zig
//! pub fn accumulate(items: []usize, limit: usize, seed: ?usize, step: anyerror!usize) !usize {
//!     var total: usize = 0;
//!     if (seed) |bonus| {
//!         total = total + bonus;
//!     } else if (limit == 0) {
//!         return 0;
//!     } else {
//!         total = total + 1;
//!     }
//!     if (step) |extra| {
//!         total = total + extra;
//!     } else |err| {
//!         return err;
//!     }
//!     for (items, 0..) |*slot, index| {
//!         if (index == 0) continue;
//!         slot.* = if (slot.* == 0) 1 else slot.*;
//!     }
//!     inline for (0..2) |offset| {
//!         total = total + offset;
//!     }
//!     var count: usize = 0;
//!     while (count < limit) : (count = count + 1) {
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
    const four: zast.Expression = .{ .integer_literal = "4" };
    const total: zast.Expression = .{ .identifier = "total" };
    const bonus: zast.Expression = .{ .identifier = "bonus" };
    const extra: zast.Expression = .{ .identifier = "extra" };
    const seed: zast.Expression = .{ .identifier = "seed" };
    const step: zast.Expression = .{ .identifier = "step" };
    const index: zast.Expression = .{ .identifier = "index" };
    const offset: zast.Expression = .{ .identifier = "offset" };
    const count: zast.Expression = .{ .identifier = "count" };
    const limit: zast.Expression = .{ .identifier = "limit" };
    const slot: zast.Expression = .{ .identifier = "slot" };
    const slot_deref: zast.Expression = .{ .deref = &slot };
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
    const advance_count: zast.ControlFlow.ContinueExpression = .{ .assignment = .{
        .target = count,
        .value = .{ .binary = .{ .operator = .add, .left = &count, .right = &one } },
    } };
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
                .value = zero,
            } } },
            .{ .@"if" = .{
                .condition = &seed,
                .payload_capture = .{ .name = "bonus" },
                .then_body = .{ .block = .{ .statements = &.{addToTotal(&total, &bonus)} } },
                .else_branch = .{ .body = .{ .statement = &else_if_limit } },
            } },
            .{ .@"if" = .{
                .condition = &step,
                .payload_capture = .{ .name = "extra" },
                .then_body = .{ .block = .{ .statements = &.{addToTotal(&total, &extra)} } },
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
            } },
            .{ .@"for" = .{
                .is_inline = true,
                .inputs = &.{.{ .range = .{ .start = zero, .end = .{ .integer_literal = "2" } } }},
                .captures = &.{.{ .name = "offset" }},
                .body = .{ .block = .{ .statements = &.{addToTotal(&total, &offset)} } },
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
    try printDeclaration(init, &accumulate, "accumulate", .public);
}
