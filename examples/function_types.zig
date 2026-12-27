//! Run with `zig build run-function-types`.
//! Function type parameters omit names; the default callback is callable.
//!
//! Expected output:
//! ```zig
//! pub const Handler = struct {
//!     callback: *const fn (u32, u5) u32 = shift,
//!     fn shift(value: u32, amount: u5) u32 {
//!         return value << amount;
//!     }
//! };
//! ```

const std = @import("std");
const zast = @import("zast");
const support = @import("support.zig");
const ast = support.ast;
const Expr = zast.Expression;
const Param = zast.FunctionDeclaration.Parameter;

pub fn main(init: std.process.Init) !void {
    const value_type = Expr.ident("u32");
    const amount_type = Expr.ident("u5");
    const signature: zast.FunctionDeclaration = .{
        .parameters = &.{
            .{ .type_spec = .{ .explicit = value_type } },
            .{ .type_spec = .{ .explicit = amount_type } },
        },
        .return_type = value_type,
    };
    const shift: zast.FunctionDeclaration = .{
        .parameters = &.{ Param.typed("value", value_type), Param.typed("amount", amount_type) },
        .return_type = value_type,
        .body = .{ .statements = &.{
            ast.ret(ast.bin(.shl, Expr.ident("value"), Expr.ident("amount"))),
        } },
    };
    const cb_ptr = Expr.constPtrTo(&.{ .function_type = &signature });
    const handler: zast.Container = .{ .kind = .{ .@"struct" = .{} }, .members = &.{
        ast.fieldMem("callback", cb_ptr, Expr.ident("shift")),
        .{ .function = .{ .name = "shift", .declaration = &shift } },
    } };
    try support.printDeclaration(init, &handler, "Handler", .public);
}
