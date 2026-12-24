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
const Container = @import("Container.zig");
const ControlFlow = @import("ControlFlow.zig");
const Declaration = @import("Declaration.zig");
const Expression = @import("Expression.zig").Expression;
const Field = @import("Field.zig");
const FunctionDeclaration = @import("FunctionDeclaration.zig");
const Identifier = @import("Identifier.zig");

/// One step along a descriptor graph path formatted by `Validation`.
pub const Segment = union(enum) {
    named: struct { []const u8, []const u8 },
    indexed: struct { []const u8, usize },
    slot: []const u8,

    /// Format this segment for human-readable diagnostic paths via `{f}`.
    pub fn format(self: Segment, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .named => |pair| try writer.print(
                "{s}(\"{f}\")",
                .{ pair[0], std.zig.fmtString(pair[1]) },
            ),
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
        const Tag = struct {
            var byte: u8 = 0;
        };
        return @intFromPtr(&Tag.byte);
    }

    /// Build a unique `NodeKey` from any single-item pointer or slice.
    pub fn of(ptr: anytype) NodeKey {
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

/// Reject an empty raw name or one containing an embedded NUL byte.
pub fn validateRawName(raw_name: []const u8) errors.IdentifierError!void {
    if (raw_name.len == 0) return error.EmptyIdentifier;
    if (std.mem.findScalar(u8, raw_name, 0) != null) return error.InvalidIdentifier;
}

/// Validate a Zig identifier or builtin spelling according to its semantic `role`.
pub fn validateNameRole(role: NameRole, spelling: []const u8) errors.IdentifierError!void {
    if (role == .builtin) return Identifier.validateBuiltin(spelling);
    try Identifier.validate(spelling);
    if ((role == .binding and std.zig.isUnderscore(spelling)) or
        (role != .identifier and std.zig.isPrimitive(spelling)))
    {
        return error.InvalidIdentifier;
    }
}

/// Map a descriptor struct's string field name to its `NameRole` at compile time.
pub fn stringFieldRole(comptime ParentType: type, comptime field_name: []const u8) NameRole {
    if (std.mem.eql(u8, field_name, "label")) return .binding;
    if (std.mem.eql(u8, field_name, "else_capture") or std.mem.eql(u8, field_name, "capture")) {
        return .capture;
    }
    if (std.mem.eql(u8, field_name, "name")) return switch (ParentType) {
        ControlFlow.Capture => .capture,
        FunctionDeclaration.Parameter => .parameter,
        Field, Expression.InitializerField, @FieldType(Expression, "field_access") => .identifier,
        @FieldType(Expression, "builtin_call") => .builtin,
        @FieldType(Block.Statement, "declaration"),
        @FieldType(Container.Member, "function"),
        @FieldType(Container.Member, "declaration"),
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

fn SinkImpl(comptime Sink: type) type {
    return if (@typeInfo(Sink) == .pointer) @typeInfo(Sink).pointer.child else Sink;
}

/// Narrow return error set for `FastSink`, or `Sink.Error` for diagnostic-recording sinks.
pub fn SinkError(comptime Sink: type, comptime DomainError: type) type {
    return if (Sink == FastSink) DomainError else SinkImpl(Sink).Error;
}

fn PrefixedSink(comptime Inner: type) type {
    return struct {
        pub const Error = SinkImpl(Inner).Error;
        inner: Inner,
        prefix: Segment,

        pub fn fail(self: @This(), segs: []const Segment, err: anytype) Error {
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

inline fn failOne(
    sink: anytype,
    segment: Segment,
    err: anytype,
) SinkError(@TypeOf(sink), @TypeOf(err)) {
    return sink.fail(&.{segment}, err);
}

/// Validate an optional doc-comment text payload against Zig line-text byte rules.
pub fn docComment(text: ?[]const u8) errors.LiteralError!void {
    if (text) |content| {
        if (!token_check.validateDocComment(content)) return error.InvalidLiteral;
    }
}

/// Validate a `Declaration`'s qualifiers, clauses, and initializer rules for local or global scope.
pub fn declaration(
    decl: Declaration,
    is_local: bool,
    visibility: Declaration.Visibility,
    sink: anytype,
) SinkError(@TypeOf(sink), errors.DeclarationError)!void {
    if (decl.is_comptime and
        (!is_local or decl.kind != .variable or visibility != .private))
    {
        return failOne(sink, .{ .slot = "is_comptime" }, error.InvalidComptimeDeclaration);
    }
    if (is_local) {
        if (decl.modifier != .none)
            return failOne(sink, .{ .slot = "modifier" }, error.InvalidDeclaration);
        if (decl.is_threadlocal)
            return failOne(sink, .{ .slot = "is_threadlocal" }, error.InvalidDeclaration);
        if (decl.@"addrspace" != null)
            return failOne(sink, .{ .slot = "addrspace" }, error.InvalidDeclaration);
        if (decl.@"linksection" != null)
            return failOne(sink, .{ .slot = "linksection" }, error.InvalidDeclaration);
        if (decl.doc_comment != null)
            return failOne(sink, .{ .slot = "doc_comment" }, error.InvalidDeclaration);
    }
    if (decl.is_threadlocal and decl.kind != .variable) {
        return failOne(sink, .{ .slot = "is_threadlocal" }, error.InvalidDeclaration);
    }
    if (decl.modifier == .@"extern") {
        if (decl.value != null)
            return failOne(sink, .{ .slot = "value" }, error.InvalidDeclaration);
        if (decl.type_expression == null)
            return failOne(sink, .{ .slot = "type_expression" }, error.InvalidDeclaration);
    } else if (decl.value == null) {
        return failOne(sink, .{ .slot = "value" }, error.InvalidDeclaration);
    }
}

/// Validate a `Declaration.Test` descriptor (test blocks cannot be labeled).
pub fn testDeclaration(
    test_decl: Declaration.Test,
    sink: anytype,
) SinkError(@TypeOf(sink), errors.DeclarationError)!void {
    if (test_decl.body.label != null) {
        return failOne(sink, .{ .slot = "body.label" }, error.InvalidDeclaration);
    }
}

/// Validate container header rules, field types/qualifiers/contiguity, and member declarations.
pub fn container(
    desc: Container,
    sink: anytype,
) SinkError(@TypeOf(sink), errors.ContainerError)!void {
    switch (desc.kind) {
        .@"struct" => |info| if (info.backing_type != null and info.layout != .@"packed")
            return failOne(sink, .{ .slot = "backing_type" }, error.UnexpectedBackingType),
        .@"enum" => |info| if (info.backing_type == null and info.non_exhaustive)
            return failOne(sink, .{ .slot = "non_exhaustive" }, error.MissingBackingType),
        .@"union" => {},
    }
    var fields_seen = false;
    var fields_ended = false;
    for (desc.members, 0..) |member, index| switch (member) {
        .field => |field| {
            const field_seg = namedOrIndexed("field", "fields", field.name, index);
            const need_type = desc.kind == .@"struct" or
                (desc.kind == .@"union" and desc.kind.@"union" == .untagged);
            if (need_type and field.type_expression == null) {
                return failOne(sink, field_seg, error.MissingFieldType);
            }
            if (field.is_comptime and desc.kind != .@"struct") {
                return failOne(sink, field_seg, error.InvalidFieldQualifier);
            }
            if (field.alignment != null and
                (desc.kind == .@"enum" or field.type_expression == null))
            {
                return failOne(sink, field_seg, error.InvalidFieldQualifier);
            }
            if (desc.kind == .@"struct" and fields_ended)
                return failOne(
                    sink,
                    .{ .indexed = .{ "members", index } },
                    error.NonContiguousFields,
                );
            if (desc.kind == .@"enum" and desc.kind.@"enum".backing_type == null and
                (field.value != null or std.mem.eql(u8, field.name, "_")))
                return failOne(
                    sink,
                    .{ .indexed = .{ "fields", index } },
                    error.MissingBackingType,
                );
            fields_seen = true;
        },
        .@"test" => |item| {
            if (fields_seen) fields_ended = true;
            const sub = prefixSink(sink, .{ .indexed = .{ "members", index } });
            try testDeclaration(item, sub);
        },
        inline .declaration, .function => |entry, member_tag| {
            if (fields_seen) fields_ended = true;
            const sub = prefixSink(sink, namedOrIndexed("member", "members", entry.name, index));
            if (member_tag == .declaration) {
                try declaration(entry.declaration, false, entry.visibility, sub);
            } else {
                try functionHeader(entry.declaration, true, sub);
                for (entry.declaration.parameters, 0..) |param, param_index| {
                    const seg: Segment = .{ .indexed = .{ "parameters", param_index } };
                    try parameter(param, true, prefixSink(sub, seg));
                }
            }
        },
    };
    if (comptime @TypeOf(sink) != FastSink) if (desc.kind == .@"enum") {
        for (desc.members, 0..) |member, index| {
            if (member == .field and member.field.type_expression != null) {
                const seg: Segment = .{ .indexed = .{ "fields", index } };
                return failOne(sink, seg, error.UnexpectedEnumFieldType);
            }
        }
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
        if (func.doc_comment != null) return failOne(sink, .{ .slot = "doc_comment" }, mod_err);
        if (func.modifier != .none) return failOne(sink, .{ .slot = "modifier" }, mod_err);
        if (func.alignment != null) return failOne(sink, .{ .slot = "alignment" }, mod_err);
        if (func.@"linksection" != null) return failOne(sink, .{ .slot = "linksection" }, mod_err);
    }
    if ((!is_named or func.modifier == .@"extern") and func.inferred_error_set)
        return failOne(sink, .{ .slot = "inferred_error_set" }, mod_err);
    if (func.modifier == .@"inline" and func.calling_convention != null)
        return failOne(sink, .{ .slot = "calling_convention" }, mod_err);
    if (func.modifier == .@"extern" and (func.body.statements.len != 0 or func.body.label != null))
        return failOne(sink, .{ .slot = "body" }, error.UnexpectedFunctionBody);
}

/// Validate a non-null `extern` library payload on `modifier` (`is_quoted == true` checks a
/// single Zig string literal token whose decoded bytes are non-empty and NUL-free; `false`
/// checks raw unquoted bytes).
pub fn externLibrary(
    modifier: anytype,
    comptime is_quoted: bool,
) errors.LiteralError!void {
    const bytes = switch (modifier) {
        .@"extern" => |maybe_lib| maybe_lib orelse return,
        else => return,
    };
    if (is_quoted) {
        if (!token_check.validateQuotedString(bytes, true)) return error.InvalidLiteral;
    } else validateRawName(bytes) catch return error.InvalidLiteral;
}

/// Validate one function parameter's name requirement.
pub fn parameter(
    param: FunctionDeclaration.Parameter,
    require_name: bool,
    sink: anytype,
) SinkError(@TypeOf(sink), errors.FunctionError)!void {
    if (require_name and param.name == null) return sink.fail(&.{}, error.MissingParameterName);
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
    if (else_body) |fallback|
        try branchStatement(fallback, true, prefixSink(sink, .{ .slot = prefix ++ ".else_body" }));
}

/// Validate one `switch` prong's `items` slice and target body.
pub fn switchProng(
    prong: ControlFlow.SwitchProng,
    sink: anytype,
) SinkError(@TypeOf(sink), errors.ControlFlowError)!void {
    if (prong.items) |items| if (items.len == 0) return sink.fail(&.{}, error.InvalidSwitchProng);
    return branchStatement(prong.body, false, sink);
}

/// Validate `for` loop input and capture slice lengths against AST bounds.
pub fn forHeader(
    inputs_len: usize,
    captures_len: usize,
    sink: anytype,
) SinkError(@TypeOf(sink), errors.ControlFlowError || errors.IndexError)!void {
    if (inputs_len == 0) return failOne(sink, .{ .slot = "for.inputs" }, error.EmptyForInputs);
    if (captures_len != inputs_len)
        return failOne(sink, .{ .slot = "for.captures" }, error.CaptureCountMismatch);
    if (inputs_len > std.math.maxInt(u31))
        return failOne(sink, .{ .slot = "for.inputs" }, error.IndexOverflow);
}

/// Reject unsupported pointer qualifier combinations (`[*c]allowzero`).
pub fn pointerType(
    ptr_desc: @FieldType(Expression, "pointer_type"),
    sink: anytype,
) SinkError(@TypeOf(sink), errors.ValidationError)!void {
    if (ptr_desc.kind == .c and ptr_desc.is_allowzero) {
        return failOne(
            sink,
            .{ .slot = "pointer_type.is_allowzero" },
            error.UnsupportedPointerQualifier,
        );
    }
}
