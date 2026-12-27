//! Composable descriptions for Zig values and types.
//!
//! See `Expression` for ownership rules, context setup, and examples covering
//! precedence, binary and unary operators, postfix indexing/slicing/field access,
//! compound types, calls, builtins, and initializers.

const std = @import("std");
const errors = @import("errors.zig");
const AstContext = @import("AstContext.zig");
const Block = @import("Block.zig");
const ChildNodes = @import("ChildNodes.zig");
const Container = @import("Container.zig");
const ControlFlow = @import("ControlFlow.zig");
const FunctionDeclaration = @import("FunctionDeclaration.zig");
const Identifier = @import("Identifier.zig");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const EmitError = errors.EmitError;
const Emitter = AstContext.Emitter;
const NodeIndex = Ast.Node.Index;
const NodeTag = Ast.Node.Tag;
const OptNode = Ast.Node.OptionalIndex;
const ExprPrec = Expression.Precedence;
const Token = std.zig.Token;

fn comptimeRef(comptime value: anytype) *const @TypeOf(value) {
    return &struct {
        const stored: @TypeOf(value) = value;
    }.stored;
}

fn escapeComptimeId(comptime raw: []const u8) []const u8 {
    if (std.zig.isValidId(raw) and !std.zig.isPrimitive(raw) and !std.zig.isUnderscore(raw))
        return raw;
    return comptime std.fmt.comptimePrint("{f}", .{std.zig.fmtId(raw)});
}

fn hasBitRangeAlign(comptime TargetType: type) bool {
    const name = @typeName(TargetType);
    const start = std.mem.find(u8, name, "align(") orelse return false;
    const after = name[start + "align(".len ..];
    const close = std.mem.findScalar(u8, after, ')') orelse return false;
    return std.mem.findScalar(u8, after[0..close], ':') != null;
}

fn isDefaultPayload(comptime payload: anytype) bool {
    const Payload = @TypeOf(payload);
    if (@typeInfo(Payload) != .@"struct") return false;
    const info = @typeInfo(Payload).@"struct";
    for (info.field_names, info.field_types, info.field_attrs) |name, FieldType, attr| {
        const def = attr.defaultValue(FieldType) orelse return false;
        if (!std.meta.eql(@field(payload, name), def)) return false;
    }
    return true;
}

fn sentinelExpr(comptime owner: []const u8, comptime Elem: type, comptime val: Elem) Expression {
    return switch (@typeInfo(Elem)) {
        .int => Expression.int(val),
        .bool => .{ .identifier = if (val) "true" else "false" },
        .optional => if (val == null)
            .{ .identifier = "null" }
        else
            @compileError(owner ++ " supports only null optional sentinels"),
        else => @compileError(owner ++ " unsupported sentinel type: " ++ @typeName(Elem)),
    };
}

fn ReflectedType(comptime owner: []const u8, comptime TargetType: type) type {
    return struct {
        const value: Expression = reflectTypeImpl(owner, TargetType);
    };
}

/// Package-internal pure-comptime type reflector shared by `Expression.typeOf`,
/// `Expression.typeOfPtr`, and `Builder.typeOf`. Memoized per `(owner, TargetType)`.
pub fn reflectType(comptime owner: []const u8, comptime TargetType: type) Expression {
    return ReflectedType(owner, TargetType).value;
}

fn reflectTypePtr(comptime owner: []const u8, comptime TargetType: type) *const Expression {
    return &ReflectedType(owner, TargetType).value;
}

fn reflectTypeImpl(comptime owner: []const u8, comptime TargetType: type) Expression {
    if (TargetType == anyopaque) return .{ .identifier = "anyopaque" };
    return switch (@typeInfo(TargetType)) {
        .void, .bool, .noreturn, .type, .int, .float => .{ .identifier = @typeName(TargetType) },
        .optional => |info| .{ .optional_type = reflectTypePtr(owner, info.child) },
        .array => |info| .{ .array_type = .{
            .length = Expression.intPtr(info.len),
            .sentinel = if (info.sentinel()) |sent|
                comptimeRef(sentinelExpr(owner, info.child, sent))
            else
                null,
            .child_type = reflectTypePtr(owner, info.child),
        } },
        .pointer => |info| pointer_blk: {
            if (info.attrs.@"align" != null and hasBitRangeAlign(TargetType))
                @compileError(
                    owner ++ " does not support packed bit-range pointers: " ++
                        @typeName(TargetType),
                );
            const sent: ?*const Expression = if (info.sentinel_ptr != null)
                comptimeRef(sentinelExpr(owner, info.child, info.sentinel().?))
            else
                null;
            const natural = if (info.child == anyopaque) 1 else @alignOf(info.child);
            const spec: Expression.PointerType = .{
                .child_type = reflectTypePtr(owner, info.child),
                .kind = switch (info.size) {
                    .one => .single,
                    .c => .c,
                    .many => .{ .many = sent },
                    .slice => .{ .slice = sent },
                },
                .is_const = info.attrs.@"const",
                .is_volatile = info.attrs.@"volatile",
                .is_allowzero = info.size != .c and info.attrs.@"allowzero",
                .alignment = if (info.attrs.@"align") |val|
                    if (val != natural) Expression.intPtr(val) else null
                else
                    null,
                .@"addrspace" = if (info.attrs.@"addrspace") |space|
                    if (space != .generic)
                        comptimeRef(Expression{ .enum_literal = escapeComptimeId(@tagName(space)) })
                    else
                        null
                else
                    null,
            };
            break :pointer_blk .{ .pointer_type = comptimeRef(spec) };
        },
        .error_set => |info| if (info.error_names) |names| err_blk: {
            @setEvalBranchQuota(@max(1_000, names.len * 256));
            var items: [names.len][]const u8 = undefined;
            for (names, 0..) |name, idx| items[idx] = escapeComptimeId(name);
            const frozen = items;
            break :err_blk .{ .error_set_type = &frozen };
        } else .{ .identifier = "anyerror" },
        .error_union => |info| .{ .error_union_type = .{
            .error_set = reflectTypePtr(owner, info.error_set),
            .payload_type = reflectTypePtr(owner, info.payload),
        } },
        .@"fn" => |info| func_blk: {
            if (info.is_generic)
                @compileError(owner ++ " does not support generic function types");
            const ret_type = info.return_type orelse
                @compileError(owner ++ " does not support generic function return types");
            var params_buf: [info.param_types.len]FunctionDeclaration.Parameter = undefined;
            for (info.param_types, info.param_attrs, 0..) |param_type, attrs, idx| {
                params_buf[idx] = .{
                    .qualifier = if (attrs.@"noalias") .@"noalias" else .none,
                    .type_spec = .{ .explicit = reflectType(owner, param_type.?) },
                };
            }
            const frozen_params = params_buf;
            const callconv_expr: ?*const Expression = callconv_blk: {
                const conv = info.attrs.@"callconv";
                if (conv == .auto) break :callconv_blk null;
                if (std.meta.eql(conv, std.builtin.CallingConvention.c))
                    break :callconv_blk Expression.tagPtr("c");
                const tag_name = escapeComptimeId(@tagName(conv));
                const payload = @field(conv, @tagName(conv));
                if (@TypeOf(payload) == void)
                    break :callconv_blk comptimeRef(Expression{ .enum_literal = tag_name });
                if (isDefaultPayload(payload)) {
                    const empty_init: Expression.Initializer = .{};
                    const fields = [_]Expression.InitializerField{.{
                        .name = tag_name,
                        .value = .{ .initializer = &empty_init },
                    }};
                    const callconv_init: Expression.Initializer = .{
                        .entries = .{ .fields = &fields },
                    };
                    break :callconv_blk comptimeRef(Expression{ .initializer = &callconv_init });
                }
                @compileError(
                    owner ++ " unsupported calling convention (" ++
                        @tagName(conv) ++ "): non-default options",
                );
            };
            const fn_desc: FunctionDeclaration = .{
                .parameters = &frozen_params,
                .is_var_args = info.attrs.varargs,
                .calling_convention = callconv_expr,
                .return_type = reflectType(owner, ret_type),
            };
            break :func_blk .{ .function_type = comptimeRef(fn_desc) };
        },
        else => @compileError(owner ++ " does not support type: " ++ @typeName(TargetType)),
    };
}

/// Package-internal operator token and precedence table shared with `Block.CompoundAssignOperator`.
pub const binary_meta = std.enums.directEnumArray(
    Expression.BinaryOperator,
    struct { Token.Tag, ExprPrec },
    0,
    .{
        .bool_or = .{ .keyword_or, .bool_or },
        .bool_and = .{ .keyword_and, .bool_and },
        .equal_equal = .{ .equal_equal, .comparison },
        .bang_equal = .{ .bang_equal, .comparison },
        .less_than = .{ .angle_bracket_left, .comparison },
        .less_or_equal = .{ .angle_bracket_left_equal, .comparison },
        .greater_than = .{ .angle_bracket_right, .comparison },
        .greater_or_equal = .{ .angle_bracket_right_equal, .comparison },
        .bit_and = .{ .ampersand, .bitwise },
        .bit_xor = .{ .caret, .bitwise },
        .bit_or = .{ .pipe, .bitwise },
        .@"orelse" = .{ .keyword_orelse, .bitwise },
        .shl = .{ .angle_bracket_angle_bracket_left, .shift },
        .shl_sat = .{ .angle_bracket_angle_bracket_left_pipe, .shift },
        .shr = .{ .angle_bracket_angle_bracket_right, .shift },
        .add = .{ .plus, .addition },
        .sub = .{ .minus, .addition },
        .add_wrap = .{ .plus_percent, .addition },
        .sub_wrap = .{ .minus_percent, .addition },
        .add_sat = .{ .plus_pipe, .addition },
        .sub_sat = .{ .minus_pipe, .addition },
        .array_cat = .{ .plus_plus, .addition },
        .mul = .{ .asterisk, .multiplication },
        .div = .{ .slash, .multiplication },
        .mod = .{ .percent, .multiplication },
        .mul_wrap = .{ .asterisk_percent, .multiplication },
        .mul_sat = .{ .asterisk_pipe, .multiplication },
        .merge_error_sets = .{ .pipe_pipe, .multiplication },
    },
);

