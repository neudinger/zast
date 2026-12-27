//! Shared compile-time descriptor constructors and concrete `Builder` shorthands
//! for component tests (`test_*.zig`).
//!
//! Eliminates repetitive `&.{ ... }` pointer-boxing and nested union scaffolding
//! across parser-differential and compiled-smoke tests while producing ordinary
//! borrowed `zast` descriptors with zero runtime allocation.

const zast = @import("zast");
const Block = zast.Block;
const Builder = zast.Builder;
const Container = zast.Container;
const ControlFlow = zast.ControlFlow;
const Declaration = zast.Declaration;
const Expr = zast.Expression;
const FnDecl = zast.FunctionDeclaration;
const Param = FnDecl.Parameter;
const Qual = FnDecl.Qualifier;
const Member = Container.Member;
const Vis = Declaration.Visibility;
const DeclKind = @FieldType(Declaration, "kind");
const Stmt = Block.Statement;
const AssignOp = Block.CompoundAssignOperator;
const Body = ControlFlow.Body;
const Ptr = *const Expr;

pub inline fn ref(comptime value: anytype) *const @TypeOf(value) {
    return &struct {
        const stored: @TypeOf(value) = value;
    }.stored;
}

inline fn optRef(comptime value: ?Expr) ?Ptr {
    return if (value) |item| ref(item) else null;
}

fn optBranch(body: ?Body) ?ControlFlow.ElseBranch {
    return if (body) |inner| .{ .body = inner } else null;
}

pub inline fn ident(comptime name: []const u8) Expr {
    return comptime .{ .identifier = name };
}
pub inline fn intLit(comptime digits: []const u8) Expr {
    return comptime .{ .integer_literal = digits };
}
pub inline fn strLit(comptime quoted: []const u8) Expr {
    return comptime .{ .string_literal = quoted };
}
pub inline fn enumLit(comptime name: []const u8) Expr {
    return comptime .{ .enum_literal = name };
}

pub const u8_ty = ident("u8");
pub const u16_ty = ident("u16");
pub const u32_ty = ident("u32");
pub const u64_ty = ident("u64");
pub const usize_ty = ident("usize");
pub const bool_ty = ident("bool");
pub const void_ty = ident("void");
pub const type_ty = ident("type");
pub const zero = intLit("0");
pub const one = intLit("1");
pub const two = intLit("2");
pub const four = intLit("4");
pub const eight = intLit("8");

