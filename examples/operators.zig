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
const support = @import("support.zig");
const ast = support.ast;
const Expr = zast.Expression;
const Param = zast.FunctionDeclaration.Parameter;
const Stmt = zast.Block.Statement;

pub fn main(init: std.process.Init) !void {
    const callback: zast.FunctionDeclaration = .{
        .return_type = ast.bin(
            .merge_error_sets,
            .{ .error_set_type = &.{"Invalid"} },
            .{ .error_set_type = &.{"Missing"} },
        ),
    };
    const left = Expr.ident("left");
    const combine: zast.FunctionDeclaration = .{
        .parameters = &.{
            Param.typed("flag", Expr.ident("bool")),
            Param.typed("left", Expr.ident("u32")),
            Param.typed("right", Expr.ident("u32")),
            Param.typed("delta", Expr.ident("i32")),
        },
        .return_type = Expr.ident("bool"),
        .body = .{ .statements = &.{
            Stmt.let("scaled", ast.ref(ast.bin(
                .mul_wrap,
                ast.bin(.add_wrap, left, Expr.ident("right")),
                Expr.int(2),
            ))),
            Stmt.let("masked", ast.ref(ast.bin(.bit_and, ast.unary(.bit_not, left), Expr.int(15)))),
            Stmt.let("wrapped", ast.ref(ast.bin(
                .add_wrap,
                .{ .grouped = ast.ref(ast.unary(.negation_wrap, Expr.ident("delta"))) },
                Expr.int(1),
            ))),
            ast.ret(ast.bin(
                .bool_and,
                ast.unary(.bool_not, Expr.ident("flag")),
                ast.bin(
                    .bool_or,
                    ast.bin(.greater_or_equal, Expr.ident("scaled"), Expr.ident("masked")),
                    ast.bin(.equal_equal, Expr.ident("wrapped"), Expr.int(0)),
                ),
            )),
        } },
    };

    try support.printDeclarations(init, .{
        .{ zast.Declaration{ .value = .{ .function_type = &callback } }, "Callback", .public },
        .{ &combine, "combine", .public },
    });
}
