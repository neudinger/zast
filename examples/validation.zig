//! Run with `zig build run-validation`.
//! `Validation.validate` measures a shared expression DAG, `emitCheckedWithOptions`
//! rejects cyclic and malformed descriptors with structured `Diagnostics.Diagnostic`
//! paths without modifying `AstContext`, and the untouched context then emits and
//! finalizes a valid function.
//!
//! Expected output:
//! ```zig
//! // report: unique=3 max_depth=2 estimated_nodes=7
//! // [cycle_detected] declaration("loop") -> value -> negate -> negate
//! //   detail: cycle detected in descriptor graph
//! // [invalid_identifier] declaration("eval") -> body -> statements[0] -> return -> binary.right
//! //   detail: invalid Zig identifier or builtin spelling
//! pub fn evaluate(wire: u32) u32 {
//!     return (wire +% wire) *% (wire +% wire);
//! }
//! ```

const std = @import("std");
const zast = @import("zast");

fn printRejected(
    init: std.process.Init,
    context: *zast.AstContext,
    description: anytype,
    name: []const u8,
) !void {
    const allocator = init.gpa;
    var diagnostic: ?zast.Diagnostics.Diagnostic = null;
    defer if (diagnostic) |*item| item.deinit(allocator);

    context.emitCheckedWithOptions(
        allocator,
        description,
        name,
        .public,
        .{},
        &diagnostic,
    ) catch |err| {
        if (err == error.OutOfMemory) return err;
        const record = diagnostic orelse return err;
        const path_text = try record.formatPathAlloc(allocator);
        defer allocator.free(path_text);
        const message = try std.fmt.allocPrint(
            allocator,
            "// [{s}] {s}\n//   detail: {s}\n",
            .{ @tagName(record.code), path_text, record.detail },
        );
        defer allocator.free(message);
        try std.Io.File.stdout().writeStreamingAll(init.io, message);
        return;
    };
    return error.UnexpectedValidationSuccess;
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    // 1. Validate a shared expression DAG and report its unique, depth, and expanded metrics.
    const wire: zast.Expression = .{ .identifier = "wire" };
    const doubled: zast.Expression = .{ .binary = .{
        .operator = .add_wrap,
        .left = &wire,
        .right = &wire,
    } };
    const squared: zast.Expression = .{ .binary = .{
        .operator = .mul_wrap,
        .left = &doubled,
        .right = &doubled,
    } };
    const report = try zast.Validation.validate(allocator, &squared, .{}, null);
    const report_line = try std.fmt.allocPrint(
        allocator,
        "// report: unique={d} max_depth={d} estimated_nodes={d}\n",
        .{ report.unique_nodes, report.max_depth_seen, report.estimated_emitted_nodes },
    );
    defer allocator.free(report_line);
    try std.Io.File.stdout().writeStreamingAll(init.io, report_line);

    // 2. Reject invalid descriptors in preflight while keeping `context` untouched.
    var context = try zast.AstContext.init(allocator);
    defer context.deinit(allocator);

    var cyclic: zast.Expression = .{ .identifier = "placeholder" };
    cyclic = .{ .negate = &cyclic };
    try printRejected(init, &context, zast.Declaration{ .value = cyclic }, "loop");

    const bad_wire: zast.Expression = .{ .identifier = "bad wire" };
    const bad_sum: zast.Expression = .{ .binary = .{
        .operator = .add_wrap,
        .left = &wire,
        .right = &bad_wire,
    } };
    const invalid_fn: zast.FunctionDeclaration = .{
        .parameters = &.{.{ .name = "wire", .type_expression = .{ .identifier = "u32" } }},
        .return_type = .{ .identifier = "u32" },
        .body = .{ .statements = &.{.{ .return_value = bad_sum }} },
    };
    try printRejected(init, &context, &invalid_fn, "eval");

    // 3. Recover on the exact same untouched `context`, emit, and finalize with AST checks.
    const evaluate_fn: zast.FunctionDeclaration = .{
        .parameters = &.{.{ .name = "wire", .type_expression = .{ .identifier = "u32" } }},
        .return_type = .{ .identifier = "u32" },
        .body = .{ .statements = &.{.{ .return_value = squared }} },
    };
    try context.emitChecked(allocator, &evaluate_fn, "evaluate", .public);

    var owned = try context.finishOwned(allocator);
    defer owned.deinit(allocator);
    const rendered = try owned.renderAlloc(allocator);
    defer allocator.free(rendered);
    try std.Io.File.stdout().writeStreamingAll(init.io, rendered);
}
