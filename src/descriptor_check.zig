//! Package-internal structural and leaf descriptor checks shared by emitters, `Builder`, and
//! `Validation`.
//!
//! Centralizes the structural rules for structs, unions, enums, declarations,
//! tests, function headers and parameters, control-flow branches/`for` headers,
//! and concrete leaf token spellings using an optional fixed-capacity `FailPath`
//! so raw emitters pass `null` with zero diagnostic overhead while preflight
//! graph validation records exact paths and details.

const std = @import("std");
const errors = @import("errors.zig");
const token_check = @import("token_check.zig");
const Block = @import("Block.zig");
const Container = @import("Container.zig");
const ControlFlow = @import("ControlFlow.zig");
const Declaration = @import("Declaration.zig");
const Expression = @import("Expression.zig").Expression;
const Field = @import("Field.zig");
const FunctionDeclaration = @import("FunctionDeclaration.zig");
const Identifier = @import("Identifier.zig");
const Literal = @import("Literal.zig");

const DescError = errors.DescriptorError;
const ContainerValError = DescError || errors.ValidationError;
const ForError = DescError || errors.IndexError;
const LeafError = errors.IdentifierError || errors.LiteralError;
const Param = FunctionDeclaration.Parameter;
const SwitchProng = ControlFlow.SwitchProng;
const Test = Declaration.Test;

/// One step along a descriptor graph path formatted by `Validation`.
pub const Segment = union(enum) {
    named: struct { []const u8, []const u8 },
    indexed: struct { []const u8, usize },
    slot: []const u8,

    /// Format this segment for human-readable diagnostic paths via `{f}`.
    pub fn format(self: Segment, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .named => |pair| try writer.print("{s}(\"{f}\")", .{
                pair[0], std.zig.fmtString(pair[1]),
            }),
            .indexed => |pair| try writer.print("{s}[{d}]", .{ pair[0], pair[1] }),
            .slot => |name| try writer.writeAll(name),
        }
    }
};

/// Identity key for a borrowed descriptor pointer or slice in graph walks.
pub const NodeKey = struct {
    type_key: usize,
    addr: usize,
    len: usize,

    fn marker(comptime KeyType: type, comptime tag: anytype) usize {
        _ = .{ KeyType, tag };
        return @intFromPtr(&struct {
            var byte: u8 = 0;
        }.byte);
    }

    /// Unmanaged hash map keyed by `NodeKey` using fast pointer-oriented hashing.
    pub fn Map(comptime Value: type) type {
        const Ctx = struct {
            pub fn hash(_: @This(), key: NodeKey) u64 {
                const mixed = (@as(u64, key.addr) *% 0x9e3779b97f4a7c15) ^
                    (@as(u64, key.type_key) *% 0xbf58476d1ce4e5b9) ^
                    (@as(u64, key.len) *% 0x94d049bb133111eb);
                return mixed ^ (mixed >> 31);
            }
            pub fn eql(_: @This(), lhs: NodeKey, rhs: NodeKey) bool {
                return lhs.addr == rhs.addr and lhs.type_key == rhs.type_key and lhs.len == rhs.len;
            }
        };
        return std.HashMapUnmanaged(NodeKey, Value, Ctx, std.hash_map.default_max_load_percentage);
    }

    /// Build a unique `NodeKey` from any single-item pointer or slice.
    pub fn fromPtr(ptr: anytype) NodeKey {
        return ofTagged(ptr, .default);
    }

    /// Build a role-tagged `NodeKey` so the same pointer visited in distinct
    /// semantic roles (such as a named function vs. a function type) does not
    /// share memoization entries.
    pub fn ofTagged(ptr: anytype, comptime tag: enum { default, fn_type }) NodeKey {
        const info = @typeInfo(@TypeOf(ptr)).pointer;
        const is_slice = info.size == .slice;
        return .{
            .type_key = marker(if (is_slice) []const info.child else *const info.child, tag),
            .addr = if (is_slice) @intFromPtr(ptr.ptr) else @intFromPtr(ptr),
            .len = if (is_slice) ptr.len else 0,
        };
    }
};

