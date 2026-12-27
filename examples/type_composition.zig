//! Run with `zig build run-type-composition`.
//! The generated namespace uses only Zig's standard library.
//!
//! Expected output:
//! ```zig
//! pub const Generated = struct {
//!     const std = @import("std");
//!     pub const Counts = std.EnumArray(enum(u8) {
//!         none = 0,
//!         text = 1,
//!     }, u32);
//!     pub const Options = struct {
//!         enabled: bool = false,
//!     };
//!     pub fn Storage(comptime capacity: usize) type {
//!         return struct {
//!             buffer: [capacity]u8 = undefined,
//!         };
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
const Member = zast.Container.Member;

pub fn main(init: std.process.Init) !void {
    const tags: zast.Container = .{
        .kind = .{ .@"enum" = .{ .backing_type = Expr.ident("u8") } },
        .members = &.{
            ast.fieldMem("none", null, Expr.int(0)),
            ast.fieldMem("text", null, Expr.int(1)),
        },
    };
    const options: zast.Container = .{
        .kind = .{ .@"struct" = .{} },
        .members = &.{ast.fieldMem("enabled", Expr.ident("bool"), Expr.ident("false"))},
    };
    const storage_type: zast.Container = .{
        .kind = .{ .@"struct" = .{} },
        .members = &.{ast.fieldMem(
            "buffer",
            .{ .array_type = .{
                .length = Expr.identPtr("capacity"),
                .child_type = Expr.identPtr("u8"),
            } },
            Expr.ident("undefined"),
        )},
    };
    const storage: zast.FunctionDeclaration = .{
        .parameters = &.{Param.comptimeTyped("capacity", Expr.ident("usize"))},
        .return_type = Expr.ident("type"),
        .body = .{ .statements = &.{Stmt.ret(&.{ .container = &storage_type })} },
    };
    const generated: zast.Container = .{ .kind = .{ .@"struct" = .{} }, .members = &.{
        .{ .declaration = .{ .name = "std", .declaration = &.{ .value = .{ .builtin_call = .{
            .name = "@import",
            .arguments = &.{Expr.str("std")},
        } } } } },
        Member.pubConst("Counts", &.{ .value = .{ .call = .{
            .callee = ast.ref(ast.field(Expr.ident("std"), "EnumArray")),
            .arguments = &.{ .{ .container = &tags }, Expr.ident("u32") },
        } } }),
        Member.pubConst("Options", &.{ .value = .{ .container = &options } }),
        .{ .function = .{ .name = "Storage", .visibility = .public, .declaration = &storage } },
    } };
    try support.printDeclaration(init, &generated, "Generated", .public);
}
