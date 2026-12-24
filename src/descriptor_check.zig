//! Package-internal structural descriptor checks shared by emitters, `Builder`, and `Validation`.
//!
//! Centralizes the structural rules for enums, unions, structs, function
//! headers and parameters, pointer qualifiers, and control-flow branches/`for`
//! headers using a sink abstraction so raw emitters pay zero diagnostic
//! overhead while preflight graph validation records exact paths and details.

const std = @import("std");
const errors = @import("errors.zig");
const token_check = @import("token_check.zig");
const Block = @import("Block.zig");
const ControlFlow = @import("ControlFlow.zig");
const Declaration = @import("Declaration.zig");
const Expression = @import("Expression.zig").Expression;
const Field = @import("Field.zig");
const FunctionDeclaration = @import("FunctionDeclaration.zig");
const Identifier = @import("Identifier.zig");
const StructDeclaration = @import("StructDeclaration.zig");
const UnionDeclaration = @import("UnionDeclaration.zig");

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

fn typeKey(comptime Child: type, comptime is_slice: bool) usize {
    const Marker = struct {
        comptime {
            _ = Child;
            _ = is_slice;
        }
        var byte: u8 = 0;
    };
    return @intFromPtr(&Marker.byte);
}

/// Identity key for a borrowed descriptor pointer or slice in graph walks.
pub const NodeKey = struct {
    type_key: usize,
    addr: usize,
    len: usize,

    /// Build a unique `NodeKey` from any single-item pointer or slice.
    pub fn of(ptr: anytype) NodeKey {
        const info = @typeInfo(@TypeOf(ptr)).pointer;
        const is_slice = info.size == .slice;
        return .{
            .type_key = typeKey(info.child, is_slice),
            .addr = if (is_slice) @intFromPtr(ptr.ptr) else @intFromPtr(ptr),
            .len = if (is_slice) ptr.len else 0,
        };
    }
};

/// Semantic role of a Zig name checked during descriptor validation.
pub const NameRole = enum { identifier, builtin, binding, capture, parameter };

/// Reject an empty raw name or one containing an embedded NUL byte.
pub fn validateRawName(raw_name: []const u8) errors.IdentifierError!void {
    if (raw_name.len == 0) return error.EmptyIdentifier;
    if (std.mem.findScalar(u8, raw_name, 0) != null) return error.InvalidIdentifier;
}

/// Validate a Zig identifier or builtin spelling according to its semantic `role`.
pub fn validateNameRole(role: NameRole, spelling: []const u8) errors.IdentifierError!void {
    if (role == .builtin) return Identifier.validateBuiltin(spelling);
    try Identifier.validate(spelling);
    const disallowed = switch (role) {
        .binding => std.zig.isUnderscore(spelling) or std.zig.isPrimitive(spelling),
        .capture, .parameter => std.zig.isPrimitive(spelling),
        .identifier, .builtin => false,
    };
    if (disallowed) return error.InvalidIdentifier;
}

/// Map a descriptor struct's string field name to its `NameRole` at compile time.
pub fn stringFieldRole(comptime ParentType: type, comptime field_name: []const u8) NameRole {
    if (std.mem.eql(u8, field_name, "label")) return .binding;
    if (std.mem.eql(u8, field_name, "else_capture") or std.mem.eql(u8, field_name, "capture")) {
        return .capture;
    }
    if (std.mem.eql(u8, field_name, "backing_type")) return .identifier;
    if (std.mem.eql(u8, field_name, "name")) return switch (ParentType) {
        ControlFlow.Capture => .capture,
        FunctionDeclaration.Parameter => .parameter,
        Field, Expression.InitializerField, @FieldType(Expression, "field_access") => .identifier,
        @FieldType(Expression, "builtin_call") => .builtin,
        @FieldType(Block.Statement, "declaration"),
        @FieldType(StructDeclaration.Member, "function"),
        @FieldType(StructDeclaration.Member, "declaration"),
        => .binding,
        else => @compileError("unhandled name field on " ++ @typeName(ParentType)),
    };
    @compileError("unhandled string field " ++ field_name ++ " on " ++ @typeName(ParentType));
}

