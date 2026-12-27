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
const Expr = zast.Expression;
const Param = zast.FunctionDeclaration.Parameter;
const Stmt = zast.Block.Statement;

/// Build the checked AST containing `evaluateTransition` and `evaluateGenericBatch`.
///
/// The caller owns the returned `OwnedAst` and releases it with `deinit(allocator)`.
pub fn buildAst(allocator: std.mem.Allocator) !zast.AstContext.OwnedAst {
    // Borrowed child descriptors remain on the stack until both emissions complete.
    const field = Expr.ident("Field");
    const field_ptr = Expr.identPtr("Field");
    const zero = Expr.int(0);
    const one = Expr.int(1);
    const row_array: Expr = .{
        .array_type = .{ .length = Expr.intPtr(9), .child_type = field_ptr },
    };
    const next_array: Expr = .{
        .array_type = .{ .length = Expr.intPtr(1), .child_type = field_ptr },
    };
    const next_idx = ast.bin(.add, Expr.ident("index"), one);
    const bit = Expr.ident("bit");
    const state = Expr.ident("state");
    const field_param = Param.comptimeTyped("Field", Expr.ident("type"));
    const evaluate_transition: zast.FunctionDeclaration = .{
        .parameters = &.{
            field_param,
            Param.typed("current", Expr.constPtrTo(ast.ref(row_array))),
            Param.typed("next", Expr.constPtrTo(ast.ref(next_array))),
            Param.typed("constraints", Expr.ptrTo(ast.ref(row_array))),
        },
        .body = .{ .statements = &.{
            Stmt.let("state", ast.ref(ast.index(Expr.ident("current"), zero))),
            Stmt.let("next_value", ast.ref(ast.index(Expr.ident("next"), zero))),
            Stmt.assign(
                ast.index(Expr.ident("constraints"), zero),
                ast.methodCall(field, "sub", &.{
                    Expr.ident("next_value"),
                    ast.methodCall(field, "mul", &.{ state, state }),
                }),
            ),
            .{ .@"for" = &.{
                .is_inline = true,
                .inputs = &.{.{ .range = .{ .start = zero, .end = Expr.int(8) } }},
                .captures = &.{.{ .name = "index" }},
                .body = ast.block(&.{
                    Stmt.let("bit", ast.ref(ast.index(Expr.ident("current"), next_idx))),
                    Stmt.assign(
                        ast.index(Expr.ident("constraints"), next_idx),
                        ast.methodCall(field, "mul", &.{
                            bit,
                            ast.methodCall(field, "sub", &.{ bit, ast.field(field, "one") }),
                        }),
                    ),
                }),
            } },
        } },
    };

    const reader = Expr.ident("reader");
    const sample = Expr.ident("sample");
    const batch_diff = ast.methodCall(field, "sub", &.{
        sample,
        ast.methodCall(reader, "get", &.{ast.bin(.sub, Expr.ident("index"), one)}),
    });
    const evaluate_generic_batch: zast.FunctionDeclaration = .{
        .parameters = &.{
            field_param,
            Param.anytypeParam("reader"),
            Param.typed("output", Expr.sliceOf(field_ptr)),
        },
        .body = .{ .statements = &.{.{ .@"for" = &.{
            .inputs = &.{
                .{ .expression = Expr.ident("output") },
                .{ .range = .{ .start = zero, .end = null } },
            },
            .captures = &.{ .{ .name = "slot", .by_pointer = true }, .{ .name = "index" } },
            .body = ast.block(&.{
                Stmt.let("sample", ast.ref(ast.methodCall(reader, "get", &.{Expr.ident("index")}))),
                Stmt.assign(ast.deref(Expr.ident("slot")), .{ .@"if" = &.{
                    .condition = ast.ref(ast.bin(.equal_equal, Expr.ident("index"), zero)),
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
