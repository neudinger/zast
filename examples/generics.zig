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

pub fn main(init: std.process.Init) !void {
    const item_type = ast.ident("Item");
    const source = ast.ident("source");
    const zero = ast.int("0");
    const read_first: zast.FunctionDeclaration = .{
        .parameters = &.{
            ast.qualParam("Item", .@"comptime", ast.ident("type")),
            .{ .name = "source", .type_spec = .@"anytype" },
            ast.param("fallback", item_type),
        },
        .return_type = item_type,
        .body = .{ .statements = &.{
            ast.ifStmt(
                ast.ref(ast.bin(.equal_equal, ast.methodCall(source, "len", &.{}), zero)),
                .{ .statement = ast.ref(ast.ret(ast.ident("fallback"))) },
                null,
            ),
            ast.ret(ast.methodCall(source, "get", &.{zero})),
        } },
    };
    const forward_all: zast.FunctionDeclaration = .{
        .parameters = &.{
            .{ .name = "writer", .type_spec = .@"anytype" },
            .{ .name = "items", .type_spec = .@"anytype" },
        },
        .body = .{ .statements = &.{
            .{ .expression = ast.methodCall(ast.ident("writer"), "write", &.{ast.ident("items")}) },
        } },
    };
    const copy_tagged: zast.FunctionDeclaration = .{
        .parameters = &.{
            .{ .name = "label", .qualifier = .@"comptime", .type_spec = .@"anytype" },
            .{ .name = "target", .qualifier = .@"noalias", .type_spec = .@"anytype" },
            .{ .name = "source", .type_spec = .@"anytype" },
        },
        .body = .{ .statements = &.{
            .{ .expression = ast.methodCall(
                ast.ident("target"),
                "writeTagged",
                &.{ ast.ident("label"), source },
            ) },
        } },
    };

    try support.printDeclarations(init, .{
        .{ &read_first, "readFirst", .public },
        .{ &forward_all, "forwardAll", .public },
        .{ &copy_tagged, "copyTagged", .public },
    });
}
