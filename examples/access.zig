//! Run with `zig build run-access`.
//! Array indexing, all four slice layouts (bounded, open, bounded sentinel, and
//! open sentinel), optional unwrap, and pointer dereference chain at suffix
//! precedence. Indexing, dereference, and chained targets such as
//! `maybe_out.?.*` are writable assignment targets; bare slices cannot be
//! assigned directly. Calling the generated `inspect` function requires
//! `items.len >= 2`, `items[2] == 0`, and `maybe_out != null`.
//!
//! Expected output:
//! ```zig
//! pub fn inspect(items: [:0]const u8, maybe_out: ?*u8) []const u8 {
//!     const first = items[0];
//!     const head = items[0..2 :0];
//!     const tail = items[1..];
//!     const rest = items[1.. :0];
//!     maybe_out.?.* = first;
//!     _ = head;
//!     _ = rest;
//!     return tail[0..1];
//! }
//! ```

const std = @import("std");
const zast = @import("zast");
const support = @import("support.zig");
const ast = support.ast;
const Expr = zast.Expression;
const Param = zast.FunctionDeclaration.Parameter;
const Stmt = zast.Block.Statement;

inline fn sliceExpr(comptime base: Expr, comptime spec: Expr.Postfix.Slice) Expr {
    return comptime .{
        .postfix = .{ .base = ast.ref(base), .operation = .{ .slice = ast.ref(spec) } },
    };
}

pub fn main(init: std.process.Init) !void {
    const byte_ptr = Expr.identPtr("u8");
    const items = Expr.ident("items");
    const zero_ptr = Expr.intPtr(0);
    const one_ptr = Expr.intPtr(1);
    const two_ptr = Expr.intPtr(2);
    const unwrapped: Expr = .{
        .postfix = .{ .base = Expr.identPtr("maybe_out"), .operation = .unwrap_optional },
    };
    const head = sliceExpr(items, .{ .start = zero_ptr, .end = two_ptr, .sentinel = zero_ptr });
    const rest = sliceExpr(items, .{ .start = one_ptr, .sentinel = zero_ptr });
    const inspect: zast.FunctionDeclaration = .{
        .parameters = &.{
            Param.typed("items", Expr.typeOf([:0]const u8)),
            Param.typed("maybe_out", Expr.typeOf(?*u8)),
        },
        .return_type = Expr.constSliceOf(byte_ptr),
        .body = .{ .statements = &.{
            Stmt.let("first", ast.ref(ast.index(items, Expr.int(0)))),
            Stmt.let("head", ast.ref(head)),
            Stmt.let("tail", ast.ref(sliceExpr(items, .{ .start = one_ptr }))),
            Stmt.let("rest", ast.ref(rest)),
            Stmt.assign(ast.deref(unwrapped), Expr.ident("first")),
            Stmt.assign(Expr.ident("_"), Expr.ident("head")),
            Stmt.assign(Expr.ident("_"), Expr.ident("rest")),
            ast.ret(sliceExpr(Expr.ident("tail"), .{ .start = zero_ptr, .end = one_ptr })),
        } },
    };
    try support.printDeclaration(init, &inspect, "inspect", .public);
}
