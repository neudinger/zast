//! Shared finalization, printing, and concise descriptor helpers for the standalone examples.
//! Descriptions emit tokens and nodes directly. This helper connects the root
//! and renders that AST; parsing source is not part of code generation.

const std = @import("std");
const zast = @import("zast");

const Expr = zast.Expression;
const BinOp = Expr.BinaryOperator;
const UnaryOp = Expr.UnaryOperator;
const Stmt = zast.Block.Statement;
const AssignOp = zast.Block.CompoundAssignOperator;
const Member = zast.Container.Member;
const Body = zast.ControlFlow.Body;
const Ptr = *const Expr;

/// Format and write a message directly to stdout, freeing the temporary buffer.
pub fn printFmt(init: std.process.Init, comptime fmt: []const u8, args: anytype) !void {
    const text = try std.fmt.allocPrint(init.gpa, fmt, args);
    defer init.gpa.free(text);
    try std.Io.File.stdout().writeStreamingAll(init.io, text);
}

/// Render an already finalized `OwnedAst` to stdout and release the rendered buffer.
pub fn printOwned(init: std.process.Init, owned: *const zast.AstContext.OwnedAst) !void {
    const rendered = try owned.renderAlloc(init.gpa);
    defer init.gpa.free(rendered);
    try std.Io.File.stdout().writeStreamingAll(init.io, rendered);
}

/// Emit a tuple of `.{ description, name, visibility }` entries or a slice/array of entry
/// structs (`.name`, `.description` or `.value`, and optional `.visibility`) and print.
pub fn printDeclarations(init: std.process.Init, entries: anytype) !void {
    const allocator = init.gpa;
    var context = try zast.AstContext.init(allocator);
    defer context.deinit(allocator);
    if (@typeInfo(@TypeOf(entries)) == .@"struct") {
        inline for (entries) |item| try context.emitChecked(allocator, item[0], item[1], item[2]);
    } else for (entries) |entry| {
        const vis: zast.Declaration.Visibility =
            if (@hasField(@TypeOf(entry), "visibility")) entry.visibility else .public;
        const desc = if (@hasField(@TypeOf(entry), "description"))
            entry.description
        else
            zast.Declaration{ .value = entry.value };
        try context.emitChecked(allocator, desc, entry.name, vis);
    }
    const rendered = try context.finishRenderAlloc(allocator);
    defer allocator.free(rendered);
    try std.Io.File.stdout().writeStreamingAll(init.io, rendered);
}

/// Print a declaration and release all temporary AST storage.
/// Pass `.public` to include `pub`, or `.private` to omit it.
/// The description and its borrowed fields remain owned by the example.
pub fn printDeclaration(
    init: std.process.Init,
    description: anytype,
    name: []const u8,
    visibility: zast.Declaration.Visibility,
) !void {
    try printDeclarations(init, .{.{ description, name, visibility }});
}

/// Compile-time and value-level shorthands for raw `zast` descriptors in multi-construct examples.
pub const ast = struct {
    pub inline fn ref(comptime value: anytype) *const @TypeOf(value) {
        return &struct {
            const stored: @TypeOf(value) = value;
        }.stored;
    }
    inline fn optRef(comptime value: ?Expr) ?Ptr {
        return if (value) |item| ref(item) else null;
    }
    pub inline fn bin(comptime tag: BinOp, comptime lhs: Expr, comptime rhs: Expr) Expr {
        return comptime .{ .binary = .{ .operator = tag, .left = ref(lhs), .right = ref(rhs) } };
    }
    pub inline fn unary(comptime tag: UnaryOp, comptime operand: Expr) Expr {
        return comptime .{ .unary = .{ .operator = tag, .operand = ref(operand) } };
    }
    pub inline fn field(comptime base: Expr, comptime name: []const u8) Expr {
        return comptime .{ .postfix = .{ .base = ref(base), .operation = .{ .field = name } } };
    }
    pub inline fn index(comptime base: Expr, comptime idx: Expr) Expr {
        return comptime .{ .postfix = .{ .base = ref(base), .operation = .{ .index = ref(idx) } } };
    }
    pub inline fn deref(comptime base: Expr) Expr {
        return comptime .{ .postfix = .{ .base = ref(base), .operation = .deref } };
    }
    pub inline fn methodCall(
        comptime receiver: Expr,
        comptime method: []const u8,
        comptime args: []const Expr,
    ) Expr {
        return comptime .{ .call = .{
            .callee = ref(field(receiver, method)),
            .arguments = args,
        } };
    }
    pub inline fn ret(comptime value: ?Expr) Stmt {
        return comptime .{ .expression = .{ .@"return" = optRef(value) } };
    }
    pub inline fn block(comptime statements: []const Stmt) Body {
        return comptime .{ .block = .{ .statements = statements } };
    }
    pub inline fn ifStmt(
        comptime cond: Ptr,
        comptime then_body: Body,
        comptime else_body: ?Body,
    ) Stmt {
        return comptime .{ .@"if" = ref(zast.ControlFlow.If{
            .condition = cond,
            .then_body = then_body,
            .else_branch = if (else_body) |body| .{ .body = body } else null,
        }) };
    }
    pub inline fn localVar(
        comptime name: []const u8,
        comptime type_expr: ?Expr,
        comptime value: Expr,
    ) Stmt {
        return comptime .{ .declaration = .{
            .name = name,
            .kind = .variable,
            .type_expression = optRef(type_expr),
            .value = ref(value),
        } };
    }
    pub fn assign(operator: ?AssignOp, target: Expr, value: Expr) Stmt {
        return .{ .assignment = .{ .operator = operator, .target = target, .value = value } };
    }
    pub fn fieldMem(name: []const u8, type_expr: ?Expr, value: ?Expr) Member {
        return .{ .field = .{ .name = name, .type_expression = type_expr, .value = value } };
    }
};