fn astNodeTag(operator: anytype) NodeTag {
    return switch (operator) {
        inline else => |tag| @field(NodeTag, @tagName(tag)),
    };
}

fn initTag(comptime name: []const u8, trail: bool) NodeTag {
    return if (trail) @field(NodeTag, name ++ "_comma") else @field(NodeTag, name);
}

/// Optional sub-expression framing and precedence specification for `emitOpt`.
pub const OptSpec = struct {
    prefix: []const Token.Tag = &.{},
    suffix: []const Token.Tag = &.{},
    min_prec: ExprPrec = .control_flow,
};

/// Emit `expression` framed by `spec.prefix` and `spec.suffix` when non-null; returns `.none`
/// without emitting tokens when `null`.
pub fn emitOpt(out: Emitter, expression: anytype, comptime spec: OptSpec) EmitError!OptNode {
    const value = expression orelse return .none;
    try out.syntaxList(spec.prefix);
    const expr = if (@typeInfo(@TypeOf(value)) == .pointer) value.* else value;
    const node = try emitAtPrecedence(expr, out, spec.min_prec);
    try out.syntaxList(spec.suffix);
    return node.toOptional();
}

/// Emit `keyword(expr)` when non-null, returning `.none` when `null`.
pub fn emitClause(out: Emitter, expr: anytype, comptime keyword: Token.Tag) EmitError!OptNode {
    return emitOpt(out, expr, .{ .prefix = &.{ keyword, .l_paren }, .suffix = &.{.r_paren} });
}

/// Package-internal helper emitting `expr` at `Expression.Precedence.lowest`.
pub fn emit(expr: Expression, out: Emitter) EmitError!NodeIndex {
    return emitAtPrecedence(expr, out, ExprPrec.lowest);
}

/// Package-internal helper emitting `expr` at Zig `TypeExpr` (`.type_prefix`) precedence.
pub fn emitTypeExpression(expr: Expression, out: Emitter) EmitError!NodeIndex {
    return emitAtPrecedence(expr, out, .type_prefix);
}

/// Emit an expression, wrapping it in parentheses when `needs_parens` is `true`.
/// Package-internal helper shared with `Block` and `ControlFlow`.
pub fn emitGroupedIf(expression: Expression, out: Emitter, needs_parens: bool) EmitError!NodeIndex {
    if (expression == .grouped or needs_parens) {
        const operand = if (expression == .grouped) expression.grouped.* else expression;
        const open = try out.token(.l_paren, null);
        const inner = try emit(operand, out);
        const close = try out.token(.r_paren, null);
        return out.addNode(.grouped_expression, open, .{ .node_and_token = .{ inner, close } });
    }
    return switch (expression) {
        .type_description => |desc| desc.emit_type(desc.descriptor, out.allocator, out.context),
        inline .container, .function_type => |desc| desc.emitType(out),
        .error_value => |name| {
            const main = try out.token(.keyword_error, null);
            try out.syntax(.period);
            _ = try out.token(.identifier, name);
            return out.addNode(.error_value, main, undefined);
        },
        .multiline_string_literal => |lines| {
            if (lines.len == 0) return error.InvalidAstInvariant;
            const first = try out.lineToken(.multiline_string_literal_line, "\\\\", lines[0]);
            var last = first;
            for (lines[1..]) |line|
                last = try out.lineToken(.multiline_string_literal_line, "\\\\", line);
            return out.addNode(.multiline_string_literal, first, .{
                .token_and_token = .{ first, last },
            });
        },
        inline .identifier,
        .enum_literal,
        .integer_literal,
        .float_literal,
        .string_literal,
        .char_literal,
        .unreachable_literal,
        => |text, kind| {
            const tok_tag: Token.Tag, const node_tag: NodeTag = switch (kind) {
                .integer_literal, .float_literal => .{ .number_literal, .number_literal },
                .enum_literal => .{ .identifier, .enum_literal },
                .unreachable_literal => .{ .keyword_unreachable, .unreachable_literal },
                else => .{ @field(Token.Tag, @tagName(kind)), @field(NodeTag, @tagName(kind)) },
            };
            if (kind == .enum_literal) try out.syntax(.period);
            const spelling: ?[]const u8 = if (kind == .unreachable_literal) null else text;
            return out.addNode(node_tag, try out.token(tok_tag, spelling), undefined);
        },
        .array_type => |array| {
            const open = try out.token(.l_bracket, null);
            const group_len = startsWithSinglePtr(array.length.*) or
                (array.sentinel != null and endsWithBareJump(array.length.*));
            const len = try emitGroupedIf(array.length.*, out, group_len);
            const sent = try emitSentinel(array.sentinel, out);
            try out.syntax(.r_bracket);
            const child = try emitTypeExpression(array.child_type.*, out);
            if (sent.unwrap()) |val| {
                const spec: Ast.Node.ArrayTypeSentinel = .{ .sentinel = val, .elem_type = child };
                const pair = .{ len, try out.addExtraStruct(spec) };
                return out.addNode(.array_type_sentinel, open, .{ .node_and_extra = pair });
            }
            return out.addNode(.array_type, open, .{ .node_and_node = .{ len, child } });
        },
        .pointer_type => |desc| emitPointerType(desc.*, out),
        .error_set_type => |names| {
            const main = try out.token(.keyword_error, null);
            const open = try out.token(.l_brace, null);
            for (names, 0..) |name, idx| {
                if (idx != 0) try out.syntax(.comma);
                _ = try out.token(.identifier, name);
            }
            const close = try out.token(.r_brace, null);
            return out.addNode(.error_set_decl, main, .{ .token_and_token = .{ open, close } });
        },
        .error_union_type => |err_union| {
            const lhs = try emitAtPrecedence(err_union.error_set.*, out, .suffix);
            const op_tok = try out.token(.bang, null);
            const rhs = try emitTypeExpression(err_union.payload_type.*, out);
            return out.addNode(.error_union, op_tok, .{ .node_and_node = .{ lhs, rhs } });
        },
        inline .unary, .optional_type, .@"comptime" => |payload, kind| {
            const spec: struct { Token.Tag, NodeTag, ExprPrec } = switch (kind) {
                .unary => .{ payload.operator.tokenTag(), astNodeTag(payload.operator), .prefix },
                .optional_type => .{ .question_mark, .optional_type, .type_prefix },
                .@"comptime" => .{ .keyword_comptime, .@"comptime", .control_flow },
                else => unreachable,
            };
            const op_tok = try out.token(spec[0], null);
            const operand = if (kind == .unary) payload.operand.* else payload.*;
            return out.addNode(spec[1], op_tok, .{
                .node = try emitAtPrecedence(operand, out, spec[2]),
            });
        },
        inline .binary, .@"catch" => |ops, kind| {
            const tok_tag: Token.Tag, const node_tag: NodeTag = if (kind == .@"catch")
                .{ .keyword_catch, .@"catch" }
            else
                .{ binary_meta[@backingInt(ops.operator)][0], astNodeTag(ops.operator) };
            const group_lhs = expression.binaryLeftNeedsParens(ops.left.*);
            const lhs = try emitGroupedIf(ops.left.*, out, group_lhs);
            const op_tok = try out.token(tok_tag, null);
            if (kind == .@"catch") try out.optCapture(ops.capture);
            const group_rhs = binaryRightNeedsParens(expression, ops.right.*);
            const rhs = try emitGroupedIf(ops.right.*, out, group_rhs);
            return out.addNode(node_tag, op_tok, .{ .node_and_node = .{ lhs, rhs } });
        },
        .postfix => |postfix| emitPostfix(postfix, out),
        .initializer => |init_desc| emitInitializer(init_desc.*, out),
        .call => |inv| emitCall(out, inv.callee, .l_paren, null, inv.arguments),
        .builtin_call => |inv| emitCall(out, null, .builtin, inv.name, inv.arguments),
        inline .@"if", .@"switch" => |ptr| ControlFlow.emit(ptr.*, out),
        .block => |ptr| ptr.emit(out),
        inline .@"return", .@"break", .@"continue" => |payload, kind| {
            const keyword = try out.token(@field(Token.Tag, "keyword_" ++ @tagName(kind)), null);
            const is_ret = kind == .@"return";
            var label_tok: Ast.OptionalTokenIndex = .none;
            if (!is_ret) if (payload.label) |name| {
                try out.syntax(.colon);
                label_tok = .fromToken(try out.token(.identifier, name));
            };
            const val_node = try emitOpt(out, if (is_ret) payload else payload.value, .{});
            const data: Ast.Node.Data = if (is_ret)
                .{ .opt_node = val_node }
            else
                .{ .opt_token_and_opt_node = .{ label_tok, val_node } };
            return out.addNode(@field(NodeTag, @tagName(kind)), keyword, data);
        },
        .grouped => unreachable,
    };
}