/// Zero-overhead diagnostic sink used by raw emitters to return narrow domain errors.
pub const FastSink = struct {
    pub const Error = error{};
    pub inline fn fail(_: FastSink, _: []const Segment, err: anytype) @TypeOf(err) {
        return err;
    }
};

/// Shared `FastSink` value for raw emitters.
pub const fast_sink: FastSink = .{};

/// Narrow return error set for `FastSink`, or `Sink.Error` for diagnostic-recording sinks.
pub fn SinkError(comptime Sink: type, comptime DomainError: type) type {
    if (Sink == FastSink) return DomainError;
    const Impl = if (@typeInfo(Sink) == .pointer) @typeInfo(Sink).pointer.child else Sink;
    return Impl.Error;
}

fn PrefixedSink(comptime Inner: type) type {
    const Impl = if (@typeInfo(Inner) == .pointer) @typeInfo(Inner).pointer.child else Inner;
    return struct {
        pub const Error = Impl.Error;
        inner: Inner,
        prefix: Segment,

        pub fn fail(self: @This(), segs: []const Segment, err: anytype) Impl.Error {
            var path_buf: [4]Segment = undefined;
            path_buf[0] = self.prefix;
            @memcpy(path_buf[1 .. 1 + segs.len], segs);
            return self.inner.fail(path_buf[0 .. 1 + segs.len], err);
        }
    };
}

/// Wrap `sink` so any failure prepends `prefix` to its diagnostic path (no-op for `FastSink`).
pub fn prefixSink(
    sink: anytype,
    prefix: Segment,
) if (@TypeOf(sink) == FastSink) FastSink else PrefixedSink(@TypeOf(sink)) {
    return if (@TypeOf(sink) == FastSink) .{} else .{ .inner = sink, .prefix = prefix };
}

/// Format a field path segment by name when non-empty, or by positional index otherwise.
pub fn fieldSegment(name: []const u8, index: usize) Segment {
    return if (name.len != 0) .{ .named = .{ "field", name } } else .{
        .indexed = .{ "fields", index },
    };
}

/// Format a struct member path segment by name when non-empty, or by positional index otherwise.
pub fn memberSegment(name: []const u8, index: usize) Segment {
    return if (name.len != 0) .{ .named = .{ "member", name } } else .{
        .indexed = .{ "members", index },
    };
}

inline fn failSlot(
    sink: anytype,
    comptime slot: []const u8,
    err: anytype,
) SinkError(@TypeOf(sink), @TypeOf(err)) {
    return sink.fail(&.{.{ .slot = slot }}, err);
}

/// Validate `Declaration.is_comptime`: only private local `.variable` bindings
/// may emit `comptime var` in Zig.
pub fn comptimeDeclaration(
    declaration: Declaration,
    allow_local_comptime: bool,
    visibility: Declaration.Visibility,
    sink: anytype,
) SinkError(@TypeOf(sink), errors.DeclarationError)!void {
    if (!declaration.is_comptime) return;
    if (!allow_local_comptime or declaration.kind != .variable or visibility != .private) {
        return failSlot(sink, "is_comptime", error.InvalidComptimeDeclaration);
    }
}

/// Reject inferred enums using `non_exhaustive` or explicit field values/`_`.
pub fn enumBacking(
    backing_type: ?[]const u8,
    non_exhaustive: bool,
    fields: []const Field,
    sink: anytype,
) SinkError(@TypeOf(sink), errors.EnumError)!void {
    if (backing_type != null) return;
    if (non_exhaustive) return failSlot(sink, "non_exhaustive", error.MissingBackingType);
    for (fields, 0..) |field, index| {
        if (field.value != null or std.mem.eql(u8, field.name, "_")) {
            return sink.fail(&.{.{ .indexed = .{ "fields", index } }}, error.MissingBackingType);
        }
    }
}