/// Semantic role of a Zig name checked during descriptor validation.
pub const NameRole = enum { identifier, builtin, binding, capture, parameter };

/// Return whether `spelling` is bare `"_"` or an escaped identifier (such as `@"\x5f"` or
/// `@"\u{5f}"`) that Zig `0.17.0`'s `Ast.Render` unquotes into bare `"_"`.
///
/// Literal `@"_"` returns `false` because `Ast.Render` preserves it quoted.
pub fn isRenderedUnderscore(spelling: []const u8) bool {
    return std.zig.isUnderscore(spelling) or (spelling.len > 4 and
        spelling[0] == '@' and spelling[1] == '"' and
        token_check.checkQuoted(spelling[1..], true, .{ .equals = "_" }));
}

/// Validate a Zig identifier or builtin spelling according to its semantic `role`.
pub fn validateNameRole(role: NameRole, spelling: []const u8) errors.IdentifierError!void {
    if (role == .builtin) return Identifier.validate(.builtin, spelling);
    try Identifier.validate(.identifier, spelling);
    if ((role == .binding and isRenderedUnderscore(spelling)) or
        (role != .identifier and std.zig.isPrimitive(spelling)))
        return error.InvalidIdentifier;
}

/// Validate a `ControlFlow.Capture` spelling and reject pointer captures on discard (`|*_ |`).
pub fn capture(cap: ControlFlow.Capture) errors.IdentifierError!void {
    try validateNameRole(.capture, cap.name);
    if (cap.by_pointer and isRenderedUnderscore(cap.name)) return error.InvalidIdentifier;
}

/// Map a descriptor struct's string field name to its `NameRole` at compile time.
pub fn stringFieldRole(comptime ParentType: type, comptime field_name: []const u8) NameRole {
    if (std.mem.eql(u8, field_name, "label")) return .binding;
    if (std.mem.eql(u8, field_name, "else_capture") or std.mem.eql(u8, field_name, "capture"))
        return .capture;
    if (std.mem.eql(u8, field_name, "name")) return switch (ParentType) {
        ControlFlow.Capture => .capture,
        FunctionDeclaration.Parameter => .parameter,
        Field, Expression.InitializerField => .identifier,
        @FieldType(Expression, "builtin_call") => .builtin,
        Declaration.Local,
        @FieldType(Container.Member, "function"),
        @FieldType(Container.Member, "declaration"),
        => .binding,
        else => @compileError("unhandled name field on " ++ @typeName(ParentType)),
    };
    @compileError("unhandled string field " ++ field_name ++ " on " ++ @typeName(ParentType));
}

/// Fixed-capacity diagnostic path suffix populated on failure when requested by `Validation`.
///
/// Raw emitters pass `null` to pay zero diagnostic path overhead; every check produces at most
/// two path segments (for example `member("x") -> parameters[0]`).
pub const FailPath = struct {
    items: [2]Segment = undefined,
    len: u8 = 0,

    /// Return the populated failure path segments in root-to-leaf order.
    pub fn slice(self: *const FailPath) []const Segment {
        return self.items[0..self.len];
    }
};

/// Format a named path segment when `name` is non-empty, or an indexed segment otherwise.
pub fn namedOrIndexed(
    comptime named: []const u8,
    comptime indexed: []const u8,
    name: []const u8,
    index: usize,
) Segment {
    if (name.len != 0) return .{ .named = .{ named, name } };
    return .{ .indexed = .{ indexed, index } };
}

fn failSeg(out: ?*FailPath, seg: Segment, err: anytype) @TypeOf(err) {
    @branchHint(.cold);
    if (out) |path| path.* = .{ .items = .{ seg, undefined }, .len = 1 };
    return err;
}

fn failSlot(out: ?*FailPath, slot: []const u8, err: anytype) @TypeOf(err) {
    return failSeg(out, .{ .slot = slot }, err);
}

