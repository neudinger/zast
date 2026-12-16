//! Run with `zig build run-control-flow`.
//! Statement `if`/`else`, value-producing `if`, `for`, `inline for`, `while` with a
//! continue clause, `break`, and `continue` compose inside function blocks.
//!
//! Expected output:
//! ```zig
//! pub fn accumulate(values: []usize, limit: usize) usize {
//!     var total: usize = 0;
//!     for (values, 0..) |*slot, index| {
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
//!     }
//!     return total;
//! }
//! ```

const std = @import("std");
const zast = @import("zast");
const printDeclaration = @import("support.zig").printDeclaration;

pub fn main(init: std.process.Init) !void {
    const uint_type: zast.Expression = .{ .identifier = "usize" };
    const zero: zast.Expression = .{ .integer_literal = "0" };
    const one: zast.Expression = .{ .integer_literal = "1" };
    const four: zast.Expression = .{ .integer_literal = "4" };
    const total: zast.Expression = .{ .identifier = "total" };
    const index: zast.Expression = .{ .identifier = "index" };
    const offset: zast.Expression = .{ .identifier = "offset" };
    const count: zast.Expression = .{ .identifier = "count" };
    const limit: zast.Expression = .{ .identifier = "limit" };
    const slot: zast.Expression = .{ .identifier = "slot" };
    const slot_deref: zast.Expression = .{ .deref = &slot };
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
    const skip_first: zast.Block.Statement = .{ .@"continue" = {} };
    const advance_count: zast.ControlFlow.ContinueExpression = .{ .assignment = .{
        .target = count,
        .value = .{ .binary = .{ .operator = .add, .left = &count, .right = &one } },
    } };
    const accumulate: zast.FunctionDeclaration = .{
        .parameters = &.{
            .{ .name = "values", .type_expression = .{ .slice_type = .{
                .child_type = &uint_type,
            } } },
            .{ .name = "limit", .type_expression = uint_type },
        },
        .return_type = uint_type,
        .body = .{ .statements = &.{
            .{ .declaration = .{ .name = "total", .declaration = .{
                .kind = .variable,
                .type_expression = uint_type,
                .value = zero,
            } } },
            .{ .@"for" = .{
                .inputs = &.{
                    .{ .expression = .{ .identifier = "values" } },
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
                .body = .{ .block = .{ .statements = &.{.{ .assignment = .{
                    .target = total,
                    .value = .{ .binary = .{ .operator = .add, .left = &total, .right = &offset } },
                } }} } },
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
                    .then_body = .{ .block = .{ .statements = &.{.{ .@"break" = null }} } },
                    .else_body = .{ .block = .{ .statements = &.{.{ .assignment = .{
                        .target = total,
                        .value = .{ .binary = .{
                            .operator = .add,
                            .left = &total,
                            .right = &count,
                        } },
                    } }} } },
                } }} } },
            } },
            .{ .return_value = total },
        } },
    };
    try printDeclaration(init, &accumulate, "accumulate", .public);
}