/// Reject a non-null `type_expression` on an enum field.
pub fn enumFieldType(
    field: Field,
    index: usize,
    sink: anytype,
) SinkError(@TypeOf(sink), errors.ValidationError)!void {
    if (field.type_expression != null) {
        return sink.fail(&.{.{ .indexed = .{ "fields", index } }}, error.UnexpectedEnumFieldType);
    }
}

/// Reject any field missing `type_expression` in an untagged union.
pub fn untaggedUnionField(
    tag_type: UnionDeclaration.TagType,
    fields: []const Field,
    sink: anytype,
) SinkError(@TypeOf(sink), errors.UnionError)!void {
    if (tag_type != .untagged) return;
    for (fields, 0..) |field, index| {
        if (field.type_expression == null) {
            return sink.fail(&.{fieldSegment(field.name, index)}, error.MissingFieldType);
        }
    }
}

/// Reject a struct `backing_type` unless `layout == .@"packed"`.
pub fn structBacking(
    layout: StructDeclaration.Layout,
    has_backing: bool,
    sink: anytype,
) SinkError(@TypeOf(sink), errors.StructError)!void {
    if (has_backing and layout != .@"packed") {
        return failSlot(sink, "backing_type", error.UnexpectedBackingType);
    }
}

/// Check struct field types, field contiguity, and method headers/parameters in order.
pub fn structMembers(
    members: []const StructDeclaration.Member,
    sink: anytype,
) SinkError(@TypeOf(sink), errors.StructError)!void {
    var fields_seen = false;
    var fields_ended = false;
    for (members, 0..) |member, index| switch (member) {
        .field => |field| {
            if (field.type_expression == null) {
                return sink.fail(&.{fieldSegment(field.name, index)}, error.MissingFieldType);
            }
            if (fields_ended) {
                return sink.fail(
                    &.{.{ .indexed = .{ "members", index } }},
                    error.NonContiguousFields,
                );
            }
            fields_seen = true;
        },
        .declaration => |entry| {
            if (fields_seen) fields_ended = true;
            try comptimeDeclaration(
                entry.declaration,
                false,
                entry.visibility,
                prefixSink(sink, memberSegment(entry.name, index)),
            );
        },
        .function => |entry| {
            if (fields_seen) fields_ended = true;
            const sub = prefixSink(sink, memberSegment(entry.name, index));
            try functionHeader(entry.declaration, true, sub);
            for (entry.declaration.parameters, 0..) |param, param_index| {
                const param_sink = prefixSink(sub, .{ .indexed = .{ "parameters", param_index } });
                try parameter(param, true, param_sink);
            }
        },
    };
}

/// Validate a function's `modifier`, prototype clauses, and `extern` body compatibility.
pub fn functionHeader(
    func: *const FunctionDeclaration,
    is_named: bool,
    sink: anytype,
) SinkError(@TypeOf(sink), errors.FunctionError)!void {
    const mod_err = error.InvalidFunctionModifier;
    if (!is_named) {
        if (func.modifier != .none) return failSlot(sink, "modifier", mod_err);
        if (func.alignment != null) return failSlot(sink, "alignment", mod_err);
        if (func.inferred_error_set) return failSlot(sink, "inferred_error_set", mod_err);
    }
    if (func.modifier == .@"inline" and func.calling_convention != null) {
        return failSlot(sink, "calling_convention", mod_err);
    }
    if (func.modifier == .@"extern") {
        if (func.inferred_error_set) return failSlot(sink, "inferred_error_set", mod_err);
        if (func.body.statements.len != 0 or func.body.label != null) {
            return failSlot(sink, "body", error.UnexpectedFunctionBody);
        }
    }
}

