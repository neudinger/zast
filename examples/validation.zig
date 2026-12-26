//! Run with `zig build run-validation`.
//! `Validation.validate` measures shared expression DAGs, opaque custom types,
//! and relaxed spelling checks (`validate_token_spellings = false`),
//! `emitCheckedWithOptions` rejects cycles, depth/node-budget limits, opaque
//! descriptors under `.reject`, malformed spellings, and invalid declaration or
//! field qualifiers (`InvalidDeclaration`, `InvalidFieldQualifier`) using
//! `Diagnostics.Diagnostic.formatAlloc`, `codeFromError`, and `errorDetail`
//! without mutating `AstContext`, and the untouched context then emits, runs
//! `Validation.AstInvariants.validate`, and finalizes a valid function.
//!
//! Expected output:
//! ```zig
//! // report: unique=3 max_depth=2 estimated_nodes=7 opaque=0
//! // opaque_trusted: opaque_nodes_seen=1 raw_spelling_nodes=1
//! // [cycle_detected] declaration("loop") -> value -> unary.operand -> unary.operand: cycle detected in descriptor graph
//! // [invalid_identifier] declaration("eval") -> body -> statements[0] -> return -> binary.right: invalid Zig identifier or builtin spelling
//! // [invalid_descriptor] declaration("bad_ext") -> value: invalid declaration modifier, clause, or initializer
//! // [invalid_descriptor] declaration("BadEnum") -> field("first"): invalid comptime or align field qualifier
//! // [depth_limit_exceeded] declaration("deep") -> value -> binary.left: descriptor nesting exceeds max_depth
//! // [node_budget_exceeded] declaration("wide") -> value -> binary.left -> binary.right: estimated emitted AST nodes exceed max_emitted_nodes
//! // [opaque_descriptor_unchecked] declaration("alias") -> value: opaque Expression.fromType descriptor cannot be validated under reject policy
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
                std.debug.assert(std.mem.eql(
                    u8,
                    zast.Diagnostics.errorDetail(zast_err),
                    record.detail,
                ));
            },
        }
    }

    const record = diagnostic orelse return error.UnexpectedValidationSuccess;
    const formatted = try record.formatAlloc(allocator);
    defer allocator.free(formatted);
    const line = try std.fmt.allocPrint(allocator, "// {s}\n", .{formatted});
    defer allocator.free(line);
    try std.Io.File.stdout().writeStreamingAll(init.io, line);
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    // 1. Measure a shared DAG, an opaque `fromType` node, and a raw-spelling check.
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
            return ctx.emitType(alloc, zast.Expression{ .identifier = "u8" });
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
    const raw_float: zast.Expression = .{ .integer_literal = "1.5" };
    const raw_report = try zast.Validation.validate(
        allocator,
        &raw_float,
        .{ .validate_token_spellings = false },
        null,
    );

    const header = try std.fmt.allocPrint(
        allocator,
        "// report: unique={d} max_depth={d} estimated_nodes={d} opaque={d}\n" ++
            "// opaque_trusted: opaque_nodes_seen={d} raw_spelling_nodes={d}\n",
        .{
            report.unique_nodes,
            report.max_depth_seen,
            report.estimated_emitted_nodes,
            report.opaque_nodes_seen,
            opaque_report.opaque_nodes_seen,
            raw_report.unique_nodes,
        },
    );
    defer allocator.free(header);
    try std.Io.File.stdout().writeStreamingAll(init.io, header);

    // 2. Reject invalid graphs and descriptors without mutating `context`.
    var context = try zast.AstContext.init(allocator);
    defer context.deinit(allocator);

    var cyclic: zast.Expression = .{ .identifier = "placeholder" };
    cyclic = .{ .unary = .{ .operator = .negation, .operand = &cyclic } };
    try printRejected(init, &context, zast.Declaration{ .value = cyclic }, "loop", .{});

    const word_param: zast.FunctionDeclaration.Parameter = .{
        .name = "wire",
        .type_spec = .{ .explicit = .{ .identifier = "u32" } },
    };
    const bad_wire: zast.Expression = .{ .identifier = "bad wire" };
    const bad_sum: zast.Expression = .{ .binary = .{
        .operator = .add_wrap,
        .left = &wire,
        .right = &bad_wire,
    } };
    const invalid_fn: zast.FunctionDeclaration = .{
        .parameters = &.{word_param},
        .return_type = .{ .identifier = "u32" },
        .body = .{ .statements = &.{.{ .return_value = bad_sum }} },
    };
    try printRejected(init, &context, &invalid_fn, "eval", .{});

    const bad_extern: zast.Declaration = .{
        .modifier = .{ .@"extern" = null },
        .type_expression = .{ .identifier = "u32" },
        .value = .{ .integer_literal = "1" },
    };
    try printRejected(init, null, bad_extern, "bad_ext", .{});

    const bad_enum: zast.Container = .{
        .kind = .{ .@"enum" = .{} },
        .members = &.{.{ .field = .{ .is_comptime = true, .name = "first" } }},
    };
    try printRejected(init, null, &bad_enum, "BadEnum", .{});

    const squared_decl: zast.Declaration = .{ .value = squared };
    try printRejected(init, null, squared_decl, "deep", .{ .max_depth = 1 });
    try printRejected(init, &context, squared_decl, "wide", .{ .max_emitted_nodes = 4 });
    try printRejected(init, &context, opaque_alias, "alias", .{ .opaque_policy = .reject });

    // 3. Recover on the exact same untouched context, verify AST invariants, and finalize.
    const evaluate_fn: zast.FunctionDeclaration = .{
        .parameters = &.{word_param},
        .return_type = .{ .identifier = "u32" },
        .body = .{ .statements = &.{.{ .return_value = squared }} },
    };
    try context.emitChecked(allocator, &evaluate_fn, "evaluate", .public);
    try zast.Validation.AstInvariants.validate(&context);
    try std.Io.File.stdout().writeStreamingAll(init.io, "// ast_invariants: ok\n");

    var owned = try context.finishOwned(allocator);
    defer owned.deinit(allocator);
    const rendered = try owned.renderAlloc(allocator);
    defer allocator.free(rendered);
    try std.Io.File.stdout().writeStreamingAll(init.io, rendered);
}