fn failIdx(out: ?*FailPath, kind: []const u8, index: usize, err: anytype) @TypeOf(err) {
    return failSeg(out, .{ .indexed = .{ kind, index } }, err);
}

fn withPrefix(out: ?*FailPath, seg: Segment, res: anytype) @TypeOf(res) {
    return res catch |err| {
        @branchHint(.cold);
        if (out) |path| {
            std.debug.assert(path.len < path.items.len);
            if (path.len > 0) path.items[1] = path.items[0];
            path.items[0] = seg;
            path.len += 1;
        }
        return err;
    };
}

/// Validate an optional doc-comment text payload against Zig line-text byte rules.
pub fn docComment(text: ?[]const u8) errors.LiteralError!void {
    if (text) |content| if (!token_check.validateLineText(content, .doc_comment))
        return error.InvalidLiteral;
}

/// Validate a global `Declaration`'s qualifiers and initializer rules.
pub fn declaration(decl: Declaration, out: ?*FailPath) DescError!void {
    if (decl.is_threadlocal and decl.kind != .variable)
        return failSlot(out, "is_threadlocal", error.InvalidDeclaration);
    if ((decl.modifier == .@"extern") == (decl.value != null))
        return failSlot(out, "value", error.InvalidDeclaration);
    if (decl.modifier == .@"extern" and decl.type_expression == null)
        return failSlot(out, "type_expression", error.InvalidDeclaration);
}

/// Validate a `Declaration.Local`'s `comptime` and required-initializer rules.
pub fn localDeclaration(local: Declaration.Local, out: ?*FailPath) DescError!void {
    if (local.is_comptime and local.kind != .variable)
        return failSlot(out, "is_comptime", error.InvalidComptimeDeclaration);
    if (local.value == null) return failSlot(out, "value", error.InvalidDeclaration);
}

/// Validate a `Declaration.Test` descriptor (test blocks cannot be labeled).
pub fn testDeclaration(test_decl: Test, out: ?*FailPath) DescError!void {
    if (test_decl.body.label != null) return failSlot(out, "body.label", error.InvalidDeclaration);
}

/// Validate container header rules, field types/qualifiers/contiguity, and member declarations.
pub fn container(
    desc: Container,
    comptime check_enum_types: bool,
    out: ?*FailPath,
) (if (check_enum_types) ContainerValError else DescError)!void {
    switch (desc.kind) {
        .@"struct" => |info| if (info.backing_type != null and info.layout != .@"packed")
            return failSlot(out, "backing_type", error.UnexpectedBackingType),
        .@"enum" => |info| if (info.backing_type == null and info.non_exhaustive)
            return failSlot(out, "non_exhaustive", error.MissingBackingType),
        .@"union" => {},
    }
    const enum_info = if (desc.kind == .@"enum") desc.kind.@"enum" else null;
    const need_type = desc.kind == .@"struct" or
        (desc.kind == .@"union" and desc.kind.@"union" == .untagged);
    const layout = if (desc.kind == .@"struct") desc.kind.@"struct".layout else null;
    var fields_seen = false;
    var fields_ended = false;
    var wildcard_seen = false;
    for (desc.members, 0..) |member, index| {
        if (member != .field and fields_seen) fields_ended = true;
        switch (member) {
            .field => |field| {
                const field_seg = namedOrIndexed("field", "fields", field.name, index);
                if (need_type and field.type_expression == null)
                    return failSeg(out, field_seg, error.MissingFieldType);
                const bad_comptime = field.is_comptime and
                    (layout != .automatic or field.value == null);
                const bad_align = field.alignment != null and (enum_info != null or
                    layout == .@"packed" or field.type_expression == null);
                const bad_union_val = desc.kind == .@"union" and
                    desc.kind.@"union" != .backing_type and field.value != null;
                if (bad_comptime or bad_align or bad_union_val)
                    return failSeg(out, field_seg, error.InvalidFieldQualifier);
                if (fields_ended) return failIdx(out, "members", index, error.NonContiguousFields);
                if (enum_info) |info| {
                    const is_wildcard = isRenderedUnderscore(field.name);
                    if (info.backing_type == null and (field.value != null or is_wildcard))
                        return failIdx(out, "fields", index, error.MissingBackingType);
                    if (wildcard_seen) return failSeg(out, field_seg, error.InvalidDeclaration);
                    if (is_wildcard) {
                        if (field.value != null)
                            return failSeg(out, field_seg, error.InvalidFieldQualifier);
                        if (info.non_exhaustive)
                            return failSeg(out, field_seg, error.InvalidDeclaration);
                        wildcard_seen = true;
                    }
                    if (comptime check_enum_types) if (field.type_expression != null)
                        return failIdx(out, "fields", index, error.UnexpectedEnumFieldType);
                }
                fields_seen = true;
            },
            .@"test" => |item| try withPrefix(
                out,
                .{ .indexed = .{ "members", index } },
                testDeclaration(item, out),
            ),
            inline .declaration, .function => |entry, member_tag| {
                const seg = namedOrIndexed("member", "members", entry.name, index);
                if (member_tag == .declaration) {
                    const res = declaration(entry.declaration.*, out);
                    try withPrefix(out, seg, res);
                } else {
                    try withPrefix(out, seg, functionHeader(entry.declaration, true, out));
                    const params_res = functionParams(entry.declaration.parameters, true, out);
                    _ = try withPrefix(out, seg, params_res);
                }
            },
        }
    }
    if (enum_info) |info| if (info.non_exhaustive and fields_ended)
        return failSlot(out, "non_exhaustive", error.NonContiguousFields);
}