/// Validate a non-null `extern` library payload on `modifier` (`is_quoted == true` checks a
/// single Zig string literal token whose decoded bytes are non-empty and NUL-free; `false`
/// checks raw unquoted bytes).
pub fn externLibrary(
    modifier: FunctionDeclaration.Modifier,
    comptime is_quoted: bool,
) errors.LiteralError!void {
    const bytes = switch (modifier) {
        .none, .@"inline", .@"noinline", .@"export" => return,
        .@"extern" => |maybe_lib| maybe_lib orelse return,
    };
    if (is_quoted) {
        if (!token_check.validateQuotedString(bytes, true)) return error.InvalidLiteral;
    } else {
        validateRawName(bytes) catch return error.InvalidLiteral;
    }
}

/// Validate one function parameter's name, modifiers, and `is_anytype`/`type_expression`.
pub fn parameter(
    param: FunctionDeclaration.Parameter,
    require_name: bool,
    sink: anytype,
) SinkError(@TypeOf(sink), errors.FunctionError)!void {
    if (require_name and param.name == null) return sink.fail(&.{}, error.MissingParameterName);
    if (param.is_comptime and param.is_noalias) {
        return sink.fail(&.{}, error.ConflictingParameterModifier);
    }
    if (param.is_anytype and param.type_expression != null) {
        return sink.fail(&.{}, error.ConflictingParameterType);
    }
    if (!param.is_anytype and param.type_expression == null) {
        return sink.fail(&.{}, error.MissingParameterType);
    }
}

/// Validate a control-flow branch body against Zig and `zast` branch-statement rules.
pub fn branchStatement(
    body: ControlFlow.Body,
    allow_control_flow: bool,
    sink: anytype,
) SinkError(@TypeOf(sink), errors.ControlFlowError)!void {
    if (body != .statement) return;
    const invalid = switch (body.statement.*) {
        .declaration, .@"defer", .@"errdefer" => true,
        .@"if", .@"for", .@"while", .@"switch", .@"comptime" => !allow_control_flow,
        else => false,
    };
    if (invalid) return sink.fail(&.{}, error.InvalidBranchStatement);
}

/// Validate primary and optional `else` branches.
pub fn controlBranches(
    comptime prefix: []const u8,
    comptime body_slot: []const u8,
    body: ControlFlow.Body,
    else_body: ?ControlFlow.Body,
    sink: anytype,
) SinkError(@TypeOf(sink), errors.ControlFlowError)!void {
    try branchStatement(body, false, prefixSink(sink, .{ .slot = prefix ++ "." ++ body_slot }));
    if (else_body) |fallback| {
        try branchStatement(fallback, true, prefixSink(sink, .{ .slot = prefix ++ ".else_body" }));
    }
}

/// Validate one `switch` prong's `items` slice and target body.
pub fn switchProng(
    prong: ControlFlow.SwitchProng,
    sink: anytype,
) SinkError(@TypeOf(sink), errors.ControlFlowError)!void {
    if (prong.items) |items| {
        if (items.len == 0) return sink.fail(&.{}, error.InvalidSwitchProng);
    }
    return branchStatement(prong.body, false, sink);
}

/// Validate `for` loop input and capture slice lengths against AST bounds.
pub fn forHeader(
    inputs_len: usize,
    captures_len: usize,
    sink: anytype,
) SinkError(@TypeOf(sink), errors.ControlFlowError || errors.IndexError)!void {
    if (inputs_len == 0) return failSlot(sink, "for.inputs", error.EmptyForInputs);
    if (captures_len != inputs_len) {
        return failSlot(sink, "for.captures", error.CaptureCountMismatch);
    }
    if (inputs_len > std.math.maxInt(u31)) return failSlot(sink, "for.inputs", error.IndexOverflow);
}

/// Reject unsupported pointer qualifier combinations (`[*c]allowzero`).
pub fn pointerType(
    ptr_desc: @FieldType(Expression, "pointer_type"),
    sink: anytype,
) SinkError(@TypeOf(sink), errors.ValidationError)!void {
    if (ptr_desc.kind == .c and ptr_desc.is_allowzero) {
        return failSlot(sink, "pointer_type.is_allowzero", error.UnsupportedPointerQualifier);
    }
}