fn emitPointerType(desc: Expression.PointerType, out: Emitter) EmitError!NodeIndex {
    const main = try out.token(if (desc.kind == .single) .asterisk else .l_bracket, null);
    var sent: OptNode = .none;
    if (desc.kind != .single) {
        if (desc.kind != .slice) try out.syntax(.asterisk);
        if (desc.kind == .c) _ = try out.token(.identifier, "c");
        const sent_expr: ?*const Expression = switch (desc.kind) {
            .many, .slice => |expr| expr,
            else => null,
        };
        sent = try emitOpt(out, sent_expr, .{ .prefix = &.{.colon} });
        try out.syntax(.r_bracket);
    }
    if (desc.is_allowzero) try out.syntax(.keyword_allowzero);
    const align_node = try emitClause(out, desc.alignment, .keyword_align);
    const addrspace_node = try emitClause(out, desc.@"addrspace", .keyword_addrspace);
    if (desc.is_const) try out.syntax(.keyword_const);
    if (desc.is_volatile) try out.syntax(.keyword_volatile);
    const child = try emitTypeExpression(desc.child_type.*, out);
    if (addrspace_node != .none or (sent != .none and align_node != .none)) {
        const extra = try out.addExtraStruct(Ast.Node.PtrType{
            .sentinel = sent,
            .align_node = align_node,
            .addrspace_node = addrspace_node,
        });
        return out.addNode(.ptr_type, main, .{ .extra_and_node = .{ extra, child } });
    }
    const tag: NodeTag = if (sent == .none) .ptr_type_aligned else .ptr_type_sentinel;
    return out.addNode(tag, main, .{
        .opt_node_and_node = .{ if (sent == .none) align_node else sent, child },
    });
}

fn emitPostfix(postfix: Expression.Postfix, out: Emitter) EmitError!NodeIndex {
    const base = try emitAtPrecedence(postfix.base.*, out, .suffix);
    return switch (postfix.operation) {
        .deref => out.addNode(.deref, try out.token(.period_asterisk, null), .{ .node = base }),
        inline .unwrap_optional, .field => |payload, tag| {
            const is_field = tag == .field;
            const dot = try out.token(.period, null);
            const rhs = try out.token(
                if (is_field) .identifier else .question_mark,
                if (is_field) payload else null,
            );
            const node_tag: NodeTag = if (is_field) .field_access else .unwrap_optional;
            return out.addNode(node_tag, dot, .{ .node_and_token = .{ base, rhs } });
        },
        .index => |index_expr| {
            const open = try out.token(.l_bracket, null);
            const idx = try emit(index_expr.*, out);
            try out.syntax(.r_bracket);
            return out.addNode(.array_access, open, .{ .node_and_node = .{ base, idx } });
        },
        .slice => |slice_desc| {
            const open = try out.token(.l_bracket, null);
            const start = try emit(slice_desc.start.*, out);
            try out.syntax(.ellipsis2);
            const end_opt = try emitRangeBound(slice_desc.end, out, slice_desc.sentinel != null);
            const sent = try emitSentinel(slice_desc.sentinel, out);
            try out.syntax(.r_bracket);
            if (sent == .none and end_opt == .none)
                return out.addNode(.slice_open, open, .{ .node_and_node = .{ base, start } });
            const words: [3]u32 = @bitCast([3]OptNode{ start.toOptional(), end_opt, sent });
            const tag: NodeTag = if (sent != .none) .slice_sentinel else .slice;
            const extra = try out.addExtra(words[0..if (sent != .none) 3 else 2]);
            return out.addNode(tag, open, .{ .node_and_extra = .{ base, extra } });
        },
    };
}

fn emitInitializer(init_desc: Expression.Initializer, out: Emitter) EmitError!NodeIndex {
    const type_node = (try emitOpt(out, init_desc.type_expression, .{
        .min_prec = .type_prefix,
    })).unwrap();
    if (type_node == null) try out.syntax(.period);
    const open = try out.token(.l_brace, null);
    return switch (init_desc.entries) {
        inline else => |entries, kind| {
            const is_array = kind == .elements;
            const prefix = if (is_array) "array_init" else "struct_init";
            var children = try ChildNodes.init(out, entries.len, if (type_node != null) 1 else 2);
            for (entries, 0..) |entry, idx| {
                if (idx != 0) try out.syntax(.comma);
                if (!is_array) {
                    try out.syntax(.period);
                    _ = try out.token(.identifier, entry.name);
                    try out.syntax(.equal);
                }
                const val = if (is_array) entry else entry.value;
                children.appendAssumeCapacity(out, try emit(val, out));
            }
            const trail = init_desc.trailing_comma and entries.len != 0;
            if (trail) try out.syntax(.comma);
            try out.syntax(.r_brace);
            if (type_node) |explicit| return children.finish(
                out,
                open,
                if (entries.len == 0) .struct_init_one else initTag(prefix ++ "_one", trail),
                initTag(prefix, trail),
                .{ .lead = .{ .node = explicit, .require_single = is_array } },
            );
            const two: NodeTag = if (entries.len == 0)
                .struct_init_dot_two
            else
                initTag(prefix ++ "_dot_two", trail);
            return children.finish(out, open, two, initTag(prefix ++ "_dot", trail), .direct);
        },
    };
}

fn emitCall(
    out: Emitter,
    callee_expr: ?*const Expression,
    main_tag: Token.Tag,
    spelling: ?[]const u8,
    arguments: []const Expression,
) EmitError!NodeIndex {
    const callee = if (callee_expr) |expr| try emitAtPrecedence(expr.*, out, .suffix) else null;
    const main = try out.token(main_tag, spelling);
    if (callee == null) try out.syntax(.l_paren);
    var children = try ChildNodes.init(out, arguments.len, if (callee == null) 2 else 1);
    try children.appendCommaSeparated(out, arguments, emit);
    try out.syntax(.r_paren);
    return if (callee) |node|
        children.finish(out, main, .call_one, .call, .{ .lead = .{ .node = node } })
    else
        children.finish(out, main, .builtin_call_two, .builtin_call, .direct);
}

/// Emit an expression at `min_prec`, inserting parentheses below that tier.
/// Package-internal helper shared with `ControlFlow`.
pub fn emitAtPrecedence(expr: Expression, out: Emitter, min_prec: ExprPrec) EmitError!NodeIndex {
    return emitGroupedIf(expr, out, expr.precedence().below(min_prec));
}

/// Emit an optional upper bound immediately after `..` (in slices or `for` ranges),
/// returning `.none` when `null`, grouping dot-leading expressions so Zig's renderer
/// never merges `..` and `.` into `...`, and grouping trailing bare `break`/`continue`
/// when `before_sentinel` is `true`.
/// Package-internal helper shared with `ControlFlow`.
pub fn emitRangeBound(expression: anytype, out: Emitter, before_sentinel: bool) EmitError!OptNode {
    const value = expression orelse return .none;
    const expr = if (@typeInfo(@TypeOf(value)) == .pointer) value.* else value;
    const lead = leftmostExpr(expr);
    const dot_leading = lead != null and (lead.? == .enum_literal or lead.? == .initializer);
    const group = dot_leading or (before_sentinel and endsWithBareJump(expr));
    return (try emitGroupedIf(expr, out, group)).toOptional();
}

fn emitSentinel(sentinel: ?*const Expression, out: Emitter) EmitError!OptNode {
    const expr = sentinel orelse return .none;
    try out.syntax(.colon);
    return (try emitGroupedIf(expr.*, out, blockOrSwitchLabel(expr.*) == false)).toOptional();
}

fn binaryRightNeedsParens(self: Expression, right: Expression) bool {
    const is_unwrap = self == .@"catch" or (self == .binary and self.binary.operator == .@"orelse");
    const rhs_tier = right.precedence();
    return !(is_unwrap and rhs_tier == .control_flow) and !self.precedence().below(rhs_tier);
}

fn startsWithSinglePtr(expr: Expression) bool {
    const lead = leftmostExpr(expr) orelse return false;
    return lead == .pointer_type and lead.pointer_type.kind == .single;
}

fn endsWithBareJump(expression: Expression) bool {
    var current = expression;
    while (true) current = switch (current) {
        inline .@"break", .@"continue" => |jump| jump.value orelse return jump.label == null,
        .@"return" => |opt_val| (opt_val orelse return false).*,
        .@"comptime" => |inner| inner.*,
        .@"if" => |cond| cond.else_expression.*,
        inline .binary, .@"catch" => |ops| if (binaryRightNeedsParens(current, ops.right.*))
            return false
        else
            ops.right.*,
        else => return false,
    };
}

// Walk the unparenthesized leftmost operand chain to its leading expression,
// returning `null` when `.grouped` or parent precedence already emits `(`.
fn leftmostExpr(expression: Expression) ?Expression {
    var current = expression;
    while (true) {
        const child: *const Expression, const min_prec: ExprPrec = switch (current) {
            .grouped => return null,
            .initializer => |desc| .{ desc.type_expression orelse return current, .type_prefix },
            inline .binary, .@"catch" => |ops| {
                if (current.binaryLeftNeedsParens(ops.left.*)) return null;
                current = ops.left.*;
                continue;
            },
            .error_union_type => |payload| .{ payload.error_set, .suffix },
            .postfix => |payload| .{ payload.base, .suffix },
            .call => |payload| .{ payload.callee, .suffix },
            else => return current,
        };
        if (child.precedence().below(min_prec)) return null;
        current = child.*;
    }
}

fn blockOrSwitchLabel(expression: Expression) ?bool {
    const lead = leftmostExpr(expression) orelse return null;
    return switch (lead) {
        .block => |blk| blk.label != null,
        .@"switch" => |sw_expr| sw_expr.label != null,
        else => null,
    };
}

/// Report whether `expression`'s leading token is a labeled block (`lbl: {`) or
/// labeled switch (`lbl: switch`) that unnamed parameter syntax would misparse as `name: type`.
/// Package-internal helper shared with `FunctionDeclaration`.
pub fn startsWithLabeledBlockOrSwitch(expression: Expression) bool {
    return blockOrSwitchLabel(expression) == true;
}

/// Report whether `expression`'s leading token is `fn`, which `Ast.firstToken`
/// would merge with a preceding `inline` switch prong keyword.
/// Package-internal helper shared with `ControlFlow`.
pub fn startsWithFunctionType(expression: Expression) bool {
    return (leftmostExpr(expression) orelse return false) == .function_type;
}

