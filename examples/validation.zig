//! Run with `zig build run-validation`.
//! `Validation.validate` measures shared expression DAGs, opaque custom types,
//! and relaxed spelling checks (`validate_token_spellings = false`),
//! `AstContext.emitRoot` rejects cycles, depth/node/byte-budget limits
//! (`max_depth`, `max_emitted_nodes`, `max_emitted_bytes`), `strict_unicode`
//! Trojan-Source Bidi controls, opaque descriptors under `.reject`, malformed
//! spellings, and invalid declaration or field qualifiers (`InvalidDeclaration`,
//! `InvalidFieldQualifier`) using `Validation.Diagnostics.Diagnostic.formatAlloc`,
//! `codeFromError`, and `errorDetail` without mutating `AstContext`, and the
//! untouched context then emits, runs `Validation.validateAstInvariants`, and
//! finalizes a valid function.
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
//! // [byte_budget_exceeded] declaration("byte_cap") -> value -> binary.left -> binary.left: estimated emitted source bytes exceed max_emitted_bytes
//! // [invalid_literal] declaration("untrusted") -> value: invalid Zig literal spelling
//! // [opaque_descriptor_unchecked] declaration("alias") -> value: opaque Expression.fromType descriptor cannot be validated under reject policy
//! // ast_invariants: ok
//! pub fn evaluate(wire: u32) u32 {
//!     return (wire +% wire) *% (wire +% wire);
//! }
//! ```

const std = @import("std");
const zast = @import("zast");
const support = @import("support.zig");
const ast = support.ast;
const Expr = zast.Expression;
const Param = zast.FunctionDeclaration.Parameter;
const Stmt = zast.Block.Statement;
const Diagnostics = zast.Validation.Diagnostics;

