//! Run with `zig build run-validation`.
//! `Validation.validate` measures shared
//! expression DAGs and opaque custom types, `emitCheckedWithOptions` rejects
//! cycles, depth/node-budget limits, opaque descriptors under `.reject`, and
//! malformed spellings with `Diagnostics.Diagnostic` without mutating
//! `AstContext`, and the untouched context then emits, runs
//! `Validation.validateAstInvariants`, and finalizes a valid function.
//!
//! Expected output:
//! ```zig
//! // report: unique=3 max_depth=2 estimated_nodes=7 opaque=0
//! // opaque_trusted: opaque_nodes_seen=1
//! // [cycle_detected] declaration("loop") -> value -> unary.operand -> unary.operand
//! //   detail: cycle detected in descriptor graph
//! // [invalid_identifier] declaration("eval") -> body -> statements[0] -> return -> binary.right
//! //   detail: invalid Zig identifier or builtin spelling
//! // [depth_limit_exceeded] declaration("deep") -> value -> binary.left
//! //   detail: descriptor nesting exceeds max_depth
//! // [node_budget_exceeded] declaration("wide") -> value -> binary.left -> binary.right
//! //   detail: estimated emitted AST nodes exceed max_emitted_nodes
//! // [opaque_descriptor_unchecked] declaration("alias") -> value
//! //   detail: opaque Expression.fromType descriptor cannot be validated under reject policy
//! // ast_invariants: ok
//! pub fn evaluate(wire: u32) u32 {
//!     return (wire +% wire) *% (wire +% wire);
//! }
//! ```

const std = @import("std");
const zast = @import("zast");

fn printRejected(
    init: std.process.Init,
    context: ?*zast.AstContext,
    description: anytype,
    name: []const u8,
    options: zast.Validation.Options,
) !void {
    const allocator = init.gpa;
    var diagnostic: ?zast.Diagnostics.Diagnostic = null;
    defer if (diagnostic) |*item| item.deinit(allocator);

    if (context) |ctx| {
        if (ctx.emitCheckedWithOptions(
            allocator,
            description,
            name,
            .public,
            options,
            &diagnostic,
        )) return error.UnexpectedValidationSuccess else |err| {
            if (err == error.OutOfMemory) return err;
        }
    } else {
        var named_options = options;
        named_options.declaration_name = name;
        if (zast.Validation.validate(
            allocator,
            description,
            named_options,
            &diagnostic,
        )) |_| return error.UnexpectedValidationSuccess else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |zast_err| {
                const record = diagnostic orelse return err;
                std.debug.assert(zast.Diagnostics.codeFromError(zast_err) == record.code);
            },
        }
    }

    const record = diagnostic orelse return error.UnexpectedValidationSuccess;
    const message = try std.fmt.allocPrint(
        allocator,
        "// [{s}] {s}\n//   detail: {s}\n",
        .{ @tagName(record.code), record.path, record.detail },
    );
    defer allocator.free(message);
    try std.Io.File.stdout().writeStreamingAll(init.io, message);
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    // 1. Measure a shared expression DAG and an opaque `fromType` declaration.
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

    const OpaqueMarker = struct {
        pub fn emitType(
            _: *const @This(),
            alloc: std.mem.Allocator,
            ctx: *zast.AstContext,
        ) zast.EmitError!std.zig.Ast.Node.Index {
            return ctx.identifierExpression(alloc, "u8");
        }
    };
    const opaque_marker: OpaqueMarker = .{};
    const opaque_alias: zast.Declaration = .{ .value = zast.Expression.fromType(&opaque_marker) };
    const opaque_report = try zast.Validation.validate(
        allocator,
        opaque_alias,
        .{ .declaration_name = "alias", .opaque_policy = .allow_trusted },
        null,
    );

    const header = try std.fmt.allocPrint(
        allocator,
        "// report: unique={d} max_depth={d} estimated_nodes={d} opaque={d}\n" ++
            "// opaque_trusted: opaque_nodes_seen={d}\n",
        .{
            report.unique_nodes,
            report.max_depth_seen,
            report.estimated_emitted_nodes,
            report.opaque_nodes_seen,
            opaque_report.opaque_nodes_seen,
        },
    );
    defer allocator.free(header);
    try std.Io.File.stdout().writeStreamingAll(init.io, header);

    // 2. Reject cycles, bad spellings, depth/node limits, and opaque nodes without mutating `ctx`.
    var context = try zast.AstContext.init(allocator);
    defer context.deinit(allocator);

    var cyclic: zast.Expression = .{ .identifier = "placeholder" };
    cyclic = .{ .unary = .{ .operator = .negation, .operand = &cyclic } };
    try printRejected(init, &context, zast.Declaration{ .value = cyclic }, "loop", .{});

    const bad_wire: zast.Expression = .{ .identifier = "bad wire" };
    const bad_sum: zast.Expression = .{ .binary = .{
        .operator = .add_wrap,
        .left = &wire,
        .right = &bad_wire,
    } };
    const invalid_fn: zast.FunctionDeclaration = .{
        .parameters = &.{.{ .name = "wire", .type_spec = .{ .explicit = .{ .identifier = "u32" } } }},
        .return_type = .{ .identifier = "u32" },
        .body = .{ .statements = &.{.{ .return_value = bad_sum }} },
    };
    try printRejected(init, &context, &invalid_fn, "eval", .{});

    const squared_decl: zast.Declaration = .{ .value = squared };
    try printRejected(init, null, squared_decl, "deep", .{ .max_depth = 1 });
    try printRejected(init, &context, squared_decl, "wide", .{ .max_emitted_nodes = 4 });
    try printRejected(init, &context, opaque_alias, "alias", .{ .opaque_policy = .reject });

    // 3. Recover on the exact same untouched context, verify AST invariants, and finalize.
    const evaluate_fn: zast.FunctionDeclaration = .{
        .parameters = &.{.{ .name = "wire", .type_spec = .{ .explicit = .{ .identifier = "u32" } } }},
        .return_type = .{ .identifier = "u32" },
        .body = .{ .statements = &.{.{ .return_value = squared }} },
    };
    try context.emitChecked(allocator, &evaluate_fn, "evaluate", .public);
    try zast.Validation.validateAstInvariants(&context);
    try std.Io.File.stdout().writeStreamingAll(init.io, "// ast_invariants: ok\n");

    var owned = try context.finishOwned(allocator);
    defer owned.deinit(allocator);
    const rendered = try owned.renderAlloc(allocator);
    defer allocator.free(rendered);
    try std.Io.File.stdout().writeStreamingAll(init.io, rendered);
}
