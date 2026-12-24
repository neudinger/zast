//! Run with `zig build run-computational-evaluator`, or compile and test its output with
//! `zig build test-generated` (also included in `zig build test`).
//! Illustrative generic code-generation fixture using pure `zast` descriptors and checked
//! `AstContext` emission; it is not a proof system or cryptographic implementation.
//!
//! Expected output:
//! ```zig
//! pub fn evaluateTransition(comptime Field: type, current: *const [9]Field, next: *const [1]Field, constraints: *[9]Field) void {
//!     const state = current[0];
//!     const next_value = next[0];
//!     constraints[0] = Field.sub(next_value, Field.mul(state, state));
//!     inline for (0..8) |index| {
//!         const bit = current[index + 1];
//!         constraints[index + 1] = Field.mul(bit, Field.sub(bit, Field.one));
//!     }
//! }
//! pub fn evaluateGenericBatch(comptime Field: type, reader: anytype, output: []Field) void {
//!     for (output, 0..) |*slot, index| {
//!         const sample = reader.get(index);
//!         slot.* = if (index == 0) sample else Field.sub(sample, reader.get(index - 1));
//!     }
//! }
//! ```

const std = @import("std");
const zast = @import("zast");

/// Build the checked AST containing `evaluateTransition` and `evaluateGenericBatch`.
///
/// The caller owns the returned `OwnedAst` and releases it with `deinit(allocator)`.
pub fn buildAst(allocator: std.mem.Allocator) !zast.AstContext.OwnedAst {
    // Borrowed child descriptors remain on the stack until both emissions complete.
    const field_type: zast.Expression = .{ .identifier = "Field" };
    const zero: zast.Expression = .{ .integer_literal = "0" };
    const one: zast.Expression = .{ .integer_literal = "1" };
    const nine: zast.Expression = .{ .integer_literal = "9" };
    const row_array: zast.Expression = .{ .array_type = .{
        .length = &nine,
        .child_type = &field_type,
    } };
    const next_array: zast.Expression = .{ .array_type = .{
        .length = &one,
        .child_type = &field_type,
    } };
    const field_mul: zast.Expression = .{ .field_access = .{ .base = &field_type, .name = "mul" } };
    const field_sub: zast.Expression = .{ .field_access = .{ .base = &field_type, .name = "sub" } };
    const current_id: zast.Expression = .{ .identifier = "current" };
    const next_id: zast.Expression = .{ .identifier = "next" };
    const constraints_id: zast.Expression = .{ .identifier = "constraints" };
    const index_id: zast.Expression = .{ .identifier = "index" };
    const index_plus_one: zast.Expression = .{ .binary = .{
        .operator = .add,
        .left = &index_id,
        .right = &one,
    } };
    const bit_value: zast.Expression = .{ .identifier = "bit" };
    const evaluate_transition: zast.FunctionDeclaration = .{
        .parameters = &.{
            .{
                .name = "Field",
                .qualifier = .@"comptime",
                .type_spec = .{ .explicit = .{ .identifier = "type" } },
            },
            .{ .name = "current", .type_spec = .{ .explicit = .{ .pointer_type = .{
                .child_type = &row_array,
                .is_const = true,
            } } } },
            .{ .name = "next", .type_spec = .{ .explicit = .{ .pointer_type = .{
                .child_type = &next_array,
                .is_const = true,
            } } } },
            .{ .name = "constraints", .type_spec = .{ .explicit = .{ .pointer_type = .{
                .child_type = &row_array,
            } } } },
        },
        .body = .{ .statements = &.{
            .{ .declaration = .{ .name = "state", .declaration = .{
                .value = .{ .array_access = .{ .base = &current_id, .index = &zero } },
            } } },
            .{ .declaration = .{ .name = "next_value", .declaration = .{
                .value = .{ .array_access = .{ .base = &next_id, .index = &zero } },
            } } },
            .{ .assignment = .{
                .target = .{ .array_access = .{ .base = &constraints_id, .index = &zero } },
                .value = .{ .call = .{ .callee = &field_sub, .arguments = &.{
                    .{ .identifier = "next_value" },
                    .{ .call = .{
                        .callee = &field_mul,
                        .arguments = &.{ .{ .identifier = "state" }, .{ .identifier = "state" } },
                    } },
                } } },
            } },
            .{ .@"for" = .{
                .is_inline = true,
                .inputs = &.{.{ .range = .{ .start = zero, .end = .{ .integer_literal = "8" } } }},
                .captures = &.{.{ .name = "index" }},
                .body = .{ .block = .{ .statements = &.{
                    .{ .declaration = .{ .name = "bit", .declaration = .{
                        .value = .{ .array_access = .{
                            .base = &current_id,
                            .index = &index_plus_one,
                        } },
                    } } },
                    .{ .assignment = .{
                        .target = .{ .array_access = .{
                            .base = &constraints_id,
                            .index = &index_plus_one,
                        } },
                        .value = .{ .call = .{ .callee = &field_mul, .arguments = &.{
                            bit_value,
                            .{ .call = .{ .callee = &field_sub, .arguments = &.{
                                bit_value,
                                .{ .field_access = .{ .base = &field_type, .name = "one" } },
                            } } },
                        } } },
                    } },
                } } },
            } },
        } },
    };

    const reader_id: zast.Expression = .{ .identifier = "reader" };
    const reader_get: zast.Expression = .{ .field_access = .{ .base = &reader_id, .name = "get" } };
    const slot_id: zast.Expression = .{ .identifier = "slot" };
    const sample: zast.Expression = .{ .identifier = "sample" };
    const is_first: zast.Expression = .{ .binary = .{
        .operator = .equal_equal,
        .left = &index_id,
        .right = &zero,
    } };
    const batch_diff: zast.Expression = .{ .call = .{ .callee = &field_sub, .arguments = &.{
        sample,
        .{ .call = .{ .callee = &reader_get, .arguments = &.{.{ .binary = .{
            .operator = .sub,
            .left = &index_id,
            .right = &one,
        } }} } },
    } } };
    const evaluate_generic_batch: zast.FunctionDeclaration = .{
        .parameters = &.{
            .{
                .name = "Field",
                .qualifier = .@"comptime",
                .type_spec = .{ .explicit = .{ .identifier = "type" } },
            },
            .{ .name = "reader", .type_spec = .@"anytype" },
            .{ .name = "output", .type_spec = .{ .explicit = .{ .pointer_type = .{
                .kind = .{ .slice = null },
                .child_type = &field_type,
            } } } },
        },
        .body = .{ .statements = &.{.{ .@"for" = .{
            .inputs = &.{
                .{ .expression = .{ .identifier = "output" } },
                .{ .range = .{ .start = zero, .end = null } },
            },
            .captures = &.{ .{ .name = "slot", .by_pointer = true }, .{ .name = "index" } },
            .body = .{ .block = .{ .statements = &.{
                .{ .declaration = .{ .name = "sample", .declaration = .{
                    .value = .{ .call = .{ .callee = &reader_get, .arguments = &.{index_id} } },
                } } },
                .{ .assignment = .{
                    .target = .{ .deref = &slot_id },
                    .value = .{ .@"if" = &.{
                        .condition = &is_first,
                        .then_expression = &sample,
                        .else_expression = &batch_diff,
                    } },
                } },
            } } },
        } }} },
    };

    var context = try zast.AstContext.init(allocator);
    defer context.deinit(allocator);
    try context.emitChecked(allocator, evaluate_transition, "evaluateTransition", .public);
    try context.emitChecked(allocator, evaluate_generic_batch, "evaluateGenericBatch", .public);
    return context.finishOwned(allocator);
}

/// Emit the formatted evaluator module to stdout for standalone runs and `build.zig` capture.
pub fn main(init: std.process.Init) !void {
    var owned = try buildAst(init.gpa);
    defer owned.deinit(init.gpa);
    const rendered = try owned.renderAlloc(init.gpa);
    defer init.gpa.free(rendered);
    try std.Io.File.stdout().writeStreamingAll(init.io, rendered);
}