fn printRejected(
    init: std.process.Init,
    context: ?*zast.AstContext,
    target: zast.Validation.Target,
    name: []const u8,
    options: zast.Validation.Options,
) !void {
    const allocator = init.gpa;
    var diag: ?zast.Validation.Diagnostic = null;
    defer if (diag) |*item| item.deinit(allocator);
    if (context) |ctx| {
        const res = switch (target) {
            inline .declaration, .function => |desc| ctx.emitRoot(allocator, .decl, .{
                .descriptor = desc,
                .name = name,
                .visibility = .public,
            }, .{ .validation = options, .diagnostic = &diag }),
            else => unreachable,
        };
        if (res) return error.UnexpectedValidationSuccess else |err| {
            if (err == error.OutOfMemory) return err;
        }
    } else {
        var named = options;
        named.declaration_name = name;
        if (zast.Validation.validate(allocator, target, named, &diag)) |_|
            return error.UnexpectedValidationSuccess
        else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |zast_err| {
                const record = diag orelse return err;
                std.debug.assert(Diagnostics.codeFromError(zast_err) == record.code);
                std.debug.assert(std.mem.eql(u8, Diagnostics.errorDetail(zast_err), record.detail));
            },
        }
    }
    const record = diag orelse return error.UnexpectedValidationSuccess;
    const formatted = try record.formatAlloc(allocator);
    defer allocator.free(formatted);
    try support.printFmt(init, "// {s}\n", .{formatted});
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    // 1. Measure a shared DAG, an opaque `fromType` node, and a raw-spelling check.
    const wire = Expr.ident("wire");
    const doubled: Expr = .{ .binary = .{ .operator = .add_wrap, .left = &wire, .right = &wire } };
    const squared: Expr = .{
        .binary = .{ .operator = .mul_wrap, .left = &doubled, .right = &doubled },
    };
    const report = try zast.Validation.validate(allocator, .{ .expression = &squared }, .{}, null);

    const OpaqueMarker = struct {
        pub fn emitType(
            _: *const @This(),
            alloc: std.mem.Allocator,
            ctx: *zast.AstContext,
        ) zast.EmitError!std.zig.Ast.Node.Index {
            return ctx.emitChild(alloc, .type_expr, Expr.ident("u8"));
        }
    };
    const opaque_marker: OpaqueMarker = .{};
    const opaque_alias: zast.Declaration = .{ .value = Expr.fromType(&opaque_marker) };
    const opaque_report = try zast.Validation.validate(
        allocator,
        .{ .declaration = &opaque_alias },
        .{ .declaration_name = "alias", .opaque_policy = .allow_trusted },
        null,
    );
    const raw_report = try zast.Validation.validate(
        allocator,
        .{ .expression = &.{ .integer_literal = "1.5" } },
        .{ .validate_token_spellings = false },
        null,
    );
    try support.printFmt(
        init,
        "// report: unique={d} max_depth={d} estimated_nodes={d} opaque={d}\n" ++
            "// opaque_trusted: opaque_nodes_seen={d} raw_spelling_nodes={d}\n",
        .{
            report.unique_nodes,             report.max_depth_seen,
            report.estimated_emitted_nodes,  report.opaque_nodes_seen,
            opaque_report.opaque_nodes_seen, raw_report.unique_nodes,
        },
    );

    // 2. Reject invalid graphs and descriptors without mutating `context`.
    var context = try zast.AstContext.init(allocator);
    defer context.deinit(allocator);

    var cyclic: Expr = .{ .identifier = "placeholder" };
    cyclic = .{ .unary = .{ .operator = .negation, .operand = &cyclic } };
    const cyclic_decl: zast.Declaration = .{ .value = cyclic };
    const word_param = Param.typed("wire", Expr.ident("u32"));
    const invalid_fn: zast.FunctionDeclaration = .{
        .parameters = &.{word_param},
        .return_type = Expr.ident("u32"),
        .body = .{ .statements = &.{
            ast.ret(ast.bin(.add_wrap, wire, .{ .identifier = "bad wire" })),
        } },
    };
    const bad_extern: zast.Declaration = .{
        .modifier = .{ .@"extern" = null },
        .type_expression = Expr.ident("u32"),
        .value = Expr.int(1),
    };
    const bad_enum: zast.Container = .{
        .kind = .{ .@"enum" = .{} },
        .members = &.{.{ .field = .{ .is_comptime = true, .name = "first" } }},
    };
    const squared_decl: zast.Declaration = .{ .value = squared };
    const bidi_decl: zast.Declaration = .{ .value = .{ .string_literal = "\"safe\xe2\x80\xae\"" } };

    try printRejected(init, &context, .{ .declaration = &cyclic_decl }, "loop", .{});
    try printRejected(init, &context, .{ .function = &invalid_fn }, "eval", .{});
    try printRejected(init, null, .{ .declaration = &bad_extern }, "bad_ext", .{});
    try printRejected(init, null, .{ .container = &bad_enum }, "BadEnum", .{});
    try printRejected(init, null, .{ .declaration = &squared_decl }, "deep", .{ .max_depth = 1 });
    try printRejected(init, &context, .{ .declaration = &squared_decl }, "wide", .{
        .max_emitted_nodes = 4,
    });
    try printRejected(init, &context, .{ .declaration = &squared_decl }, "byte_cap", .{
        .max_emitted_bytes = 12,
    });
    try printRejected(init, &context, .{ .declaration = &bidi_decl }, "untrusted", .{
        .strict_unicode = true,
    });
    try printRejected(init, &context, .{ .declaration = &opaque_alias }, "alias", .{
        .opaque_policy = .reject,
    });

    // 3. Recover on the exact same untouched context, verify AST invariants, and finalize.
    const evaluate_fn: zast.FunctionDeclaration = .{
        .parameters = &.{word_param},
        .return_type = Expr.ident("u32"),
        .body = .{ .statements = &.{Stmt.ret(&squared)} },
    };
    try context.emitChecked(allocator, &evaluate_fn, "evaluate", .public);
    try zast.Validation.validateAstInvariants(&context);
    try std.Io.File.stdout().writeStreamingAll(init.io, "// ast_invariants: ok\n");

    var owned = try context.finishOwned(allocator);
    defer owned.deinit(allocator);
    try support.printOwned(init, &owned);
}
