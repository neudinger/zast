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
const printDeclaration = @import("support.zig").printDeclaration;

pub fn main(init: std.process.Init) !void {
    const byte_type: zast.Expression = .{ .identifier = "u8" };
    const zero: zast.Expression = .{ .integer_literal = "0" };
    const one: zast.Expression = .{ .integer_literal = "1" };
    const two: zast.Expression = .{ .integer_literal = "2" };
    const byte_ptr: zast.Expression = .{ .pointer_type = .{ .child_type = &byte_type } };
    const items: zast.Expression = .{ .identifier = "items" };
    const tail: zast.Expression = .{ .identifier = "tail" };
    const maybe_out: zast.Expression = .{ .identifier = "maybe_out" };
    const unwrapped_out: zast.Expression = .{ .unwrap_optional = &maybe_out };
    const inspect: zast.FunctionDeclaration = .{
        .parameters = &.{
            .{ .name = "items", .type_spec = .{ .explicit = .{ .pointer_type = .{
                .kind = .{ .slice = &zero },
                .child_type = &byte_type,
                .is_const = true,
            } } } },
            .{ .name = "maybe_out", .type_spec = .{ .explicit = .{
                .optional_type = &byte_ptr,
            } } },
        },
        .return_type = .{ .pointer_type = .{
            .kind = .{ .slice = null },
            .child_type = &byte_type,
            .is_const = true,
        } },
        .body = .{ .statements = &.{
            .{ .declaration = .{ .name = "first", .declaration = .{
                .value = .{ .array_access = .{ .base = &items, .index = &zero } },
            } } },
            .{ .declaration = .{ .name = "head", .declaration = .{
                .value = .{ .slice = .{
                    .base = &items,
                    .start = &zero,
                    .end = &two,
                    .sentinel = &zero,
                } },
            } } },
            .{ .declaration = .{ .name = "tail", .declaration = .{
                .value = .{ .slice = .{ .base = &items, .start = &one } },
            } } },
            .{ .declaration = .{ .name = "rest", .declaration = .{
                .value = .{ .slice = .{ .base = &items, .start = &one, .sentinel = &zero } },
            } } },
            .{ .assignment = .{
                .target = .{ .deref = &unwrapped_out },
                .value = .{ .identifier = "first" },
            } },
            .{ .assignment = .{
                .target = .{ .identifier = "_" },
                .value = .{ .identifier = "head" },
            } },
            .{ .assignment = .{
                .target = .{ .identifier = "_" },
                .value = .{ .identifier = "rest" },
            } },
            .{ .return_value = .{ .slice = .{ .base = &tail, .start = &zero, .end = &one } } },
        } },
    };
    try printDeclaration(init, &inspect, "inspect", .public);
}
