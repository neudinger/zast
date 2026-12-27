//! Package-internal structural and leaf descriptor checks shared by emitters, `Builder`, and
//! `Validation`.
//!
//! Centralizes the structural rules for structs, unions, enums, declarations,
//! tests, function headers and parameters, pointer qualifiers, control-flow
//! branches/`for` headers, and concrete leaf token spellings using a sink
//! abstraction so raw emitters pay zero diagnostic overhead while preflight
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
const ForError = DescError || errors.IndexError;
const LeafError = errors.IdentifierError || errors.LiteralError;
const ValError = errors.ValidationError;
const Param = FunctionDeclaration.Parameter;
const PtrType = Expression.PointerType;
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

/// Validate a Zig identifier or builtin spelling according to its semantic `role`.
pub fn validateNameRole(role: NameRole, spelling: []const u8) errors.IdentifierError!void {
    if (role == .builtin) return Identifier.validate(.builtin, spelling);
    try Identifier.validate(.identifier, spelling);
    if ((role == .binding and std.zig.isUnderscore(spelling)) or
        (role != .identifier and std.zig.isPrimitive(spelling)))
        return error.InvalidIdentifier;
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

fn Err(comptime Sink: type, comptime DomainError: type) type {
    return if (Sink == FastSink) DomainError else SinkImpl(Sink).Error;
}

fn PrefixedSink(comptime Inner: type) type {
    return struct {
        pub const Error = SinkImpl(Inner).Error;
        inner: Inner,
        prefix: Segment,

        pub fn fail(self: @This(), segs: []const Segment, err: anytype) Error {
            var path_buf: [4]Segment = undefined;
            std.debug.assert(1 + segs.len <= path_buf.len);
            path_buf[0] = self.prefix;
            @memcpy(path_buf[1 .. 1 + segs.len], segs);
            return self.inner.fail(path_buf[0 .. 1 + segs.len], err);
        }
    };
}

/// Wrap `sink` so any failure prepends `prefix` to its diagnostic path (no-op for `FastSink`).
pub fn prefixSink(sink: anytype, prefix: Segment) if (@TypeOf(sink) == FastSink)
    FastSink
else
    PrefixedSink(@TypeOf(sink)) {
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

inline fn failSlot(sink: anytype, slot: []const u8, err: anytype) Err(@TypeOf(sink), @TypeOf(err)) {
    return sink.fail(&.{.{ .slot = slot }}, err);
}

inline fn failIdx(
    sink: anytype,
    kind: []const u8,
    index: usize,
    err: anytype,
) Err(@TypeOf(sink), @TypeOf(err)) {
    return sink.fail(&.{.{ .indexed = .{ kind, index } }}, err);
}

fn rejectSetFields(
    record: anytype,
    comptime field_names: []const []const u8,
    sink: anytype,
    err: anytype,
) Err(@TypeOf(sink), @TypeOf(err))!void {
    inline for (field_names) |field_name| {
        const val = @field(record, field_name);
        const is_set = switch (@typeInfo(@TypeOf(val))) {
            .bool => val,
            .optional => val != null,
            .@"union" => val != .none,
            else => @compileError("unsupported rejectSetFields type: " ++ @typeName(@TypeOf(val))),
        };
        if (is_set) return failSlot(sink, field_name, err);
    }
}

/// Validate an optional doc-comment text payload against Zig line-text byte rules.
pub fn docComment(text: ?[]const u8) errors.LiteralError!void {
    if (text) |content| if (!token_check.validateLineText(content, .doc_comment))
        return error.InvalidLiteral;
}

/// Validate a `Declaration`'s qualifiers, clauses, and initializer rules for local or global scope.
pub fn declaration(
    decl: Declaration,
    is_local: bool,
    visibility: Declaration.Visibility,
    sink: anytype,
) Err(@TypeOf(sink), DescError)!void {
    if (decl.is_comptime and (!is_local or decl.kind != .variable or visibility != .private))
        return failSlot(sink, "is_comptime", error.InvalidComptimeDeclaration);
    const fields = &.{ "modifier", "is_threadlocal", "addrspace", "linksection", "doc_comment" };
    if (is_local) try rejectSetFields(decl, fields, sink, error.InvalidDeclaration);
    if (decl.is_threadlocal and decl.kind != .variable)
        return failSlot(sink, "is_threadlocal", error.InvalidDeclaration);
    if ((decl.modifier == .@"extern") == (decl.value != null))
        return failSlot(sink, "value", error.InvalidDeclaration);
    if (decl.modifier == .@"extern" and decl.type_expression == null)
        return failSlot(sink, "type_expression", error.InvalidDeclaration);
}

/// Validate a `Declaration.Test` descriptor (test blocks cannot be labeled).
pub fn testDeclaration(test_decl: Test, sink: anytype) Err(@TypeOf(sink), DescError)!void {
    if (test_decl.body.label != null) return failSlot(sink, "body.label", error.InvalidDeclaration);
}

/// Validate container header rules, field types/qualifiers/contiguity, and member declarations.
pub fn container(desc: Container, sink: anytype) Err(@TypeOf(sink), DescError)!void {
    switch (desc.kind) {
        .@"struct" => |info| if (info.backing_type != null and info.layout != .@"packed")
            return failSlot(sink, "backing_type", error.UnexpectedBackingType),
        .@"enum" => |info| if (info.backing_type == null and info.non_exhaustive)
            return failSlot(sink, "non_exhaustive", error.MissingBackingType),
        .@"union" => {},
    }
    const need_type = desc.kind == .@"struct" or
        (desc.kind == .@"union" and desc.kind.@"union" == .untagged);
    const layout = if (desc.kind == .@"struct") desc.kind.@"struct".layout else null;
    var fields_seen = false;
    var fields_ended = false;
    for (desc.members, 0..) |member, index| {
        if (member != .field and fields_seen) fields_ended = true;
        switch (member) {
            .field => |field| {
                const field_seg = namedOrIndexed("field", "fields", field.name, index);
                if (need_type and field.type_expression == null)
                    return sink.fail(&.{field_seg}, error.MissingFieldType);
                const bad_comptime = field.is_comptime and
                    (layout != .automatic or field.value == null);
                const bad_align = field.alignment != null and (desc.kind == .@"enum" or
                    layout == .@"packed" or field.type_expression == null);
                if (bad_comptime or bad_align)
                    return sink.fail(&.{field_seg}, error.InvalidFieldQualifier);
                if (fields_ended) return failIdx(sink, "members", index, error.NonContiguousFields);
                if (desc.kind == .@"enum") {
                    if (desc.kind.@"enum".backing_type == null and
                        (field.value != null or std.mem.eql(u8, field.name, "_")))
                        return failIdx(sink, "fields", index, error.MissingBackingType);
                    if (comptime @TypeOf(sink) != FastSink) if (field.type_expression != null)
                        return failIdx(sink, "fields", index, error.UnexpectedEnumFieldType);
                }
                fields_seen = true;
            },
            .@"test" => |item| try testDeclaration(
                item,
                prefixSink(sink, .{ .indexed = .{ "members", index } }),
            ),
            inline .declaration, .function => |entry, member_tag| {
                const seg = namedOrIndexed("member", "members", entry.name, index);
                const sub = prefixSink(sink, seg);
                if (member_tag == .declaration) {
                    try declaration(entry.declaration, false, entry.visibility, sub);
                } else {
                    try functionHeader(entry.declaration, true, sub);
                    _ = try functionParams(entry.declaration.parameters, true, sub);
                }
            },
        }
    }
}

/// Validate a function's `modifier`, prototype clauses, and `extern` body compatibility.
pub fn functionHeader(
    func: *const FunctionDeclaration,
    is_named: bool,
    sink: anytype,
) Err(@TypeOf(sink), DescError)!void {
    const mod_err = error.InvalidFunctionModifier;
    const named_only = &.{ "doc_comment", "modifier", "alignment", "addrspace", "linksection" };
    if (!is_named) try rejectSetFields(func.*, named_only, sink, mod_err);
    if ((!is_named or func.modifier == .@"extern") and func.inferred_error_set)
        return failSlot(sink, "inferred_error_set", mod_err);
    if (func.modifier == .@"inline" and func.calling_convention != null)
        return failSlot(sink, "calling_convention", mod_err);
    if (func.modifier == .@"extern" and (func.body.statements.len != 0 or func.body.label != null))
        return failSlot(sink, "body", error.UnexpectedFunctionBody);
    if (is_named and func.body.label != null)
        return failSlot(sink, "body.label", error.InvalidDeclaration);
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
    sink: anytype,
) Err(@TypeOf(sink), DescError)!usize {
    var typed_count: usize = 0;
    for (params, 0..) |param, index| {
        if (require_name and param.name == null)
            return failIdx(sink, "parameters", index, error.MissingParameterName);
        if (param.type_spec == .explicit) typed_count += 1;
    }
    return typed_count;
}

/// Validate a control-flow branch body against Zig and `zast` branch-statement rules.
pub fn branchStatement(
    body: ControlFlow.Body,
    allow_control_flow: bool,
    sink: anytype,
) Err(@TypeOf(sink), DescError)!void {
    if (body != .statement) return;
    const invalid = switch (body.statement.*) {
        .declaration, .@"defer", .@"errdefer" => true,
        .@"if", .@"for", .@"while", .@"comptime" => !allow_control_flow,
        .expression, .assignment => false,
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
) Err(@TypeOf(sink), DescError)!void {
    try branchStatement(body, false, prefixSink(sink, .{ .slot = prefix ++ "." ++ body_slot }));
    if (else_body) |fallback|
        try branchStatement(fallback, true, prefixSink(sink, .{ .slot = prefix ++ ".else_body" }));
}

/// Validate all `switch` prongs' `items` slices and target bodies.
pub fn switchProngs(prongs: []const SwitchProng, sink: anytype) Err(@TypeOf(sink), DescError)!void {
    for (prongs, 0..) |prong, index| {
        const sub = prefixSink(sink, .{ .indexed = .{ "prongs", index } });
        if (prong.items) |items|
            if (items.len == 0) return sub.fail(&.{}, error.InvalidSwitchProng);
        try branchStatement(prong.body, false, sub);
    }
}

/// Validate `for` loop input and capture slice lengths against AST bounds.
pub fn forHeader(
    inputs_len: usize,
    captures_len: usize,
    sink: anytype,
) Err(@TypeOf(sink), ForError)!void {
    if (inputs_len == 0) return failSlot(sink, "for.inputs", error.EmptyForInputs);
    if (captures_len != inputs_len)
        return failSlot(sink, "for.captures", error.CaptureCountMismatch);
    if (inputs_len > std.math.maxInt(u31)) return failSlot(sink, "for.inputs", error.IndexOverflow);
}

/// Reject unsupported pointer qualifier combinations (`[*c]allowzero`).
pub fn pointerType(ptr_desc: PtrType, sink: anytype) Err(@TypeOf(sink), ValError)!void {
    if (ptr_desc.kind == .c and ptr_desc.is_allowzero)
        return failSlot(sink, "pointer_type.is_allowzero", error.UnsupportedPointerQualifier);
}

/// Validate leaf token spelling(s) of an `Expression` value without allocation.
pub fn exprLeaf(expr: Expression, sink: anytype) Err(@TypeOf(sink), LeafError)!void {
    switch (expr) {
        .integer_literal, .float_literal, .string_literal, .char_literal => |text| Literal.validate(
            switch (expr) {
                .integer_literal => .integer,
                .float_literal => .float,
                .string_literal => .string,
                else => .char,
            },
            text,
        ) catch |err| return sink.fail(&.{}, err),
        .identifier, .enum_literal, .error_value => |text| Identifier.validate(
            .identifier,
            text,
        ) catch |err| return sink.fail(&.{}, err),
        .multiline_string_literal => |lines| {
            if (lines.len == 0) return sink.fail(&.{}, error.InvalidLiteral);
            for (lines, 0..) |line, index| if (!token_check.validateLineText(line, .multiline_line))
                return failIdx(sink, "multiline_string_literal", index, error.InvalidLiteral);
        },
        .error_set_type => |names| for (names, 0..) |err_name, index|
            Identifier.validate(.identifier, err_name) catch |err|
                return failIdx(sink, "error_set", index, err),
        else => {},
    }
}

/// Validate a `Declaration.Test.Name` union value without allocation.
pub fn testName(name: Test.Name, sink: anytype) Err(@TypeOf(sink), LeafError)!void {
    const check_res = switch (name) {
        .none => return,
        .string => |text| if (token_check.checkQuoted(text, true, .validate))
            return
        else
            error.InvalidLiteral,
        .identifier => |ident| validateNameRole(.binding, ident),
    };
    check_res catch |err| return failSlot(sink, "name", err);
}
