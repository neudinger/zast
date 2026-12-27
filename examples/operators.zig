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

pub fn main(init: std.process.Init) !void {
    const callback: zast.FunctionDeclaration = .{
        .return_type = ast.bin(
            .merge_error_sets,
            .{ .error_set_type = &.{"Invalid"} },
            .{ .error_set_type = &.{"Missing"} },
        ),
    };
    const left = ast.ident("left");
    const combine: zast.FunctionDeclaration = .{
        .parameters = &.{
            ast.param("flag", ast.ident("bool")),
            ast.param("left", ast.ident("u32")),
            ast.param("right", ast.ident("u32")),
            ast.param("delta", ast.ident("i32")),
        },
        .return_type = ast.ident("bool"),
        .body = .{ .statements = &.{
            ast.localVal(
                "scaled",
                ast.bin(.mul_wrap, ast.bin(.add_wrap, left, ast.ident("right")), ast.int("2")),
            ),
            ast.localVal("masked", ast.bin(.bit_and, ast.unary(.bit_not, left), ast.int("15"))),
            ast.localVal("wrapped", ast.bin(
                .add_wrap,
                .{ .grouped = ast.ref(ast.unary(.negation_wrap, ast.ident("delta"))) },
                ast.int("1"),
            )),
            ast.ret(ast.bin(
                .bool_and,
                ast.unary(.bool_not, ast.ident("flag")),
                ast.bin(
                    .bool_or,
                    ast.bin(.greater_or_equal, ast.ident("scaled"), ast.ident("masked")),
                    ast.bin(.equal_equal, ast.ident("wrapped"), ast.int("0")),
                ),
            )),
        } },
    };

    try support.printDeclarations(init, .{
        .{ zast.Declaration{ .value = .{ .function_type = &callback } }, "Callback", .public },
        .{ &combine, "combine", .public },
    });
}