/// Validate a function's `modifier`, prototype clauses, and `extern` body compatibility.
pub fn functionHeader(
    func: *const FunctionDeclaration,
    is_named: bool,
    out: ?*FailPath,
) DescError!void {
    const mod_err = error.InvalidFunctionModifier;
    if (!is_named) inline for (.{
        "doc_comment", "modifier", "alignment", "addrspace", "linksection",
    }) |field_name| {
        const val = @field(func.*, field_name);
        if (if (comptime std.mem.eql(u8, field_name, "modifier")) val != .none else val != null)
            return failSlot(out, field_name, mod_err);
    };
    if ((!is_named or func.modifier == .@"extern") and func.inferred_error_set)
        return failSlot(out, "inferred_error_set", mod_err);
    if (func.modifier == .@"inline" and func.calling_convention != null)
        return failSlot(out, "calling_convention", mod_err);
    if (func.modifier == .@"extern" and (func.body.statements.len != 0 or func.body.label != null))
        return failSlot(out, "body", error.UnexpectedFunctionBody);
    if (is_named and func.body.label != null)
        return failSlot(out, "body.label", error.InvalidDeclaration);
}

/// Validate a non-null `extern` library string literal payload on `modifier` (must be a single
/// Zig string literal token whose decoded bytes are non-empty and NUL-free).
pub fn externLibrary(modifier: anytype) errors.LiteralError!void {
    const bytes = switch (modifier) {
        .@"extern" => |maybe_lib| maybe_lib orelse return,
        else => return,
    };
    if (!token_check.checkQuoted(bytes, true, .validate)) return error.InvalidLiteral;
}

/// Validate function parameter name requirements and return the count of explicitly typed params.
pub fn functionParams(
    params: []const Param,
    require_name: bool,
    out: ?*FailPath,
) DescError!usize {
    var typed_count: usize = 0;
    for (params, 0..) |param, index| {
        if (require_name and param.name == null)
            return failIdx(out, "parameters", index, error.MissingParameterName);
        if (param.type_spec == .explicit) typed_count += 1;
    }
    return typed_count;
}