pub inline fn grouped(comptime expr: Expr) Expr {
    return comptime .{ .grouped = ref(expr) };
}
pub inline fn optType(comptime child: Expr) Expr {
    return comptime .{ .optional_type = ref(child) };
}
pub inline fn ptrType(comptime spec: Expr.PointerType) Expr {
    return comptime .{ .pointer_type = ref(spec) };
}
pub inline fn singlePtr(comptime child: Expr, comptime is_const: bool) Expr {
    return comptime ptrType(.{ .child_type = ref(child), .is_const = is_const });
}
pub inline fn sliceType(comptime elem: Expr, comptime is_const: bool, comptime sent: ?Expr) Expr {
    const kind: Expr.PointerType.Kind = .{ .slice = optRef(sent) };
    return comptime ptrType(.{ .kind = kind, .child_type = ref(elem), .is_const = is_const });
}
pub inline fn arrType(comptime len: Expr, comptime child: Expr, comptime sent: ?Expr) Expr {
    return comptime .{ .array_type = .{
        .length = ref(len),
        .child_type = ref(child),
        .sentinel = optRef(sent),
    } };
}
pub inline fn errUnion(comptime err_set: Expr, comptime payload: Expr) Expr {
    return comptime .{
        .error_union_type = .{ .error_set = ref(err_set), .payload_type = ref(payload) },
    };
}
pub inline fn bin(comptime tag: Expr.BinaryOperator, comptime lhs: Expr, comptime rhs: Expr) Expr {
    return comptime .{ .binary = .{ .operator = tag, .left = ref(lhs), .right = ref(rhs) } };
}
pub inline fn unr(comptime tag: Expr.UnaryOperator, comptime operand: Expr) Expr {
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
pub inline fn unwrap(comptime base: Expr) Expr {
    return comptime .{ .postfix = .{ .base = ref(base), .operation = .unwrap_optional } };
}
pub inline fn slice(
    comptime base: Expr,
    comptime start: Expr,
    comptime end: ?Expr,
    comptime sent: ?Expr,
) Expr {
    const spec = ref(Expr.Postfix.Slice{
        .start = ref(start),
        .end = optRef(end),
        .sentinel = optRef(sent),
    });
    return comptime .{ .postfix = .{ .base = ref(base), .operation = .{ .slice = spec } } };
}
pub inline fn structInit(
    comptime typ: ?Ptr,
    comptime fields: []const Expr.InitializerField,
    comptime trail: bool,
) Expr {
    const init = ref(Expr.Initializer{
        .type_expression = typ,
        .entries = .{ .fields = fields },
        .trailing_comma = trail,
    });
    return comptime .{ .initializer = init };
}
pub inline fn arrayInit(
    comptime typ: ?Ptr,
    comptime elems: []const Expr,
    comptime trail: bool,
) Expr {
    const init = ref(Expr.Initializer{
        .type_expression = typ,
        .entries = .{ .elements = elems },
        .trailing_comma = trail,
    });
    return comptime .{ .initializer = init };
}
pub inline fn callExpr(comptime callee: Expr, comptime args: []const Expr) Expr {
    return comptime .{ .call = .{ .callee = ref(callee), .arguments = args } };
}
pub inline fn builtinCall(comptime name: []const u8, comptime args: []const Expr) Expr {
    return comptime .{ .builtin_call = .{ .name = name, .arguments = args } };
}
pub inline fn ifExpr(comptime cond: Expr, comptime then_val: Expr, comptime else_val: Expr) Expr {
    const desc = ref(ControlFlow.IfExpression{
        .condition = ref(cond),
        .then_expression = ref(then_val),
        .else_expression = ref(else_val),
    });
    return comptime .{ .@"if" = desc };
}
pub inline fn catchExpr(comptime lhs: Expr, comptime name: ?[]const u8, comptime rhs: Expr) Expr {
    return comptime .{ .@"catch" = .{ .left = ref(lhs), .capture = name, .right = ref(rhs) } };
}

pub fn param(name: ?[]const u8, expr: Expr) Param {
    return .{ .name = name, .type_spec = .{ .explicit = expr } };
}
pub fn qualParam(name: ?[]const u8, qual: Qual, expr: Expr) Param {
    return .{ .name = name, .qualifier = qual, .type_spec = .{ .explicit = expr } };
}
pub fn anyParam(name: ?[]const u8, qual: Qual) Param {
    return .{ .name = name, .qualifier = qual, .type_spec = .@"anytype" };
}
pub fn fieldMem(name: []const u8, type_expr: ?Expr, val: ?Expr) Member {
    return .{ .field = .{ .name = name, .type_expression = type_expr, .value = val } };
}
pub fn tagMem(name: []const u8) Member {
    return .{ .field = .{ .name = name } };
}
pub fn declMem(name: []const u8, vis: Vis, decl: Declaration) Member {
    return .{ .declaration = .{ .name = name, .visibility = vis, .declaration = decl } };
}
pub fn fnMem(name: []const u8, decl: *const FnDecl, vis: Vis) Member {
    return .{ .function = .{ .name = name, .declaration = decl, .visibility = vis } };
}
pub fn structOf(members: []const Member) Container {
    return .{ .kind = .{ .@"struct" = .{} }, .members = members };
}
pub fn enumOf(backing: ?Expr, members: []const Member) Container {
    return .{ .kind = .{ .@"enum" = .{ .backing_type = backing } }, .members = members };
}
pub fn unionOf(tag: Container.UnionTag, members: []const Member) Container {
    return .{ .kind = .{ .@"union" = tag }, .members = members };
}
pub fn packedStruct(backing: ?Expr, members: []const Member) Container {
    return .{
        .kind = .{ .@"struct" = .{ .layout = .@"packed", .backing_type = backing } },
        .members = members,
    };
}
pub fn constDecl(name: []const u8, type_opt: ?Expr, val: Expr) Stmt {
    const decl: Declaration = .{ .type_expression = type_opt, .value = val };
    return .{ .declaration = .{ .name = name, .declaration = decl } };
}
pub inline fn retStmt(comptime value: ?Expr) Stmt {
    return comptime .{ .expression = .{ .@"return" = optRef(value) } };
}
pub inline fn blockStmt(comptime body: Block) Stmt {
    return comptime .{ .expression = .{ .block = ref(body) } };
}
pub inline fn assignStmt(comptime tag: ?AssignOp, comptime target: Expr, comptime val: Expr) Stmt {
    return comptime .{ .assignment = .{ .operator = tag, .target = target, .value = val } };
}
pub inline fn setStmt(comptime target: Expr, comptime val: Expr) Stmt {
    return comptime assignStmt(null, target, val);
}
pub inline fn stmtBody(comptime statement: Stmt) Body {
    return comptime .{ .statement = ref(statement) };
}
pub inline fn exprBody(comptime expr: Expr) Body {
    return comptime stmtBody(.{ .expression = expr });
}
pub inline fn blockBody(comptime statements: []const Stmt) Body {
    return comptime .{ .block = .{ .statements = statements } };
}
pub inline fn breakStmt(comptime label: ?[]const u8, comptime val: ?Expr) Stmt {
    const jump = ref(Block.Jump{ .label = label, .value = val });
    return comptime .{ .expression = .{ .@"break" = jump } };
}
pub inline fn contStmt(comptime label: ?[]const u8, comptime val: ?Expr) Stmt {
    const jump = ref(Block.Jump{ .label = label, .value = val });
    return comptime .{ .expression = .{ .@"continue" = jump } };
}
pub inline fn ifStmt(comptime cond: Expr, then_body: Body, else_body: ?Body) Stmt {
    return .{ .@"if" = .{
        .condition = ref(cond),
        .then_body = then_body,
        .else_branch = optBranch(else_body),
    } };
}
pub inline fn whileStmt(comptime cond: Expr, body: Body, else_body: ?Body) Stmt {
    return .{
        .@"while" = .{ .condition = ref(cond), .body = body, .else_branch = optBranch(else_body) },
    };
}
pub inline fn switchStmt(comptime desc: ControlFlow.Switch) Stmt {
    return comptime .{ .expression = .{ .@"switch" = ref(desc) } };
}
pub fn cap(name: []const u8, by_pointer: bool) ControlFlow.Capture {
    return .{ .name = name, .by_pointer = by_pointer };
}
pub fn rangeInput(start: Expr, end: ?Expr) ControlFlow.ForInput {
    return .{ .range = .{ .start = start, .end = end } };
}
pub fn forStmt(
    inputs: []const ControlFlow.ForInput,
    captures: []const ControlFlow.Capture,
    body: Body,
    else_body: ?Body,
) Stmt {
    return .{ .@"for" = .{
        .inputs = inputs,
        .captures = captures,
        .body = body,
        .else_body = else_body,
    } };
}

pub const Bld = struct {
    builder: *Builder,

    pub fn field(self: Bld, base: Ptr, name: []const u8) !Ptr {
        return self.builder.expr(.postfix, .{ .base = base, .operation = .{ .field = name } });
    }
    pub fn index(self: Bld, base: Ptr, idx: Ptr) !Ptr {
        return self.builder.expr(.postfix, .{ .base = base, .operation = .{ .index = idx } });
    }
    pub fn deref(self: Bld, base: Ptr) !Ptr {
        return self.builder.expr(.postfix, .{ .base = base, .operation = .deref });
    }
    pub fn unwrap(self: Bld, base: Ptr) !Ptr {
        return self.builder.expr(.postfix, .{ .base = base, .operation = .unwrap_optional });
    }
    pub fn slice(self: Bld, base: Ptr, start: Ptr, end: ?Ptr, sent: ?Ptr) !Ptr {
        const spec: Expr.Postfix.Slice = .{ .start = start, .end = end, .sentinel = sent };
        return self.builder.expr(.postfix, .{ .base = base, .operation = .{ .slice = &spec } });
    }
    pub fn bin(self: Bld, tag: Expr.BinaryOperator, left: Ptr, right: Ptr) !Ptr {
        return self.builder.expr(.binary, .{ .operator = tag, .left = left, .right = right });
    }
    pub fn call(self: Bld, callee: Ptr, args: []const Expr) !Ptr {
        return self.builder.expr(.call, .{ .callee = callee, .arguments = args });
    }
    pub fn builtinCall(self: Bld, name: []const u8, args: []const Expr) !Ptr {
        return self.builder.expr(.builtin_call, .{ .name = name, .arguments = args });
    }
    pub fn ptrType(self: Bld, spec: Expr.PointerType) !Ptr {
        return self.builder.expr(.pointer_type, &spec);
    }
    pub fn optType(self: Bld, child: Ptr) !Ptr {
        return self.builder.expr(.optional_type, child);
    }
    pub fn arrType(self: Bld, len: anytype, child: Ptr) !Ptr {
        const len_ptr: Ptr = if (@typeInfo(@TypeOf(len)) == .pointer)
            len
        else
            try self.builder.uint(len);
        return self.builder.expr(.array_type, .{ .length = len_ptr, .child_type = child });
    }
    pub fn param(name: ?[]const u8, type_expr: ?Expr, qual: Qual) Param {
        const spec: FnDecl.TypeSpec = if (type_expr) |expr| .{ .explicit = expr } else .@"anytype";
        return .{ .name = name, .qualifier = qual, .type_spec = spec };
    }
    pub fn declStmt(self: Bld, kind: DeclKind, name: []const u8, typ: ?Expr, val: Expr) !Stmt {
        const decl: Declaration = .{ .kind = kind, .type_expression = typ, .value = val };
        return self.builder.stmt(.declaration, .{ .name = name, .declaration = decl });
    }
    pub fn assignStmt(self: Bld, tag: ?AssignOp, target: Expr, val: Expr) !Stmt {
        return self.builder.stmt(.assignment, .{ .operator = tag, .target = target, .value = val });
    }
    pub fn setStmt(self: Bld, target: Expr, val: Expr) !Stmt {
        return self.assignStmt(null, target, val);
    }
    pub fn retStmt(self: Bld, val: ?Ptr) !Stmt {
        return self.builder.stmt(.expression, .{ .@"return" = val });
    }
    pub fn exprBody(self: Bld, expr: Expr) !Body {
        return .{ .statement = try self.builder.create(Stmt, .{ .expression = expr }) };
    }
    pub fn stmtBody(self: Bld, stmt: Stmt) !Body {
        return .{ .statement = try self.builder.create(Stmt, stmt) };
    }
    pub fn blockBody(self: Bld, stmts: []const Stmt) !Body {
        return .{ .block = try self.builder.make(Block, .{ .statements = stmts }) };
    }
};
