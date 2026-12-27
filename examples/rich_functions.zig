//! Run with `zig build run-rich-functions`.
//! The generated function uses only Zig's builtin types and error propagation.
//!
//! Expected output:
//! ```zig
//! pub fn forward(comptime Value: type, value: anyerror!Value) anyerror!Value {
//!     var result: Value = undefined;
//!     result = try value;
//!     return result;
//! }
//! ```

const std = @import("std");
const zast = @import("zast");
const support = @import("support.zig");
const ast = support.ast;
const Expr = zast.Expression;
const Param = zast.FunctionDeclaration.Parameter;
const Stmt = zast.Block.Statement;

pub fn main(init: std.process.Init) !void {
    const value_type = Expr.ident("Value");
    const result_type: Expr = .{ .error_union_type = .{
        .error_set = Expr.identPtr("anyerror"),
        .payload_type = Expr.identPtr("Value"),
    } };
    const function: zast.FunctionDeclaration = .{
        .parameters = &.{
            Param.comptimeTyped("Value", Expr.ident("type")),
            Param.typed("value", result_type),
        },
        .return_type = result_type,
        .body = .{ .statements = &.{
            ast.localVar("result", value_type, Expr.ident("undefined")),
            Stmt.assign(Expr.ident("result"), ast.unary(.@"try", Expr.ident("value"))),
            Stmt.ret(Expr.identPtr("result")),
        } },
    };
    try support.printDeclaration(init, &function, "forward", .public);
}