/// Report whether `expression`'s leading token is a `{`, `label: {`, `switch`,
/// or `label: switch` that statement parsers would split from following syntax.
/// Package-internal helper shared with `Block`.
pub fn startsWithBlockOrSwitch(expression: Expression) bool {
    return blockOrSwitchLabel(expression) != null;
}

fn startsWithBlock(expr: Expression) bool {
    return (leftmostExpr(expr) orelse return false) == .block;
}

/// Report whether emitting `expression` bare in statement position requires
/// grouping so Zig does not split a leading block or `switch` from trailing
/// operators, suffixes, or clauses. Package-internal helper shared with `Block`.
pub fn needsStatementGrouping(expression: Expression) bool {
    return switch (expression) {
        .block, .@"switch" => false,
        .@"comptime" => |inner| inner.* != .block and startsWithBlock(inner.*),
        .@"if" => |cond| (cond.then_expression.* != .block and
            startsWithBlock(cond.then_expression.*)) or
            needsStatementGrouping(cond.else_expression.*),
        else => startsWithBlockOrSwitch(expression),
    };
}

/// Report whether emitting `expression` terminates with a block or `switch`
/// brace that must not be followed by `;` at block statement level.
/// Package-internal helper shared with `Block`.
pub fn endsWithBlock(expression: Expression) bool {
    return switch (expression) {
        .block, .@"switch" => true,
        .@"if" => |cond| endsWithBlock(cond.else_expression.*),
        .@"comptime" => |inner| inner.* == .block,
        else => false,
    };
}

