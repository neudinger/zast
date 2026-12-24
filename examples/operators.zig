//! Run with `zig build run-operators`.
//! Binary and unary operators group sub-expressions automatically by Zig
//! precedence, including merged error-set annotations in type positions,
//! wrapping negation (`-%`), logical `or`, and explicit `.grouped` parentheses.
//!
//! Expected output:
//! ```zig
//! pub const Callback = fn () (error{Invalid} || error{Missing});
//! pub fn combine(flag: bool, left: u32, right: u32, delta: i32) bool {
//!     const scaled = (left +% right) *% 2;
//!     const masked = ~left & 15;
//!     const wrapped = (-%delta) +% 1;
//!     return !flag and (scaled >= masked or wrapped == 0);
//! }
//! ```

const std = @import("std");
const zast = @import("zast");
const printDeclaration = @import("support.zig").printDeclaration;

pub fn main(init: std.process.Init) !void {
    const first_err: zast.Expression = .{ .error_set_type = &.{"Invalid"} };
    const second_err: zast.Expression = .{ .error_set_type = &.{"Missing"} };
    const callback: zast.FunctionDeclaration = .{
        .return_type = .{ .binary = .{
            .operator = .merge_error_sets,
            .left = &first_err,
            .right = &second_err,
        } },
    };
    const callback_alias: zast.Declaration = .{ .value = zast.Expression.fromType(&callback) };

    const bool_type: zast.Expression = .{ .identifier = "bool" };
    const uint_type: zast.Expression = .{ .identifier = "u32" };
    const signed_type: zast.Expression = .{ .identifier = "i32" };
    const flag: zast.Expression = .{ .identifier = "flag" };
    const left: zast.Expression = .{ .identifier = "left" };
    const right: zast.Expression = .{ .identifier = "right" };
    const delta: zast.Expression = .{ .identifier = "delta" };
    const zero: zast.Expression = .{ .integer_literal = "0" };
    const one: zast.Expression = .{ .integer_literal = "1" };
    const two: zast.Expression = .{ .integer_literal = "2" };
    const mask_bits: zast.Expression = .{ .integer_literal = "15" };
    const sum: zast.Expression = .{ .binary = .{
        .operator = .add_wrap,
        .left = &left,
        .right = &right,
    } };
    const bit_not_left: zast.Expression = .{ .unary = .{ .operator = .bit_not, .operand = &left } };
    const neg_wrap_delta: zast.Expression = .{
        .unary = .{ .operator = .negation_wrap, .operand = &delta },
    };
    const grouped_neg: zast.Expression = .{ .grouped = &neg_wrap_delta };
    const not_flag: zast.Expression = .{ .unary = .{ .operator = .bool_not, .operand = &flag } };
    const scaled: zast.Expression = .{ .identifier = "scaled" };
    const masked: zast.Expression = .{ .identifier = "masked" };
    const wrapped: zast.Expression = .{ .identifier = "wrapped" };
    const at_least: zast.Expression = .{ .binary = .{
        .operator = .greater_or_equal,
        .left = &scaled,
        .right = &masked,
    } };
    const wrapped_zero: zast.Expression = .{ .binary = .{
        .operator = .equal_equal,
        .left = &wrapped,
        .right = &zero,
    } };
    const either_ok: zast.Expression = .{ .binary = .{
        .operator = .bool_or,
        .left = &at_least,
        .right = &wrapped_zero,
    } };
    const combine: zast.FunctionDeclaration = .{
        .parameters = &.{
            .{ .name = "flag", .type_spec = .{ .explicit = bool_type } },
            .{ .name = "left", .type_spec = .{ .explicit = uint_type } },
            .{ .name = "right", .type_spec = .{ .explicit = uint_type } },
            .{ .name = "delta", .type_spec = .{ .explicit = signed_type } },
        },
        .return_type = bool_type,
        .body = .{ .statements = &.{
            .{ .declaration = .{ .name = "scaled", .declaration = .{
                .value = .{ .binary = .{ .operator = .mul_wrap, .left = &sum, .right = &two } },
            } } },
            .{ .declaration = .{ .name = "masked", .declaration = .{
                .value = .{ .binary = .{
                    .operator = .bit_and,
                    .left = &bit_not_left,
                    .right = &mask_bits,
                } },
            } } },
            .{ .declaration = .{ .name = "wrapped", .declaration = .{
                .value = .{ .binary = .{
                    .operator = .add_wrap,
                    .left = &grouped_neg,
                    .right = &one,
                } },
            } } },
            .{ .return_value = .{ .binary = .{
                .operator = .bool_and,
                .left = &not_flag,
                .right = &either_ok,
            } } },
        } },
    };

    try printDeclaration(init, callback_alias, "Callback", .public);
    try printDeclaration(init, &combine, "combine", .public);
}
