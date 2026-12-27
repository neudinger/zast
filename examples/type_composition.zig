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

pub fn main(init: std.process.Init) !void {
    const tags: zast.Container = .{
        .kind = .{ .@"enum" = .{ .backing_type = ast.ident("u8") } },
        .members = &.{
            ast.fieldMem("none", null, ast.int("0")),
            ast.fieldMem("text", null, ast.int("1")),
        },
    };
    const options: zast.Container = .{
        .kind = .{ .@"struct" = .{} },
        .members = &.{ast.fieldMem("enabled", ast.ident("bool"), ast.ident("false"))},
    };
    const storage_type: zast.Container = .{
        .kind = .{ .@"struct" = .{} },
        .members = &.{ast.fieldMem(
            "buffer",
            .{ .array_type = .{
                .length = ast.ref(ast.ident("capacity")),
                .child_type = ast.ref(ast.ident("u8")),
            } },
            ast.ident("undefined"),
        )},
    };
    const storage: zast.FunctionDeclaration = .{
        .parameters = &.{ast.qualParam("capacity", .@"comptime", ast.ident("usize"))},
        .return_type = ast.ident("type"),
        .body = .{ .statements = &.{ast.retPtr(&.{ .container = &storage_type })} },
    };
    const generated: zast.Container = .{ .kind = .{ .@"struct" = .{} }, .members = &.{
        .{ .declaration = .{ .name = "std", .declaration = .{ .value = .{ .builtin_call = .{
            .name = "@import",
            .arguments = &.{.{ .string_literal = "\"std\"" }},
        } } } } },
        ast.pubConst("Counts", null, .{ .call = .{
            .callee = ast.ref(ast.field(ast.ident("std"), "EnumArray")),
            .arguments = &.{ .{ .container = &tags }, ast.ident("u32") },
        } }),
        ast.pubConst("Options", null, .{ .container = &options }),
        .{ .function = .{ .name = "Storage", .visibility = .public, .declaration = &storage } },
    } };
    try support.printDeclaration(init, &generated, "Generated", .public);
}
