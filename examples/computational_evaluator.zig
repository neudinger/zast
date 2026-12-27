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
const support = @import("support.zig");
const ast = support.ast;

/// Build the checked AST containing `evaluateTransition` and `evaluateGenericBatch`.
///
/// The caller owns the returned `OwnedAst` and releases it with `deinit(allocator)`.
pub fn buildAst(allocator: std.mem.Allocator) !zast.AstContext.OwnedAst {
    // Borrowed child descriptors remain on the stack until both emissions complete.
    const field = ast.ident("Field");
    const zero = ast.int("0");
    const one = ast.int("1");
    const row_array: zast.Expression = .{
        .array_type = .{ .length = ast.ref(ast.int("9")), .child_type = ast.ref(field) },
    };
    const next_array: zast.Expression = .{
        .array_type = .{ .length = ast.ref(one), .child_type = ast.ref(field) },
    };
    const next_idx = ast.bin(.add, ast.ident("index"), one);
    const bit = ast.ident("bit");
    const state = ast.ident("state");
    const field_param = ast.qualParam("Field", .@"comptime", ast.ident("type"));
    const evaluate_transition: zast.FunctionDeclaration = .{
        .parameters = &.{
            field_param,
            ast.param("current", ast.ptr(row_array, true)),
            ast.param("next", ast.ptr(next_array, true)),
            ast.param("constraints", ast.ptr(row_array, false)),
        },
        .body = .{ .statements = &.{
            ast.localVal("state", ast.index(ast.ident("current"), zero)),
            ast.localVal("next_value", ast.index(ast.ident("next"), zero)),
            ast.assign(
                null,
                ast.index(ast.ident("constraints"), zero),
                ast.methodCall(field, "sub", &.{
                    ast.ident("next_value"),
                    ast.methodCall(field, "mul", &.{ state, state }),
                }),
            ),
            .{ .@"for" = .{
                .is_inline = true,
                .inputs = &.{.{ .range = .{ .start = zero, .end = ast.int("8") } }},
                .captures = &.{.{ .name = "index" }},
                .body = ast.block(&.{
                    ast.localVal("bit", ast.index(ast.ident("current"), next_idx)),
                    ast.assign(
                        null,
                        ast.index(ast.ident("constraints"), next_idx),
                        ast.methodCall(field, "mul", &.{
                            bit,
                            ast.methodCall(field, "sub", &.{ bit, ast.field(field, "one") }),
                        }),
                    ),
                }),
            } },
        } },
    };

    const reader = ast.ident("reader");
    const sample = ast.ident("sample");
    const batch_diff = ast.methodCall(field, "sub", &.{
        sample,
        ast.methodCall(reader, "get", &.{ast.bin(.sub, ast.ident("index"), one)}),
    });
    const evaluate_generic_batch: zast.FunctionDeclaration = .{
        .parameters = &.{
            field_param,
            .{ .name = "reader", .type_spec = .@"anytype" },
            ast.param("output", ast.sliceOf(field, false, null)),
        },
        .body = .{ .statements = &.{.{ .@"for" = .{
            .inputs = &.{
                .{ .expression = ast.ident("output") },
                .{ .range = .{ .start = zero, .end = null } },
            },
            .captures = &.{ .{ .name = "slot", .by_pointer = true }, .{ .name = "index" } },
            .body = ast.block(&.{
                ast.localVal("sample", ast.methodCall(reader, "get", &.{ast.ident("index")})),
                ast.assign(null, ast.deref(ast.ident("slot")), .{ .@"if" = &.{
                    .condition = ast.ref(ast.bin(.equal_equal, ast.ident("index"), zero)),
                    .then_expression = ast.ref(sample),
                    .else_expression = ast.ref(batch_diff),
                } }),
            }),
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
    try support.printOwned(init, &owned);
}
