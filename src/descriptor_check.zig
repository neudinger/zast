//! Package-internal structural descriptor checks shared by emitters and `Validation`.
//!
//! Centralizes the structural rules for enums, unions, structs, function
//! parameters, and control-flow branches/`for` headers so raw emitters and
//! preflight graph validation share a single source of truth without duplicating
//! conditions or losing per-index diagnostic paths.

const std = @import("std");
const errors = @import("errors.zig");
const ControlFlow = @import("ControlFlow.zig");
const Declaration = @import("Declaration.zig");
const Field = @import("Field.zig");
const FunctionDeclaration = @import("FunctionDeclaration.zig");
const StructDeclaration = @import("StructDeclaration.zig");
const UnionDeclaration = @import("UnionDeclaration.zig");

/// Validate `Declaration.is_comptime`: only private local `.variable` bindings
/// may emit `comptime var` in Zig.
pub fn comptimeDeclaration(
    declaration: Declaration,
    allow_local_comptime: bool,
    visibility: Declaration.Visibility,
) errors.DeclarationError!void {
    if (!declaration.is_comptime) return;
    if (!allow_local_comptime or declaration.kind != .variable or visibility != .private) {
        return error.InvalidComptimeDeclaration;
    }
}

/// Failing location for inferred-enum backing-type validation.
pub const EnumBackingIssue = union(enum) {
    non_exhaustive,
    field: usize,
};

/// Failing location for single-pass struct member validation.
pub const StructMemberIssue = union(enum) {
    missing_field_type: usize,
    non_contiguous_field: usize,
    comptime_declaration: usize,
    function_parameter: struct {
        member_index: usize,
        parameter_index: usize,
        err: errors.FunctionError,
    },
};

/// Check whether an enum without `backing_type` uses `non_exhaustive` or explicit values/`_`.
/// Returns `null` when valid.
pub fn enumBacking(
    backing_type: ?[]const u8,
    non_exhaustive: bool,
    fields: []const Field,
) ?EnumBackingIssue {
    if (backing_type != null) return null;
    if (non_exhaustive) return .non_exhaustive;
    for (fields, 0..) |field, index| {
        if (field.value != null or std.mem.eql(u8, field.name, "_")) {
            return .{ .field = index };
        }
    }
    return null;
}

/// Return the first field index missing `type_expression` in an untagged union, if any.
pub fn untaggedUnionField(tag_type: UnionDeclaration.TagType, fields: []const Field) ?usize {
    if (tag_type != .untagged) return null;
    for (fields, 0..) |field, index| {
        if (field.type_expression == null) return index;
    }
    return null;
}

/// Check struct field types, field contiguity, and method parameters in member order.
/// Returns `null` when valid.
pub fn structMembers(members: []const StructDeclaration.Member) ?StructMemberIssue {
    var fields_seen = false;
    var fields_ended = false;
    for (members, 0..) |member, index| switch (member) {
        .field => |field| {
            if (field.type_expression == null) return .{ .missing_field_type = index };
            if (fields_ended) return .{ .non_contiguous_field = index };
            fields_seen = true;
        },
        else => {
            if (fields_seen) fields_ended = true;
            if (member == .declaration) {
                comptimeDeclaration(
                    member.declaration.declaration,
                    false,
                    member.declaration.visibility,
                ) catch return .{ .comptime_declaration = index };
            }
            if (member == .function) {
                for (member.function.declaration.parameters, 0..) |param, param_index| {
                    parameter(param, true) catch |err| return .{ .function_parameter = .{
                        .member_index = index,
                        .parameter_index = param_index,
                        .err = err,
                    } };
                }
            }
        },
    };
    return null;
}

/// Validate one function parameter's name (when required) and `is_anytype`/`type_expression`.
pub fn parameter(
    param: FunctionDeclaration.Parameter,
    require_name: bool,
) errors.FunctionError!void {
    if (require_name and param.name == null) return error.MissingParameterName;
    if (param.is_anytype and param.type_expression != null) {
        return error.ConflictingParameterType;
    }
    if (!param.is_anytype and param.type_expression == null) return error.MissingParameterType;
}

/// Validate a control-flow branch body against Zig and `zast` branch-statement rules.
pub fn branchStatement(
    body: ControlFlow.Body,
    allow_control_flow: bool,
) errors.ControlFlowError!void {
    if (body != .statement) return;
    switch (body.statement.*) {
        .declaration, .@"defer", .@"errdefer" => return error.InvalidBranchStatement,
        .@"if", .@"for", .@"while", .@"switch", .@"comptime" => if (!allow_control_flow) {
            return error.InvalidBranchStatement;
        },
        else => {},
    }
}

/// Validate one `switch` prong's `is_else`/`items` consistency and target body.
pub fn switchProng(prong: ControlFlow.SwitchProng) errors.ControlFlowError!void {
    if (prong.is_else == (prong.items.len != 0)) return error.InvalidSwitchProng;
    return branchStatement(prong.body, false);
}

/// Validate `for` loop input and capture slice lengths against AST bounds.
pub fn forHeader(
    inputs_len: usize,
    captures_len: usize,
) (errors.ControlFlowError || errors.IndexError)!void {
    if (inputs_len == 0) return error.EmptyForInputs;
    if (captures_len != inputs_len) return error.CaptureCountMismatch;
    if (inputs_len > std.math.maxInt(u31)) return error.IndexOverflow;
}
