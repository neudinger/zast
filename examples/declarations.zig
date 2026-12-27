//! Run with `zig build run-declarations`.
//! A declaration combines a binding kind, an optional type, and a value.
//! In a type alias, the value is itself a type expression.
//! The first four declarations are public; the remaining four are private.
//!
//! Expected output:
//! ```zig
//! pub const Count = u32;
//! pub const answer = 42;
//! pub const typed_answer: u32 = 42;
//! pub var counter: u32 = 0;
//! const message: []const u8 = "hello";
//! var selected_message: []const u8 = "hello";
//! var maybe_count: ?u32 = null;
//! const counter_pointer: *u32 = &counter;
//! ```

const std = @import("std");
const zast = @import("zast");
const support = @import("support.zig");
const Expr = zast.Expression;

pub fn main(init: std.process.Init) !void {
    const u32_ty = Expr.ident("u32");
    const text_ty = Expr.constSliceOf(Expr.identPtr("u8"));

    // Descriptions and their borrowed children remain alive through emission.
    const declarations = [_]struct {
        name: []const u8,
        description: zast.Declaration,
        // Set .visibility = .private on an entry to omit pub.
        visibility: zast.Declaration.Visibility = .public,
    }{
        .{ .name = "Count", .description = .{ .value = u32_ty } },
        .{ .name = "answer", .description = .{ .value = Expr.int(42) } },
        .{ .name = "typed_answer", .description = .{
            .type_expression = u32_ty,
            .value = Expr.int(42),
        } },
        .{ .name = "counter", .description = .{
            .kind = .variable,
            .type_expression = u32_ty,
            .value = Expr.int(0),
        } },
        .{ .name = "message", .visibility = .private, .description = .{
            .type_expression = text_ty,
            .value = Expr.str("hello"),
        } },
        // var lets the binding select another string; its bytes remain const.
        .{ .name = "selected_message", .visibility = .private, .description = .{
            .kind = .variable,
            .type_expression = text_ty,
            .value = Expr.str("hello"),
        } },
        .{ .name = "maybe_count", .visibility = .private, .description = .{
            .kind = .variable,
            .type_expression = .{ .optional_type = Expr.identPtr("u32") },
            .value = Expr.ident("null"),
        } },
        // The binding is const, but *u32 still allows updating counter.
        .{ .name = "counter_pointer", .visibility = .private, .description = .{
            .type_expression = Expr.ptrTo(Expr.identPtr("u32")),
            .value = support.ast.unary(.address_of, Expr.ident("counter")),
        } },
    };
    try support.printDeclarations(init, &declarations);
}
