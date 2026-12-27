//! Shared compile-time descriptor constructors for component tests (`test_*.zig`).
//!
//! Eliminates repetitive `&.{ ... }` pointer-boxing and nested union scaffolding
//! across parser-differential and compiled-smoke tests while producing ordinary
//! borrowed `zast` descriptors with zero runtime allocation.

const zast = @import("zast");
const Block = zast.Block;
const Container = zast.Container;
const ControlFlow = zast.ControlFlow;
const Declaration = zast.Declaration;
const Expr = zast.Expression;
const FnDecl = zast.FunctionDeclaration;
const Param = FnDecl.Parameter;
const Qual = FnDecl.Qualifier;
const Member = Container.Member;
const Vis = Declaration.Visibility;
const Stmt = Block.Statement;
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

pub const u8_ty = Expr.ident("u8");
pub const u32_ty = Expr.ident("u32");
pub const u64_ty = Expr.ident("u64");
pub const bool_ty = Expr.ident("bool");
pub const void_ty = Expr.ident("void");
pub const type_ty = Expr.ident("type");
pub const zero = Expr.int(0);
pub const one = Expr.int(1);
pub const two = Expr.int(2);
pub const four = Expr.int(4);
pub const eight = Expr.int(8);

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
    return comptime ptrType(.{
        .kind = .{ .slice = optRef(sent) },
        .child_type = ref(elem),
        .is_const = is_const,
    });
}
pub inline fn arrType(comptime len: Expr, comptime child: Expr, comptime sent: ?Expr) Expr {
    return comptime .{
        .array_type = .{ .length = ref(len), .child_type = ref(child), .sentinel = optRef(sent) },
    };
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
    comptime beg: Expr,
    comptime end: ?Expr,
    comptime sent: ?Expr,
) Expr {
    const slice_op: Expr.Postfix.Operation = .{ .slice = ref(Expr.Postfix.Slice{
        .start = ref(beg),
        .end = optRef(end),
        .sentinel = optRef(sent),
    }) };
    return comptime .{ .postfix = .{ .base = ref(base), .operation = slice_op } };
}
pub inline fn structInit(
    comptime typ: ?Ptr,
    comptime fields: []const Expr.InitializerField,
    comptime trail: bool,
) Expr {
    return comptime .{ .initializer = ref(Expr.Initializer{
        .type_expression = typ,
        .entries = .{ .fields = fields },
        .trailing_comma = trail,
    }) };
}
pub inline fn arrayInit(
    comptime typ: ?Ptr,
    comptime elems: []const Expr,
    comptime trail: bool,
) Expr {
    return comptime .{ .initializer = ref(Expr.Initializer{
        .type_expression = typ,
        .entries = .{ .elements = elems },
        .trailing_comma = trail,
    }) };
}
pub inline fn callExpr(comptime callee: Expr, comptime args: []const Expr) Expr {
    return comptime .{ .call = .{ .callee = ref(callee), .arguments = args } };
}
pub inline fn builtinCall(comptime name: []const u8, comptime args: []const Expr) Expr {
    return comptime .{ .builtin_call = .{ .name = name, .arguments = args } };
}
pub inline fn ifExpr(comptime cond: Expr, comptime then_val: Expr, comptime else_val: Expr) Expr {
    return comptime .{ .@"if" = ref(ControlFlow.IfExpression{
        .condition = ref(cond),
        .then_expression = ref(then_val),
        .else_expression = ref(else_val),
    }) };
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
pub fn declMem(name: []const u8, vis: Vis, decl: *const Declaration) Member {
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
pub inline fn constDecl(comptime name: []const u8, comptime typ: ?Expr, comptime val: Expr) Stmt {
    return comptime .{ .declaration = .{
        .name = name,
        .type_expression = optRef(typ),
        .value = ref(val),
    } };
}
pub inline fn retStmt(comptime value: ?Expr) Stmt {
    return comptime .{ .expression = .{ .@"return" = optRef(value) } };
}
pub inline fn setStmt(comptime target: Expr, comptime val: Expr) Stmt {
    return comptime .{ .assignment = .{ .target = target, .value = val } };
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
    return comptime .{
        .expression = .{ .@"break" = ref(Block.Jump{ .label = label, .value = val }) },
    };
}
pub inline fn contStmt(comptime label: ?[]const u8, comptime val: ?Expr) Stmt {
    return comptime .{
        .expression = .{ .@"continue" = ref(Block.Jump{ .label = label, .value = val }) },
    };
}
pub inline fn ifStmt(
    comptime cond: Expr,
    comptime then_body: Body,
    comptime else_body: ?Body,
) Stmt {
    return comptime .{ .@"if" = ref(ControlFlow.If{
        .condition = ref(cond),
        .then_body = then_body,
        .else_branch = optBranch(else_body),
    }) };
}
pub inline fn whileStmt(comptime cond: Expr, comptime body: Body, comptime else_body: ?Body) Stmt {
    return comptime .{ .@"while" = ref(ControlFlow.While{
        .condition = ref(cond),
        .body = body,
        .else_branch = optBranch(else_body),
    }) };
}
pub fn cap(name: []const u8, by_pointer: bool) ControlFlow.Capture {
    return .{ .name = name, .by_pointer = by_pointer };
}
pub fn rangeInput(start: Expr, end: ?Expr) ControlFlow.ForInput {
    return .{ .range = .{ .start = start, .end = end } };
}
pub inline fn forStmt(
    comptime inputs: []const ControlFlow.ForInput,
    comptime captures: []const ControlFlow.Capture,
    comptime body: Body,
    comptime else_body: ?Body,
) Stmt {
    return comptime .{ .@"for" = ref(ControlFlow.For{
        .inputs = inputs,
        .captures = captures,
        .body = body,
        .else_body = else_body,
    }) };
}