/// A borrowed, acyclic description of a Zig value expression or type expression.
///
/// ## Usage
///
/// Use `const Expression = @import("zast").Expression;`.
///
/// ## Ownership and errors
///
/// This is a generator description, not an `std.zig.Ast.Node` or a generated
/// runtime value. Recursive variants point to other `Expression` values and
/// must form an acyclic graph. Children can be shared, but each occurrence emits
/// fresh syntax. Descriptions borrow their strings and children until emission
/// returns; no copying occurs before emission.
/// Emission copies spellings into an `AstContext` and allocates its nodes with the
/// supplied allocator. No description here needs its own `deinit`.
///
/// Allocating emitters may leave partial syntax on failure; discard that output.
/// Spellings and semantic validity remain the caller's responsibility; Zig
/// performs name resolution and type checking on the generated code.
///
/// ## Example setup
///
/// Examples assume the import above and:
///
/// - `AstContext = @import("zast").AstContext`.
/// - An `allocator` and `var context = try AstContext.init(allocator);`
///   (reserving node zero as `.root`).
///
/// `AstContext` contains a complete example of finalizing and rendering a tree.
///
/// ## Precedence example
///
/// Compose expressions from stable child descriptions; precedence adds the
/// parentheses needed to preserve their meaning:
///
/// ```zig
/// const literal_one: Expression = .{ .integer_literal = "1" };
/// const shift_amount: Expression = .{ .integer_literal = "4" };
/// const shifted_value: Expression = .{ .binary = .{
///     .operator = .shl,
///     .left = &literal_one,
///     .right = &shift_amount,
/// } };
/// const negative_flag: Expression = .{ .unary = .{
///     .operator = .negation,
///     .operand = &shifted_value,
/// } };
/// const expression_node = try context.emitChild(allocator, .node, negative_flag);
/// // Attach expression_node to an enclosing construct.
/// ```
///
/// ### Expected output
///
/// Expression inside a completed AST, without a semicolon:
///
/// ```zig
/// -(1 << 4)
/// ```
///
/// ## Binary and unary operators
///
/// General `.binary` and `.unary` expressions cover the operators listed in
/// `BinaryOperator` and `UnaryOperator` (excluding `catch`, which uses
/// `.@"catch"`; `orelse` is in `BinaryOperator` and `try` is in `UnaryOperator`),
/// inserting parentheses when needed to preserve precedence, associativity,
/// non-chainable comparisons, and mixed bitwise chains. With the context setup above:
///
/// ```zig
/// const Declaration = @import("zast").Declaration;
/// const left: Expression = .{ .identifier = "left" };
/// const middle: Expression = .{ .identifier = "middle" };
/// const right: Expression = .{ .identifier = "right" };
/// const difference: Expression = .{ .binary = .{
///     .operator = .sub,
///     .left = &middle,
///     .right = &right,
/// } };
/// const right_nested: Expression = .{ .binary = .{
///     .operator = .sub,
///     .left = &left,
///     .right = &difference,
/// } };
/// const masked: Expression = .{ .binary = .{
///     .operator = .bit_and,
///     .left = &left,
///     .right = &middle,
/// } };
/// const inverted: Expression = .{ .unary = .{
///     .operator = .bit_not,
///     .operand = &right,
/// } };
/// const combined: Expression = .{ .binary = .{
///     .operator = .bit_or,
///     .left = &masked,
///     .right = &inverted,
/// } };
/// const remainder: Expression = .{ .binary = .{
///     .operator = .mod,
///     .left = &left,
///     .right = &right,
/// } };
/// try context.emitChecked(allocator, Declaration{ .value = right_nested }, "difference", .public);
/// try context.emitChecked(allocator, Declaration{ .value = combined }, "combined", .public);
/// try context.emitChecked(allocator, Declaration{ .value = remainder }, "remainder", .public);
/// ```
///
/// ### Expected output
///
/// After finalizing and rendering the context:
///
/// ```zig
/// pub const difference = left - (middle - right);
/// pub const combined = (left & middle) | ~right;
/// pub const remainder = left % right;
/// ```
///
/// `.mod` always emits Zig's `%` remainder operator verbatim rather than
/// rewriting to `@mod` or `@rem`.
///
/// ## Postfix indexing, slicing, dereference, field access, and unwrap
///
/// All postfix forms live under `.postfix = .{ .base = ..., .operation = ... }`
/// (`Postfix`) and share `.suffix` precedence with `.call`, so chains stay flat
/// while lower-precedence bases group automatically. Writable forms such as
/// `.index`, `.deref`, `.field`, and chained targets (for example `data[0..2][0]`
/// or `maybe.?.*`) work in `Block.Statement.assignment`; a bare `.slice` is a
/// value expression, not directly assignable. With the context setup above
/// (assuming `row`, `start`, `end`, `ptr`, and `maybe` exist in scope):
///
/// ```zig
/// const Declaration = @import("zast").Declaration;
/// const row: Expression = .{ .identifier = "row" };
/// const index: Expression = .{ .integer_literal = "0" };
/// const start: Expression = .{ .identifier = "start" };
/// const end: Expression = .{ .identifier = "end" };
/// const ptr: Expression = .{ .identifier = "ptr" };
/// const maybe: Expression = .{ .identifier = "maybe" };
/// const element: Expression = .{ .postfix = .{
///     .base = &row,
///     .operation = .{ .index = &index },
/// } };
/// const window_slice: Expression.Postfix.Slice = .{
///     .start = &start,
///     .end = &end,
///     .sentinel = &index,
/// };
/// const window: Expression = .{ .postfix = .{
///     .base = &row,
///     .operation = .{ .slice = &window_slice },
/// } };
/// const value: Expression = .{ .postfix = .{ .base = &ptr, .operation = .deref } };
/// const unwrapped: Expression = .{ .postfix = .{
///     .base = &maybe,
///     .operation = .unwrap_optional,
/// } };
/// try context.emitChecked(allocator, Declaration{ .value = element }, "element", .public);
/// try context.emitChecked(allocator, Declaration{ .value = window }, "window", .public);
/// try context.emitChecked(allocator, Declaration{ .value = value }, "value", .public);
/// try context.emitChecked(allocator, Declaration{ .value = unwrapped }, "unwrapped", .public);
/// ```
///
/// ### Expected output
///
/// After finalizing and rendering the context:
///
/// ```zig
/// pub const element = row[0];
/// pub const window = row[start..end :0];
/// pub const value = ptr.*;
/// pub const unwrapped = maybe.?;
/// ```
///
/// ## Compound types
///
/// Compound descriptions also work as named aliases through `Declaration`.
/// `.pointer_type` borrows a `*const PointerType` to keep `Expression` compact
/// (`@sizeOf(Expression) == 40` bytes on 64-bit). With the context setup above,
/// the following emits six complete declarations:
///
/// ```zig
/// const Declaration = @import("zast").Declaration;
/// const byte_type: Expression = .{ .identifier = "u8" };
/// const length: Expression = .{ .integer_literal = "4" };
/// const zero: Expression = .{ .integer_literal = "0" };
/// const alignment: Expression = .{ .integer_literal = "1" };
/// const buffer: Expression = .{ .array_type = .{
///     .length = &length, .child_type = &byte_type, .sentinel = &zero,
/// } };
/// const raw_ptr: Expression.PointerType = .{
///     .child_type = &byte_type, .kind = .{ .many = &zero },
///     .is_allowzero = true, .alignment = &alignment,
///     .is_const = true, .is_volatile = true,
/// };
/// const raw_bytes: Expression = .{ .pointer_type = &raw_ptr };
/// const c_ptr: Expression.PointerType = .{ .child_type = &byte_type, .kind = .c };
/// const c_bytes: Expression = .{ .pointer_type = &c_ptr };
/// const text_ptr: Expression.PointerType = .{
///     .kind = .{ .slice = &zero }, .child_type = &byte_type, .is_const = true,
/// };
/// const text: Expression = .{ .pointer_type = &text_ptr };
/// const failures: Expression = .{ .error_set_type = &.{"Invalid"} };
/// const result: Expression = .{ .error_union_type = .{
///     .error_set = &failures, .payload_type = &text,
/// } };
/// try context.emitChecked(allocator, Declaration{ .value = buffer }, "Buffer", .public);
/// try context.emitChecked(allocator, Declaration{ .value = raw_bytes }, "RawBytes", .public);
/// try context.emitChecked(allocator, Declaration{ .value = c_bytes }, "CBytes", .public);
/// try context.emitChecked(allocator, Declaration{ .value = text }, "Text", .public);
/// try context.emitChecked(allocator, Declaration{ .value = failures }, "Failure", .public);
/// try context.emitChecked(allocator, Declaration{ .value = result }, "Result", .public);
/// ```
///
/// ### Expected output
///
/// After finalizing and rendering the context:
///
/// ```zig
/// pub const Buffer = [4:0]u8;
/// pub const RawBytes = [*:0]allowzero align(1) const volatile u8;
/// pub const CBytes = [*c]u8;
/// pub const Text = [:0]const u8;
/// pub const Failure = error{Invalid};
/// pub const Result = error{Invalid}![:0]const u8;
/// ```
///
/// ## Calls and builtins
///
/// Calls compose with member access and other calls. With `Declaration` and the
/// context setup above, this builds a call through an imported namespace:
///
/// ```zig
/// const standard_library: Expression = .{ .builtin_call = .{
///     .name = "@import", .arguments = &.{.{ .string_literal = "\"std\"" }},
/// } };
/// const math_namespace: Expression = .{ .postfix = .{
///     .base = &standard_library, .operation = .{ .field = "math" },
/// } };
/// const rotate_function: Expression = .{ .postfix = .{
///     .base = &math_namespace, .operation = .{ .field = "rotl" },
/// } };
/// const rotation: Expression = .{ .call = .{
///     .callee = &rotate_function,
///     .arguments = &.{
///         .{ .identifier = "u8" },
///         .{ .integer_literal = "21" },
///         .{ .integer_literal = "1" },
///     },
/// } };
/// try context.emitChecked(allocator, Declaration{ .value = rotation }, "answer", .public);
/// ```
///
/// ### Expected output
///
/// The generated declaration evaluates to 42:
///
/// ```zig
/// pub const answer = @import("std").math.rotl(u8, 21, 1);
/// ```
///
/// Emission writes the invocation; it does not call the function. Zig checks
/// names, argument counts, and types when the generated code is compiled.
///
/// ## Initializers and enum literals
///
/// Initializers compose values without declaring new types via `.initializer`
/// (borrowing a `*const Initializer`). With `Declaration` and the context setup above:
///
/// ```zig
/// const options_init: Expression.Initializer = .{ .entries = .{ .fields = &.{
///     .{ .name = "required", .value = .{ .identifier = "true" } },
/// } } };
/// const empty_init: Expression.Initializer = .{};
/// const status: Expression = .{ .enum_literal = "unknown" };
/// const values_init: Expression.Initializer = .{ .entries = .{ .elements = &.{
///     status, .{ .enum_literal = "string" },
/// } } };
/// try context.emitChecked(
///     allocator,
///     Declaration{ .value = .{ .initializer = &options_init } },
///     "options",
///     .public,
/// );
/// try context.emitChecked(
///     allocator,
///     Declaration{ .value = .{ .initializer = &empty_init } },
///     "empty",
///     .public,
/// );
/// try context.emitChecked(allocator, Declaration{ .value = status }, "status", .public);
/// try context.emitChecked(
///     allocator,
///     Declaration{ .value = .{ .initializer = &values_init } },
///     "values",
///     .public,
/// );
/// ```
///
/// ### Expected output
///
/// ```zig
/// pub const options = .{ .required = true };
/// pub const empty = .{};
/// pub const status = .unknown;
/// pub const values = .{ .unknown, .string };
/// ```
///
/// Set an initializer's `type_expression` to emit `Options{ ... }` or `[2]u8{ ... }`.
/// Named fields and positional elements cannot be mixed in one initializer.
/// Field names are syntax tokens; their values supply the child AST nodes.
///
/// ## Typed initializers
///
/// With `Declaration` and a fresh context, an explicit type selects a named
/// struct initializer or a typed array initializer. The generated file must
/// separately declare `Options`, for example `const Options = struct { required: bool };`.
///
/// ```zig
/// const options_type: Expression = .{ .identifier = "Options" };
/// const options_init: Expression.Initializer = .{
///     .type_expression = &options_type,
///     .entries = .{ .fields = &.{.{ .name = "required", .value = .{ .identifier = "true" } }} },
///     .trailing_comma = true,
/// };
/// const byte_type: Expression = .{ .identifier = "u8" };
/// const length: Expression = .{ .integer_literal = "2" };
/// const pair_type: Expression = .{ .array_type = .{
///     .length = &length, .child_type = &byte_type,
/// } };
/// const bytes_init: Expression.Initializer = .{
///     .type_expression = &pair_type,
///     .entries = .{ .elements = &.{ .{ .integer_literal = "1" }, .{ .integer_literal = "2" } } },
/// };
/// try context.emitChecked(
///     allocator,
///     Declaration{ .value = .{ .initializer = &options_init } },
///     "options",
///     .public,
/// );
/// try context.emitChecked(
///     allocator,
///     Declaration{ .value = .{ .initializer = &bytes_init } },
///     "bytes",
///     .public,
/// );
/// ```
///
/// ### Expected output
///
/// ```zig
/// pub const options = Options{
///     .required = true,
/// };
/// pub const bytes = [2]u8{ 1, 2 };
/// ```
pub const Expression = union(enum) {
    /// One nonnegative Zig integer numeral, such as `42` or `0xff`.
    /// For `-1`, use `.unary = .{ .operator = .negation, .operand = ... }`
    /// around `.integer_literal = "1"`.
    integer_literal: []const u8,
    /// One nonnegative Zig floating-point numeral, such as `1.5`, `1e-3`, or `0x1.fp+3`.
    /// For negative values such as `-1.5`, wrap `.float_literal = "1.5"` in
    /// `.unary = .{ .operator = .negation, .operand = ... }` (as `Literal.float` does).
    float_literal: []const u8,
    /// Complete quoted Zig string spelling, e.g. `.string_literal = "\"hello\""`.
    /// Contents are copied verbatim; this does not quote or escape raw text.
    string_literal: []const u8,
    /// Complete Zig character spelling, e.g. `.char_literal = "'x'"`.
    char_literal: []const u8,
    /// Non-empty slice of raw line contents emitted as `\\line` tokens.
    /// An empty slice returns `error.InvalidLiteral` under preflight `Validation`
    /// and `error.InvalidAstInvariant` if emitted unchecked.
    multiline_string_literal: []const []const u8,
    /// Error value `error.Name`; supply the identifier spelling without `error.`.
    error_value: []const u8,
    /// The `unreachable` expression literal.
    unreachable_literal: void,
    /// A variable/type identifier such as `counter` or `u32`, or an identifier
    /// AST literal such as `true`, `false`, or `null`. No name lookup is done.
    identifier: []const u8,
    /// Enum literal `.unknown` or `.string`; supply the name without its period.
    /// Escaped identifiers include their full spelling, e.g. `@"error"`.
    /// Zig resolves the target enum or tagged union from the surrounding context.
    enum_literal: []const u8,
    /// A borrowed anonymous `struct`, `union`, or `enum` type expression.
    /// Emitted via `Container.emitType` and fully inspected by `Validation` and `Builder`.
    container: *const Container,
    /// A borrowed anonymous function type `fn (params) [callconv(...)] ReturnType`.
    /// Emitted via `FunctionDeclaration.emitType` and inspected by `Validation` and `Builder`.
    function_type: *const FunctionDeclaration,
    /// An opaque borrowed custom type descriptor. Use `fromType` to bind a custom
    /// descriptor to its `emitType` method; `*const Container` and
    /// `*const FunctionDeclaration` automatically route to `.container` and
    /// `.function_type` instead.
    type_description: TypeDescription,
    /// Prefix unary expression `op operand` for any `UnaryOperator`.
    /// Operands below `.prefix` precedence are grouped automatically.
    unary: struct {
        /// Prefix unary operator emitted before `operand`.
        operator: UnaryOperator,
        /// Borrowed operand expression, grouped automatically when needed.
        operand: *const Expression,
    },
    /// `?T`, where the borrowed child expression must resolve to a type.
    optional_type: *const Expression,
    /// `[length]T` or `[length:sentinel]T`; all children are borrowed expressions.
    /// The length must resolve to a comptime integer and the sentinel to a value
    /// of the element type. Zig checks those semantics when compiling the output.
    /// For example, length `4`, sentinel `0`, and child type `u8` emit `[4:0]u8`.
    array_type: struct {
        /// Element count expression, without brackets.
        length: *const Expression,
        /// Expression resolving to the array element type.
        child_type: *const Expression,
        /// Null omits `:sentinel`; the sentinel is excluded from the length.
        sentinel: ?*const Expression = null,
    },
    /// Borrowed pointer or slice type descriptor (`*T`, `[*]T`, `[*:s]T`, `[]T`,
    /// `[:s]T`, or `[*c]T`). Boxed by pointer so `Expression` stays 40 bytes on 64-bit.
    pointer_type: *const PointerType,
    /// Borrowed complete identifier spellings, such as `&.{"Invalid", "Missing"}`.
    /// Emits `error{ Invalid, Missing }`; an empty slice emits `error{}`.
    /// Supply escaped identifiers yourself. Names are tokens, not container field nodes.
    error_set_type: []const []const u8,
    /// Explicit error union `Error!T`. Use an identifier or inline error set on
    /// the left; the payload may be any composed type. This does not emit the
    /// function-specific inferred form `!T`. Nested unions associate to the right.
    error_union_type: struct {
        /// Borrowed expression resolving to an error set.
        error_set: *const Expression,
        /// Borrowed expression resolving to the success payload type.
        payload_type: *const Expression,
    },
    /// Binary expression `left op right` for any `BinaryOperator`.
    /// Operands are grouped automatically to preserve precedence, associativity,
    /// non-chainable comparisons, and mixed bitwise chains.
    binary: struct {
        /// Binary operator emitted between `left` and `right`.
        operator: BinaryOperator,
        /// Borrowed left-hand operand expression, grouped automatically when needed.
        left: *const Expression,
        /// Borrowed right-hand operand expression, grouped automatically when needed.
        right: *const Expression,
    },
    /// Postfix access or operation (`base.*`, `base.?`, `base.field`, `base[index]`,
    /// or `base[start..end :sentinel]`). Chains at `.suffix` precedence.
    postfix: Postfix,
    /// Borrowed named-field or positional initializer (`.{ ... }` or `Type{ ... }`).
    /// Boxed by pointer so `Expression` stays 40 bytes on 64-bit.
    initializer: *const Initializer,
    /// Ordinary invocation `callee(arguments)`, including methods and functions
    /// returning types. Compose qualified callees with `.postfix = .{ .operation = .{ .field = ... } }`.
    ///
    /// The callee is grouped when required; arguments are complete expressions.
    /// For example, `.call = .{ .callee = &read_function }` emits `read()`.
    call: struct {
        /// Borrowed expression resolving to a function, such as `std.EnumArray`.
        callee: *const Expression,
        /// Borrowed arguments in source order; empty emits `()`. No trailing comma.
        arguments: []const Expression = &.{},
    },
    /// Compiler invocation such as `@import("std")`, `@This()`, or
    /// `@FieldType(Reading, "value")`. The builtin name is a token, not a callee
    /// expression.
    ///
    /// For example, `.builtin_call = .{ .name = "@This" }` emits `@This()`.
    builtin_call: struct {
        /// Complete builtin spelling including `@`; copied without validation.
        name: []const u8,
        /// Borrowed arguments in source order; empty emits `()`. No trailing comma.
        arguments: []const Expression = &.{},
    },
    /// Explicit `(expression)` even when precedence would not require grouping.
    grouped: *const Expression,
    /// Value-producing conditional `if (cond) [|val|] then_expr else [|err|] else_expr`.
    ///
    /// Both branches are required; borrows `ControlFlow.IfExpression` by pointer
    /// so ordinary `Expression` values remain compact. Emits at
    /// `Precedence.control_flow` (below `.bool_or`), grouping automatically inside
    /// operators, suffix chains, assignment targets, and type slots while keeping
    /// top-level bindings, assignment values, and `else if` chains flat.
    @"if": *const ControlFlow.IfExpression,
    /// Error-union fallback `left catch [|err|] right` at `.bitwise` precedence.
    ///
    /// Shares `orelse` grouping rules; set `capture` to emit `|name|` after `catch`.
    @"catch": struct {
        /// Error-union expression before `catch`.
        left: *const Expression,
        /// Optional error capture identifier without pipes; copied without escaping.
        capture: ?[]const u8 = null,
        /// Fallback expression (or `noreturn` jump) after `catch [|err|]`.
        right: *const Expression,
    },
    /// Compile-time expression `comptime operand` at `Precedence.control_flow`.
    @"comptime": *const Expression,
    /// Block expression `[label:] { ... }` (`.primary` when labeled, `.initializer` otherwise).
    /// Also used inside `Block.Statement.expression` for statement-position blocks.
    block: *const Block,
    /// Value-producing `[label:] switch (cond) { prongs... }` at `.primary` precedence.
    /// Also used inside `Block.Statement.expression` for statement-position `switch`.
    @"switch": *const ControlFlow.Switch,
    /// `return [expr]` as a `noreturn` expression (also used in `Block.Statement.expression`).
    @"return": ?*const Expression,
    /// `break [:label] [expr]` as a `noreturn` expression (also used in `Block.Statement.expression`).
    @"break": *const Block.Jump,
    /// `continue [:label] [expr]` as a `noreturn` expression (including labeled `switch` continue
    /// and statement-position `continue` in `Block.Statement.expression`).
    @"continue": *const Block.Jump,

    /// Type-erased custom type emitter adapter installed by `Expression.fromType`.
    pub const TypeDescription = struct {
        /// Borrowed descriptor address, retained until emission finishes.
        descriptor: *const anyopaque,
        /// Typed adapter installed by `fromType`; propagates `errors.EmitError`.
        emit_type: *const fn (*const anyopaque, Allocator, *AstContext) EmitError!NodeIndex,
    };

    /// Pointer or slice type `*T`, `[*]T`, `[*:sentinel]T`, `[]T`, `[:sentinel]T`, or `[*c]T`.
    ///
    /// Defaults preserve the single-item pointer form (`*T`). Supports `allowzero`,
    /// `align(...)`, `addrspace(...)`, `const`, and `volatile` qualifiers; packed-field
    /// bit ranges (`align(N:bit:size)`) are not supported. This describes a pointer type
    /// and does not take an address.
    pub const PointerType = struct {
        /// Borrowed expression resolving to the pointed-to or slice element type.
        child_type: *const Expression,
        /// Select the pointer or slice syntax: `.single` (`*T`), `.{ .many = sent }`
        /// (`[*]T` / `[*:s]T`), `.{ .slice = sent }` (`[]T` / `[:s]T`), or `.c` (`[*c]T`).
        kind: Kind = .single,
        /// Qualify the pointee as const; independent of `const`/`var` bindings.
        is_const: bool = false,
        /// Emit `volatile`, preserving observable accesses through the pointer.
        is_volatile: bool = false,
        /// Emit `allowzero`; zero becomes an allowed address, not an optional.
        /// Leave false for `.c`: C pointers already allow zero, and Zig rejects
        /// an explicit `allowzero` qualifier on them.
        is_allowzero: bool = false,
        /// Borrowed byte-alignment expression; null omits `align(...)`.
        alignment: ?*const Expression = null,
        /// Borrowed address-space expression; null omits `addrspace(...)`.
        @"addrspace": ?*const Expression = null,

        /// Pointer or slice multiplicity and optional sentinel expression.
        pub const Kind = union(enum) {
            /// One pointed-to value (`*T`); no sentinel.
            single,
            /// Unknown-length sequence (`[*]T` or `[*:sentinel]T`).
            many: ?*const Expression,
            /// Slice (`[]T` or `[:sentinel]T`).
            slice: ?*const Expression,
            /// C-interoperability pointer (`[*c]T`); no sentinel.
            c,
        };

        /// Single-item mutable pointer descriptor `*child`.
        pub fn single(child: *const Expression) PointerType {
            return .{ .child_type = child };
        }

        /// Single-item const pointer descriptor `*const child`.
        pub fn constSingle(child: *const Expression) PointerType {
            return .{ .child_type = child, .is_const = true };
        }

        /// Mutable slice descriptor `[]child`.
        pub fn slice(child: *const Expression) PointerType {
            return .{ .kind = .{ .slice = null }, .child_type = child };
        }

        /// Const slice descriptor `[]const child`.
        pub fn constSlice(child: *const Expression) PointerType {
            return .{ .kind = .{ .slice = null }, .child_type = child, .is_const = true };
        }
    };

    /// Postfix access or dereference applied to `base` at `.suffix` precedence.
    pub const Postfix = struct {
        /// Base expression before the postfix operator, grouped when below `.suffix`.
        base: *const Expression,
        /// Postfix operation applied to `base`.
        operation: Operation,

        /// Supported Zig postfix operations sharing `.suffix` precedence.
        pub const Operation = union(enum) {
            /// Pointer dereference `base.*` (`.period_asterisk`); valid assignment target.
            deref,
            /// Optional unwrap `base.?` (`.period` + `.question_mark`).
            unwrap_optional,
            /// Qualified member access `base.name`; supply identifier without leading `.`.
            field: []const u8,
            /// Element indexing `base[index]`, emitted at `Precedence.lowest`.
            index: *const Expression,
            /// Borrowed sub-slice bounds `base[start..end :sentinel]`.
            slice: *const Slice,
        };

        /// Bounds for `base[start..]`, `base[start..end]`, `base[start.. :sentinel]`,
        /// or `base[start..end :sentinel]`. Selects `.slice_open`, `.slice`, or
        /// `.slice_sentinel` from `end` and `sentinel`.
        pub const Slice = struct {
            /// Lower bound expression before `..`, emitted at `Precedence.lowest`.
            start: *const Expression,
            /// Optional exclusive upper bound after `..`; `null` emits an open slice.
            /// Dot-leading bounds are grouped automatically so `..` and `.` never
            /// render as `...`.
            end: ?*const Expression = null,
            /// Optional terminator expression after `:`; `null` omits `:sentinel`.
            sentinel: ?*const Expression = null,
        };
    };

    /// Named-field (`.{ .a = 1 }` / `T{ .a = 1 }`) or positional (`.{ 1, 2 }` / `[2]u8{ 1, 2 }`)
    /// value initializer. Empty lists use the same AST form for both entry kinds.
    pub const Initializer = struct {
        /// Borrowed explicit type; `null` emits the inferred form `.{ ... }`.
        type_expression: ?*const Expression = null,
        /// Ordered field assignments (`.fields`) or positional elements (`.elements`).
        /// Defaults to empty `.fields` (emitting `.{}` or `Type{}`).
        entries: Entries = .{ .fields = &.{} },
        /// Append a comma after the final entry, making Zig render multiline layout.
        /// Ignored for empty initializers; `false` keeps compact formatting.
        trailing_comma: bool = false,

        /// Initializer payload distinguishing named struct fields from positional elements.
        pub const Entries = union(enum) {
            /// Ordered `.name = value` assignments; empty emits `.{}` or `Type{}`.
            fields: []const InitializerField,
            /// Ordered positional element expressions; no field names are emitted.
            elements: []const Expression,
        };
    };

    /// Zig binary operator connecting two expressions in `Expression.binary`.
    ///
    /// Variant names match `std.zig.Ast.Node.Tag` one-to-one for the 28
    /// supported `.node_and_node` binary operators (including `orelse`;
    /// excluding `catch`, which uses `Expression.@"catch"`). Use `precedence`
    /// to inspect grouping strength.
    pub const BinaryOperator = enum {
        /// Logical OR (`left or right`).
        bool_or,
        /// Logical AND (`left and right`).
        bool_and,
        /// Equality comparison (`left == right`); non-chainable without grouping.
        equal_equal,
        /// Inequality comparison (`left != right`); non-chainable without grouping.
        bang_equal,
        /// Less-than comparison (`left < right`); non-chainable without grouping.
        less_than,
        /// Less-than-or-equal comparison (`left <= right`); non-chainable without grouping.
        less_or_equal,
        /// Greater-than comparison (`left > right`); non-chainable without grouping.
        greater_than,
        /// Greater-than-or-equal comparison (`left >= right`); non-chainable without grouping.
        greater_or_equal,
        /// Bitwise AND (`left & right`).
        bit_and,
        /// Bitwise exclusive OR (`left ^ right`).
        bit_xor,
        /// Bitwise OR (`left | right`).
        bit_or,
        /// Optional fallback (`left orelse right`).
        @"orelse",
        /// Left bit shift (`left << right`).
        shl,
        /// Saturating left bit shift (`left <<| right`).
        shl_sat,
        /// Right bit shift (`left >> right`).
        shr,
        /// Addition (`left + right`).
        add,
        /// Subtraction (`left - right`).
        sub,
        /// Wrapping addition (`left +% right`).
        add_wrap,
        /// Wrapping subtraction (`left -% right`).
        sub_wrap,
        /// Saturating addition (`left +| right`).
        add_sat,
        /// Saturating subtraction (`left -| right`).
        sub_sat,
        /// Compile-time array concatenation (`left ++ right`).
        array_cat,
        /// Multiplication (`left * right`).
        mul,
        /// Division (`left / right`).
        div,
        /// Remainder (`left % right`); emits Zig's `%` operator verbatim and never
        /// rewrites to `@mod` or `@rem`.
        mod,
        /// Wrapping multiplication (`left *% right`).
        mul_wrap,
        /// Saturating multiplication (`left *| right`).
        mul_sat,
        /// Error-set union (`ErrorA || ErrorB`).
        merge_error_sets,

        /// Return the `Precedence` tier used to group this operator's operands.
        pub fn precedence(operator: BinaryOperator) Precedence {
            return binary_meta[@backingInt(operator)][1];
        }
    };

    /// Zig value prefix unary operator applied to one expression in `Expression.unary`.
    ///
    /// Variant names match `std.zig.Ast.Node.Tag` one-to-one for the six
    /// supported value prefix unary operators, including `.@"try"` for `try`.
    pub const UnaryOperator = enum {
        /// Arithmetic negation (`-operand`).
        negation,
        /// Wrapping arithmetic negation (`-%operand`).
        negation_wrap,
        /// Boolean negation (`!operand`).
        bool_not,
        /// Bitwise NOT (`~operand`).
        bit_not,
        /// Address-of (`&operand`); the operand must be addressable in generated Zig.
        address_of,
        /// Error propagation (`try operand`).
        @"try",

        fn tokenTag(operator: UnaryOperator) Token.Tag {
            return switch (operator) {
                .negation => .minus,
                .negation_wrap => .minus_percent,
                .bool_not => .bang,
                .bit_not => .tilde,
                .address_of => .ampersand,
                .@"try" => .keyword_try,
            };
        }
    };

    /// A borrowed `.name = value` assignment inside a struct/union initializer.
    ///
    /// Unlike a container field, this has no type or default value: `value` is
    /// required. The description `.{ .name = "kind", .value = .{ .enum_literal = "string" } }`
    /// emits `.kind = .string`.
    ///
    /// The enclosing initializer supplies separators and owns no description data.
    pub const InitializerField = struct {
        /// Complete identifier spelling without a leading period; not escaped.
        name: []const u8,
        /// Expression assigned to this field; all nested descriptions are borrowed.
        value: Expression,
    };

    comptime {
        if (@sizeOf(usize) == 8) std.debug.assert(@sizeOf(Expression) <= 40);
    }

    fn checkedId(comptime kind: []const u8, comptime text: []const u8) []const u8 {
        comptime Identifier.validate(.identifier, text) catch
            @compileError("invalid Zig " ++ kind ++ ": " ++ text);
        return text;
    }

    /// Comptime-validated identifier expression (zero allocation; `@compileError` on invalid
    /// Zig identifier spelling).
    pub inline fn ident(comptime spelling: []const u8) Expression {
        return comptime .{ .identifier = checkedId("identifier spelling", spelling) };
    }

    /// Address-stable pointer to a comptime-validated identifier expression (zero allocation).
    pub inline fn identPtr(comptime spelling: []const u8) *const Expression {
        return comptime comptimeRef(ident(spelling));
    }

    /// Comptime integer literal expression (`42` or structural `-42`; zero allocation).
    pub inline fn int(comptime value: comptime_int) Expression {
        if (value >= 0)
            return comptime .{ .integer_literal = std.fmt.comptimePrint("{d}", .{value}) };
        const mag: Expression = comptime .{
            .integer_literal = std.fmt.comptimePrint("{d}", .{-value}),
        };
        return comptime .{ .unary = .{ .operator = .negation, .operand = comptimeRef(mag) } };
    }

    /// Address-stable pointer to a comptime integer literal expression (zero allocation).
    pub inline fn intPtr(comptime value: comptime_int) *const Expression {
        return comptime comptimeRef(int(value));
    }

    /// Comptime-validated enum literal `.spelling` expression (zero allocation).
    pub inline fn tag(comptime spelling: []const u8) Expression {
        return comptime .{ .enum_literal = checkedId("enum literal spelling", spelling) };
    }

    /// Address-stable pointer to a comptime-validated enum literal `.spelling` expression
    /// (zero allocation).
    pub inline fn tagPtr(comptime spelling: []const u8) *const Expression {
        return comptime comptimeRef(tag(spelling));
    }

    /// Comptime-escaped string literal expression from `raw_bytes` (zero allocation).
    pub inline fn str(comptime raw_bytes: []const u8) Expression {
        return comptime .{
            .string_literal = std.fmt.comptimePrint("\"{f}\"", .{std.zig.fmtString(raw_bytes)}),
        };
    }

    /// Address-stable pointer to a comptime-escaped string literal expression from `raw_bytes`
    /// (zero allocation).
    pub inline fn strPtr(comptime raw_bytes: []const u8) *const Expression {
        return comptime comptimeRef(str(raw_bytes));
    }

    /// Comptime-validated error value `error.spelling` expression (zero allocation).
    pub inline fn err(comptime spelling: []const u8) Expression {
        return comptime .{ .error_value = checkedId("error name", spelling) };
    }

    /// Zero-allocation `*child` pointer type expression for a comptime-known `child` pointer.
    pub inline fn ptrTo(comptime child: *const Expression) Expression {
        return comptime .{ .pointer_type = comptimeRef(PointerType.single(child)) };
    }

    /// Zero-allocation `*const child` pointer type expression for a comptime-known `child`.
    pub inline fn constPtrTo(comptime child: *const Expression) Expression {
        return comptime .{ .pointer_type = comptimeRef(PointerType.constSingle(child)) };
    }

    /// Zero-allocation `[]child` slice type expression for a comptime-known `child` pointer.
    pub inline fn sliceOf(comptime child: *const Expression) Expression {
        return comptime .{ .pointer_type = comptimeRef(PointerType.slice(child)) };
    }

    /// Zero-allocation `[]const child` slice type expression for a comptime-known `child`.
    pub inline fn constSliceOf(comptime child: *const Expression) Expression {
        return comptime .{ .pointer_type = comptimeRef(PointerType.constSlice(child)) };
    }

    /// Reflect a concrete, portable Zig type `TargetType` into a comptime `Expression` with
    /// zero runtime allocation.
    ///
    /// Supports primitives (`void`, `bool`, `noreturn`, `type`, `anyopaque`, integers, floats),
    /// optionals, arrays (with integer, `bool`, or `null`-optional sentinels), pointers and
    /// slices (`const`, `volatile`, `allowzero`, non-natural `align`, non-generic `addrspace`,
    /// sentinels, and `[*c]`), `anyerror` and explicit `error{ ... }` sets, error unions, and
    /// non-generic function types (`callconv`, `noalias`, `...` varargs).
    ///
    /// ### Ownership and errors
    ///
    /// Pure compile-time and infallible: performs no runtime allocation and returns an
    /// `Expression` whose nested pointers and slices live in static read-only storage for the
    /// lifetime of the program. Rejects named structs, enums, unions, custom opaques,
    /// `comptime_int`, `comptime_float`, generic function types, packed bit-range pointers
    /// (`*align(N:bit:size) T`), and non-default calling-convention option payloads at compile
    /// time via `@compileError`.
    ///
    /// ### Example
    ///
    /// ```zig
    /// test "Expression.typeOf reflects portable Zig types without allocation" {
    ///     const std = @import("std");
    ///     const zast = @import("zast");
    ///     const allocator = std.testing.allocator;
    ///
    ///     const slice_type = comptime zast.Expression.typeOf([]const u8);
    ///     const decl: zast.Declaration = .{ .value = slice_type };
    ///     var context = try zast.AstContext.init(allocator);
    ///     defer context.deinit(allocator);
    ///     try context.emitChecked(allocator, decl, "Bytes", .public);
    ///     const rendered = try context.finishRenderAlloc(allocator);
    ///     defer allocator.free(rendered);
    ///     try std.testing.expectEqualStrings("pub const Bytes = []const u8;\n", rendered);
    /// }
    /// ```
    ///
    /// ### Expected output
    ///
    /// ```zig
    /// pub const Bytes = []const u8;
    /// ```
    pub inline fn typeOf(comptime TargetType: type) Expression {
        return comptime reflectType("Expression.typeOf", TargetType);
    }

    /// Address-stable pointer to a comptime-reflected `Expression` for `TargetType` (zero
    /// runtime allocation, infallible).
    ///
    /// Returns an address-stable `*const Expression` for `Expression.typeOf(TargetType)`,
    /// suitable for pointer fields such as `Expression.PointerType.child_type`,
    /// `Expression.optional_type`, or `Builder` combinator operands without allocating.
    ///
    /// ### Ownership and errors
    ///
    /// Pure compile-time and infallible; the returned pointer resides in static read-only
    /// storage and requires no cleanup. Applies the same compile-time type support and
    /// `@compileError` rules as `Expression.typeOf`.
    ///
    /// ### Example
    ///
    /// With `const Expression = @import("zast").Expression;`:
    ///
    /// ```zig
    /// const bytes_ptr = comptime Expression.typeOfPtr([]const u8);
    /// const opt_bytes: Expression = .{ .optional_type = bytes_ptr };
    /// // Emits `?[]const u8` with zero runtime allocation.
    /// ```
    pub inline fn typeOfPtr(comptime TargetType: type) *const Expression {
        return comptime reflectTypePtr("Expression.typeOf", TargetType);
    }

    /// Borrow a type descriptor as an `Expression`.
    ///
    /// Automatically routes `*const Container` / `*Container` to `.container` and
    /// `*const FunctionDeclaration` / `*FunctionDeclaration` to `.function_type` so
    /// `Validation` and `Builder` inspect them as first-class graph nodes. Any other
    /// single-item pointer wraps in the opaque `.type_description` escape hatch,
    /// requiring `emitType(allocator, context) errors.EmitError!Ast.Node.Index`.
    ///
    /// ### Descriptor contract
    ///
    /// - Accepts a single-item pointer to a `Container`, `FunctionDeclaration`, or
    ///   custom type descriptor.
    /// - Custom descriptors must accept a const receiver and emit a complete type
    ///   expression, without a declaration prefix, semicolon, or root registration.
    ///
    /// ### Ownership and errors
    ///
    /// No allocation, copying, validation, or emission happens here. Keep the
    /// descriptor and its borrowed children alive until emission returns; the graph
    /// must be acyclic. Later edits through a mutable alias are observed at emission.
    /// Each occurrence emits fresh syntax; use an identifier to refer to one named type.
    /// A function pointer restores the descriptor's checked pointer type and calls
    /// `emitType`. Its validation/allocation errors propagate without translation.
    ///
    /// ### Example
    ///
    /// With the type's context setup and `Declaration` import:
    ///
    /// ```zig
    /// const Container = @import("zast").Container;
    /// const tags: Container = .{
    ///     .kind = .{ .@"enum" = .{ .backing_type = .{ .identifier = "u8" } } },
    ///     .members = &.{
    ///         .{ .field = .{ .name = "none", .value = .{ .integer_literal = "0" } } },
    ///         .{ .field = .{ .name = "text", .value = .{ .integer_literal = "1" } } },
    ///     },
    /// };
    /// const standard_library: Expression = .{ .builtin_call = .{
    ///     .name = "@import",
    ///     .arguments = &.{.{ .string_literal = "\"std\"" }},
    /// } };
    /// const array_function: Expression = .{ .postfix = .{
    ///     .base = &standard_library,
    ///     .operation = .{ .field = "EnumArray" },
    /// } };
    /// const counts: Expression = .{ .call = .{
    ///     .callee = &array_function,
    ///     .arguments = &.{ Expression.fromType(&tags), .{ .identifier = "u32" } },
    /// } };
    /// try context.emitChecked(allocator, Declaration{ .value = counts }, "Counts", .public);
    /// ```
    ///
    /// ### Expected output
    ///
    /// ```zig
    /// pub const Counts = @import("std").EnumArray(enum(u8) {
    ///     none = 0,
    ///     text = 1,
    /// }, u32);
    /// ```
    pub fn fromType(description: anytype) Expression {
        const pointer_info = @typeInfo(@TypeOf(description));
        if (pointer_info != .pointer or pointer_info.pointer.size != .one)
            @compileError("fromType expects a single-item pointer to a type descriptor");
        const Descriptor = pointer_info.pointer.child;
        const borrowed: *const Descriptor = description;
        if (Descriptor == Container) return .{ .container = borrowed };
        if (Descriptor == FunctionDeclaration) return .{ .function_type = borrowed };
        const Adapter = struct {
            fn emitType(
                erased: *const anyopaque,
                allocator: Allocator,
                context: *AstContext,
            ) EmitError!NodeIndex {
                const typed: *const Descriptor = @ptrCast(@alignCast(erased));
                return typed.emitType(allocator, context);
            }
        };
        return .{ .type_description = .{ .descriptor = borrowed, .emit_type = Adapter.emitType } };
    }

    /// Binding strength of the supported expression forms, weakest to strongest.
    /// Used internally for grouping; ordinary callers emit via `AstContext`.
    pub const Precedence = enum(u8) {
        /// Greedy value-producing control flow and prefix keywords:
        /// `if (cond) then else other`, `comptime expr`, `return`, `break`, `continue`.
        control_flow,
        /// Logical OR, `left or right`.
        bool_or,
        /// Logical AND, `left and right`.
        bool_and,
        /// Non-chainable comparisons: `==`, `!=`, `<`, `<=`, `>`, and `>=`.
        comparison,
        /// Bitwise and unwrap operators `&`, `^`, `|`, `orelse`, and `catch`;
        /// mixed left chains are grouped.
        bitwise,
        /// Bit shifts: `<<`, `<<|`, and `>>`.
        shift,
        /// Additive operators `+`, `-`, `+%`, `-%`, `+|`, `-|`, and `++`.
        addition,
        /// Multiplicative operators `*`, `/`, `%`, `*%`, `*|`, and error-set `||`.
        multiplication,
        /// Typed `T{ ... }` initializers and unlabeled `{ ... }` block expressions;
        /// grouped in prefix/type and suffix operands so braces cannot attach to a
        /// different type or escape a suffix chain.
        initializer,
        /// Value prefix operators: `-`, `-%`, `!`, `~`, `&`, and `try`.
        prefix,
        /// Type constructors and explicit error unions (`?T`, `*T`, `[]T`, `[N]T`,
        /// `E!T`, anonymous `Container`, and `FunctionDeclaration` types). Borrowed
        /// type emitters use this conservatively so a function type's return type
        /// does not consume a following member access or call.
        type_prefix,
        /// Calls and postfix operations (`.postfix`: member access, indexing,
        /// slicing, dereference, and optional unwrap), such as `read()[0].value.*.?`.
        suffix,
        /// Literals (including `\\` multiline strings, `error.Name`, `unreachable`),
        /// identifiers, inferred `.{ ... }` initializers, `error{...}`, builtins,
        /// grouped expressions, labeled blocks, and `switch` expressions.
        primary,

        /// Weakest expression precedence, used as the top-level and grouped floor.
        pub const lowest: Precedence = .control_flow;

        /// Report whether `self` binds more weakly than `other`.
        pub fn below(self: Precedence, other: Precedence) bool {
            return @backingInt(self) < @backingInt(other);
        }
    };

    /// Return the binding strength used when placing this expression in a parent.
    /// This is grouping metadata, not a check of the expression's Zig type or validity.
    pub fn precedence(expression: Expression) Precedence {
        return switch (expression) {
            .@"if", .@"comptime", .@"return", .@"break", .@"continue" => .control_flow,
            .binary => |operation| operation.operator.precedence(),
            .@"catch" => .bitwise,
            .unary => .prefix,
            .optional_type, .array_type, .pointer_type, .error_union_type => .type_prefix,
            .container, .function_type, .type_description => .type_prefix,
            .postfix, .call => .suffix,
            .block => |body| if (body.label != null) .primary else .initializer,
            .initializer => |init_expr| if (init_expr.type_expression != null)
                .initializer
            else
                .primary,
            .identifier, .enum_literal, .integer_literal, .float_literal => .primary,
            .string_literal, .grouped, .multiline_string_literal, .error_value => .primary,
            .unreachable_literal, .char_literal, .error_set_type, .builtin_call => .primary,
            .@"switch" => .primary,
        };
    }

    // Report whether `expression` ends in an unparenthesized greedy control-flow
    // form (`if`, `comptime`, `return`, `break`, `continue`) that would consume
    // a following binary operator if not grouped on the left.
    fn endsWithControlFlow(expression: Expression) bool {
        return switch (expression) {
            .@"if", .@"comptime", .@"return", .@"break", .@"continue" => true,
            .@"catch" => |operands| operands.right.precedence() == .control_flow,
            .binary => |operands| if (operands.operator == .@"orelse")
                operands.right.precedence() == .control_flow
            else
                operands.operator.precedence().below(.bitwise) and
                    operands.operator.precedence().below(operands.right.precedence()) and
                    operands.right.endsWithControlFlow(),
            else => false,
        };
    }

    // Report whether the left operand of a binary/unwrap operator needs grouping.
    fn binaryLeftNeedsParens(parent: Expression, left: Expression) bool {
        const tier = parent.precedence();
        const left_tier = left.precedence();
        const same_bitwise = switch (parent) {
            .binary => |bin_op| left == .binary and left.binary.operator == bin_op.operator,
            else => left == .@"catch",
        };
        const group_same = tier == .comparison or (tier == .bitwise and !same_bitwise);
        return left_tier.below(tier) or
            (left_tier == tier and group_same) or
            left.endsWithControlFlow();
    }
};
