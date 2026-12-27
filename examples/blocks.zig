//! Run with `zig build run-blocks`.
//! Nested scopes compose local declarations, void calls, and a bare return.
//!
//! Expected output:
//! ```zig
//! pub const State = struct {
//!     value: u32 = 0,
//!     pub fn set(self: *@This(), value: u32) void {
//!         {
//!             const next = value;
//!             self.store(next);
//!         }
//!         return;
//!     }
//!     fn store(self: *@This(), value: u32) void {
//!         self.value = value;
//!     }
//! };
//! ```

const std = @import("std");
const zast = @import("zast");
const support = @import("support.zig");
const ast = support.ast;
const Expr = zast.Expression;
const Param = zast.FunctionDeclaration.Parameter;
const Stmt = zast.Block.Statement;

pub fn main(init: std.process.Init) !void {
    const value_type = Expr.ident("u32");
    const self_ptr = Expr.ptrTo(&.{ .builtin_call = .{ .name = "@This" } });
    const parameters = [_]Param{
        Param.typed("self", self_ptr),
        Param.typed("value", value_type),
    };
    const self = Expr.ident("self");
    const setter: zast.FunctionDeclaration = .{
        .parameters = &parameters,
        .body = .{ .statements = &.{
            .{ .expression = .{ .block = &.{ .statements = &.{
                Stmt.let("next", Expr.identPtr("value")),
                .{ .expression = ast.methodCall(self, "store", &.{Expr.ident("next")}) },
            } } } },
            Stmt.ret(null),
        } },
    };
    const store: zast.FunctionDeclaration = .{
        .parameters = &parameters,
        .body = .{ .statements = &.{
            Stmt.assign(ast.field(self, "value"), Expr.ident("value")),
        } },
    };
    const state: zast.Container = .{ .kind = .{ .@"struct" = .{} }, .members = &.{
        ast.fieldMem("value", value_type, Expr.int(0)),
        .{ .function = .{ .name = "set", .visibility = .public, .declaration = &setter } },
        .{ .function = .{ .name = "store", .declaration = &store } },
    } };
    try support.printDeclaration(init, &state, "State", .public);
}
