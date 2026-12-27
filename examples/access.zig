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

inline fn sliceExpr(comptime base: Expr, comptime spec: Expr.Postfix.Slice) Expr {
    return comptime .{
        .postfix = .{ .base = ast.ref(base), .operation = .{ .slice = ast.ref(spec) } },
    };
}

pub fn main(init: std.process.Init) !void {
    const byte_type = ast.ident("u8");
    const zero = ast.int("0");
    const one = ast.int("1");
    const items = ast.ident("items");
    const unwrapped: Expr = .{ .postfix = .{
        .base = ast.ref(ast.ident("maybe_out")),
        .operation = .unwrap_optional,
    } };
    const inspect: zast.FunctionDeclaration = .{
        .parameters = &.{
            ast.param("items", ast.sliceOf(byte_type, true, zero)),
            ast.param("maybe_out", .{ .optional_type = ast.ref(ast.ptr(byte_type, false)) }),
        },
        .return_type = ast.sliceOf(byte_type, true, null),
        .body = .{ .statements = &.{
            ast.localVal("first", ast.index(items, zero)),
            ast.localVal("head", sliceExpr(items, .{
                .start = ast.ref(zero),
                .end = ast.ref(ast.int("2")),
                .sentinel = ast.ref(zero),
            })),
            ast.localVal("tail", sliceExpr(items, .{ .start = ast.ref(one) })),
            ast.localVal("rest", sliceExpr(items, .{
                .start = ast.ref(one),
                .sentinel = ast.ref(zero),
            })),
            ast.assign(null, ast.deref(unwrapped), ast.ident("first")),
            ast.assign(null, ast.ident("_"), ast.ident("head")),
            ast.assign(null, ast.ident("_"), ast.ident("rest")),
            ast.ret(sliceExpr(ast.ident("tail"), .{
                .start = ast.ref(zero),
                .end = ast.ref(one),
            })),
        } },
    };
    try support.printDeclaration(init, &inspect, "inspect", .public);
}