/// Validate a control-flow branch body against Zig and `zast` branch-statement rules.
pub fn branchStatement(body: ControlFlow.Body, allow_control_flow: bool) DescError!void {
    if (body != .statement) return;
    const invalid = switch (body.statement.*) {
        .declaration, .@"defer", .@"errdefer", .comment => true,
        .@"if", .@"for", .@"while", .@"comptime" => !allow_control_flow,
        .expression, .assignment => false,
    };
    if (invalid) return error.InvalidBranchStatement;
}

/// Validate header bounds (for `ControlFlow.For`) and primary/`else` branch statements for
/// `ControlFlow.If`, `ControlFlow.While`, or `ControlFlow.For`.
pub fn controlFlow(
    stmt: anytype,
    out: ?*FailPath,
) (if (@TypeOf(stmt) == ControlFlow.For) ForError else DescError)!void {
    const StmtType = @TypeOf(stmt);
    const prefix = switch (StmtType) {
        ControlFlow.If => "if",
        ControlFlow.While => "while",
        ControlFlow.For => "for",
        else => @compileError("unsupported controlFlow type: " ++ @typeName(StmtType)),
    };
    if (StmtType == ControlFlow.For) {
        if (stmt.inputs.len == 0) return failSlot(out, "for.inputs", error.EmptyForInputs);
        if (stmt.captures.len != stmt.inputs.len)
            return failSlot(out, "for.captures", error.CaptureCountMismatch);
        if (stmt.inputs.len > std.math.maxInt(u31))
            return failSlot(out, "for.inputs", error.IndexOverflow);
    }
    const body_slot = if (StmtType == ControlFlow.If) "then_body" else "body";
    const body = if (StmtType == ControlFlow.If) stmt.then_body else stmt.body;
    const else_body: ?ControlFlow.Body = if (StmtType == ControlFlow.For)
        stmt.else_body
    else if (stmt.else_branch) |branch| branch.body else null;
    try withPrefix(out, .{ .slot = prefix ++ "." ++ body_slot }, branchStatement(body, false));
    if (else_body) |fallback|
        try withPrefix(out, .{ .slot = prefix ++ ".else_body" }, branchStatement(fallback, true));
}

/// Validate all `switch` prongs' `items` slices and target bodies.
pub fn switchProngs(prongs: []const SwitchProng, out: ?*FailPath) DescError!void {
    for (prongs, 0..) |prong, index| {
        const seg: Segment = .{ .indexed = .{ "prongs", index } };
        if (prong.items) |items|
            if (items.len == 0) return failSeg(out, seg, error.InvalidSwitchProng);
        try withPrefix(out, seg, branchStatement(prong.body, false));
    }
}

/// Validate leaf token spelling(s) of an `Expression` value without allocation.
pub fn exprLeaf(expr: Expression, out: ?*FailPath) LeafError!void {
    switch (expr) {
        .integer_literal, .float_literal, .string_literal, .char_literal => |text| try Literal
            .validate(
            switch (expr) {
                .integer_literal => .integer,
                .float_literal => .float,
                .string_literal => .string,
                else => .char,
            },
            text,
        ),
        .identifier, .enum_literal, .error_value => |text| try Identifier.validate(
            .identifier,
            text,
        ),
        .multiline_string_literal => |lines| {
            if (lines.len == 0) return error.InvalidLiteral;
            for (lines, 0..) |line, index| if (!token_check.validateLineText(line, .multiline_line))
                return failIdx(out, "multiline_string_literal", index, error.InvalidLiteral);
        },
        .error_set_type => |names| for (names, 0..) |err_name, index|
            Identifier.validate(.identifier, err_name) catch |err|
                return failIdx(out, "error_set", index, err),
        else => {},
    }
}

/// Validate a `Declaration.Test.Name` union value without allocation.
pub fn testName(name: Test.Name, out: ?*FailPath) LeafError!void {
    const check_res = switch (name) {
        .none => return,
        .string => |text| if (token_check.checkQuoted(text, true, .validate))
            return
        else
            error.InvalidLiteral,
        .identifier => |ident| validateNameRole(.binding, ident),
    };
    check_res catch |err| return failSlot(out, "name", err);
}
