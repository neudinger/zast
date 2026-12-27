//! Run with `zig build run-struct`.
//!
//! Expected output:
//! ```zig
//! pub const Counter = struct {
//!     count: u32 = 7,
//!     enabled: bool = true,
//!     pub fn getCount(self: *const Counter) u32 {
//!         return self.count;
//!     }
//! };
//! pub const Point = extern struct {
//!     horizontal: f32,
//!     vertical: f32,
//! };
//! pub const Flags = packed struct {
//!     enabled: bool,
//!     priority: u7,
//! };
//! ```

const std = @import("std");
const zast = @import("zast");
const support = @import("support.zig");
const ast = support.ast;
const Expr = zast.Expression;
const Param = zast.FunctionDeclaration.Parameter;

pub fn main(init: std.process.Init) !void {
    const get_count: zast.FunctionDeclaration = .{
        .parameters = &.{Param.typed("self", Expr.constPtrTo(Expr.identPtr("Counter")))},
        .return_type = Expr.ident("u32"),
        .body = .{ .statements = &.{ast.ret(ast.field(Expr.ident("self"), "count"))} },
    };
    const counter: zast.Container = .{ .kind = .{ .@"struct" = .{} }, .members = &.{
        ast.fieldMem("count", Expr.ident("u32"), Expr.int(7)),
        ast.fieldMem("enabled", Expr.ident("bool"), Expr.ident("true")),
        .{ .function = .{ .name = "getCount", .declaration = &get_count, .visibility = .public } },
    } };
    const point: zast.Container = .{
        .kind = .{ .@"struct" = .{ .layout = .@"extern" } },
        .members = &.{
            ast.fieldMem("horizontal", Expr.ident("f32"), null),
            ast.fieldMem("vertical", Expr.ident("f32"), null),
        },
    };
    const flags: zast.Container = .{
        .kind = .{ .@"struct" = .{ .layout = .@"packed" } },
        .members = &.{
            ast.fieldMem("enabled", Expr.ident("bool"), null),
            ast.fieldMem("priority", Expr.ident("u7"), null),
        },
    };
    try support.printDeclarations(init, .{
        .{ &counter, "Counter", .public },
        .{ &point, "Point", .public },
        .{ &flags, "Flags", .public },
    });
}
