//! Run with `zig build run-compound-types`.
//! Compose borrowed type expressions, wrap them in `zast.Declaration`, and print aliases.
//!
//! Expected output:
//! ```zig
//! pub const Buffer = [4]u8;
//! pub const TerminatedBuffer = [4:0]u8;
//! pub const ManyBytes = [*]u8;
//! pub const TerminatedBytes = [*:0]const u8;
//! pub const CBytes = [*c]u8;
//! pub const QualifiedBytes = [*]allowzero align(1) const volatile u8;
//! pub const Text = [:0]const u8;
//! pub const Failure = error{ Invalid, Missing };
//! pub const NoFailure = error{};
//! pub const ReadResult = Failure![:0]const u8;
//! pub const InlineResult = error{ Invalid, Missing }![:0]const u8;
//! pub const MaybeBuffer = ?*const [4:0]u8;
//! ```

const std = @import("std");
const zast = @import("zast");
const printDeclarations = @import("support.zig").printDeclarations;
const Expr = zast.Expression;

pub fn main(init: std.process.Init) !void {
    // Child descriptions stay in scope until every alias has been emitted.
    const u8_ptr = Expr.identPtr("u8");
    const zero_ptr = Expr.intPtr(0);
    const terminated_buffer: Expr = .{ .array_type = .{
        .length = Expr.intPtr(4),
        .child_type = u8_ptr,
        .sentinel = zero_ptr,
    } };
    const text: Expr = .{ .pointer_type = &.{
        .kind = .{ .slice = zero_ptr },
        .child_type = u8_ptr,
        .is_const = true,
    } };
    const failures: Expr = .{ .error_set_type = &.{ "Invalid", "Missing" } };
    const buffer_pointer = Expr.constPtrTo(&terminated_buffer);

    const aliases = [_]struct { name: []const u8, value: Expr }{
        .{ .name = "Buffer", .value = .{ .array_type = .{
            .length = Expr.intPtr(4),
            .child_type = u8_ptr,
        } } },
        .{ .name = "TerminatedBuffer", .value = terminated_buffer },
        .{ .name = "ManyBytes", .value = .{ .pointer_type = &.{
            .child_type = u8_ptr,
            .kind = .{ .many = null },
        } } },
        .{ .name = "TerminatedBytes", .value = .{ .pointer_type = &.{
            .child_type = u8_ptr,
            .kind = .{ .many = zero_ptr },
            .is_const = true,
        } } },
        // C pointers already allow zero; do not set is_allowzero here.
        .{ .name = "CBytes", .value = .{ .pointer_type = &.{ .child_type = u8_ptr, .kind = .c } } },
        .{ .name = "QualifiedBytes", .value = .{ .pointer_type = &.{
            .child_type = u8_ptr,
            .kind = .{ .many = null },
            .is_allowzero = true,
            .alignment = Expr.intPtr(1),
            .is_const = true,
            .is_volatile = true,
        } } },
        .{ .name = "Text", .value = text },
        .{ .name = "Failure", .value = failures },
        .{ .name = "NoFailure", .value = .{ .error_set_type = &.{} } },
        // Refer to the named alias, or embed the error set itself below.
        .{ .name = "ReadResult", .value = .{ .error_union_type = .{
            .error_set = Expr.identPtr("Failure"),
            .payload_type = &text,
        } } },
        .{ .name = "InlineResult", .value = .{ .error_union_type = .{
            .error_set = &failures,
            .payload_type = &text,
        } } },
        .{ .name = "MaybeBuffer", .value = .{ .optional_type = &buffer_pointer } },
    };
    try printDeclarations(init, &aliases);
}
