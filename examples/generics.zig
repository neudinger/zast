//! Run with `zig build run-generics`.
//! Generic functions mix `comptime` type parameters, `anytype` parameters
//! (including `comptime` and `noalias` `anytype`), and dependent parameter or
//! return types.
//!
//! Expected output:
//! ```zig
//! pub fn readFirst(comptime Item: type, source: anytype, fallback: Item) Item {
//!     if (source.len() == 0) return fallback;
//!     return source.get(0);
//! }
//! pub fn forwardAll(writer: anytype, items: anytype) void {
//!     writer.write(items);
//! }
//! pub fn copyTagged(comptime label: anytype, noalias target: anytype, source: anytype) void {
//!     target.writeTagged(label, source);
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
    const item_type = Expr.ident("Item");
    const source = Expr.ident("source");
    const zero = Expr.int(0);
    const read_first: zast.FunctionDeclaration = .{
        .parameters = &.{
            Param.comptimeTyped("Item", Expr.ident("type")),
            Param.anytypeParam("source"),
            Param.typed("fallback", item_type),
        },
        .return_type = item_type,
        .body = .{ .statements = &.{
            ast.ifStmt(
                ast.ref(ast.bin(.equal_equal, ast.methodCall(source, "len", &.{}), zero)),
                .{ .statement = ast.ref(Stmt.ret(Expr.identPtr("fallback"))) },
                null,
            ),
            ast.ret(ast.methodCall(source, "get", &.{zero})),
        } },
    };
    const forward_all: zast.FunctionDeclaration = .{
        .parameters = &.{
            Param.anytypeParam("writer"),
            Param.anytypeParam("items"),
        },
        .body = .{ .statements = &.{.{ .expression = ast.methodCall(
            Expr.ident("writer"),
            "write",
            &.{Expr.ident("items")},
        ) }} },
    };
    const copy_tagged: zast.FunctionDeclaration = .{
        .parameters = &.{
            .{ .name = "label", .qualifier = .@"comptime", .type_spec = .@"anytype" },
            .{ .name = "target", .qualifier = .@"noalias", .type_spec = .@"anytype" },
            Param.anytypeParam("source"),
        },
        .body = .{ .statements = &.{
            .{ .expression = ast.methodCall(
                Expr.ident("target"),
                "writeTagged",
                &.{ Expr.ident("label"), source },
            ) },
        } },
    };

    try support.printDeclarations(init, .{
        .{ &read_first, "readFirst", .public },
        .{ &forward_all, "forwardAll", .public },
        .{ &copy_tagged, "copyTagged", .public },
    });
}
