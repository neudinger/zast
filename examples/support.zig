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
const Param = zast.FunctionDeclaration.Parameter;
const Qualifier = zast.FunctionDeclaration.Qualifier;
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
    pub inline fn ident(comptime name: []const u8) Expr {
        return comptime .{ .identifier = name };
    }
    pub inline fn int(comptime digits: []const u8) Expr {
        return comptime .{ .integer_literal = digits };
    }
    pub inline fn ptr(comptime child: Expr, comptime is_const: bool) Expr {
        return comptime .{ .pointer_type = &.{ .child_type = ref(child), .is_const = is_const } };
    }
    pub inline fn sliceOf(comptime elem: Expr, comptime is_const: bool, comptime sent: ?Expr) Expr {
        return comptime .{ .pointer_type = &.{
            .kind = .{ .slice = optRef(sent) },
            .child_type = ref(elem),
            .is_const = is_const,
        } };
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
    pub fn retPtr(value: ?Ptr) Stmt {
        return .{ .expression = .{ .@"return" = value } };
    }
    pub fn block(statements: []const Stmt) Body {
        return .{ .block = .{ .statements = statements } };
    }
    pub fn ifStmt(cond: Ptr, then_body: Body, else_body: ?Body) Stmt {
        return .{ .@"if" = .{
            .condition = cond,
            .then_body = then_body,
            .else_branch = if (else_body) |body| .{ .body = body } else null,
        } };
    }
    pub fn param(name: ?[]const u8, type_expr: Expr) Param {
        return .{ .name = name, .type_spec = .{ .explicit = type_expr } };
    }
    pub fn qualParam(name: ?[]const u8, qual: Qualifier, type_expr: Expr) Param {
        return .{ .name = name, .qualifier = qual, .type_spec = .{ .explicit = type_expr } };
    }
    pub fn local(name: []const u8, decl: zast.Declaration) Stmt {
        return .{ .declaration = .{ .name = name, .declaration = decl } };
    }
    pub fn localVal(name: []const u8, value: Expr) Stmt {
        return local(name, .{ .value = value });
    }
    pub fn localVar(name: []const u8, type_expr: ?Expr, value: Expr) Stmt {
        return local(name, .{ .kind = .variable, .type_expression = type_expr, .value = value });
    }
    pub fn assign(operator: ?AssignOp, target: Expr, value: Expr) Stmt {
        return .{ .assignment = .{ .operator = operator, .target = target, .value = value } };
    }
    pub fn fieldMem(name: []const u8, type_expr: ?Expr, value: ?Expr) Member {
        return .{ .field = .{ .name = name, .type_expression = type_expr, .value = value } };
    }
    pub fn pubConst(name: []const u8, type_expr: ?Expr, value: Expr) Member {
        return .{ .declaration = .{
            .name = name,
            .visibility = .public,
            .declaration = .{ .type_expression = type_expr, .value = value },
        } };
    }
};

/// Arena-backed `Builder` shorthands bound to a caller-owned `zast.Builder`.
pub const Bld = struct {
    inner: *zast.Builder,

    pub fn field(self: Bld, base: Ptr, name: []const u8) !Ptr {
        return self.inner.expr(.postfix, .{ .base = base, .operation = .{ .field = name } });
    }
    pub fn index(self: Bld, base: Ptr, idx: Ptr) !Ptr {
        return self.inner.expr(.postfix, .{ .base = base, .operation = .{ .index = idx } });
    }
    pub fn derefIdent(self: Bld, name: []const u8) !Ptr {
        const base = try self.inner.ident(name);
        return self.inner.expr(.postfix, .{ .base = base, .operation = .deref });
    }
    pub fn bin(self: Bld, tag: BinOp, left: Ptr, right: Ptr) !Ptr {
        return self.inner.expr(.binary, .{ .operator = tag, .left = left, .right = right });
    }
    pub fn ptr(self: Bld, spec: Expr.PointerType) !Ptr {
        return self.inner.expr(.pointer_type, &spec);
    }
    pub fn slice(self: Bld, child: Ptr, is_const: bool) !Ptr {
        return self.ptr(.{ .kind = .{ .slice = null }, .child_type = child, .is_const = is_const });
    }
    pub fn arr(self: Bld, len: usize, child: Ptr) !Ptr {
        const count = try self.inner.uint(len);
        return self.inner.expr(.array_type, .{ .length = count, .child_type = child });
    }
    pub fn stmtBody(self: Bld, statement: Stmt) !Body {
        return .{ .statement = try self.inner.create(Stmt, statement) };
    }
    pub fn exprBody(self: Bld, expr: Expr) !Body {
        return self.stmtBody(.{ .expression = expr });
    }
    pub fn param(name: ?[]const u8, type_expr: Ptr) Param {
        return ast.param(name, type_expr.*);
    }
    pub fn pubConst(name: []const u8, type_expr: Ptr, value: Ptr) Member {
        return ast.pubConst(name, type_expr.*, value.*);
    }
};
