//! Structured diagnostic records and descriptor-graph paths for `zast` validation.
//!
//! Validation routines return ordinary Zig errors from `errors.Error` (and
//! `std.mem.Allocator.Error`) while optionally populating a `Diagnostic` that
//! identifies the exact failing descriptor path and machine-readable `Code`.
//!
//! ## Ownership and errors
//!
//! `Diagnostic` owns its formatted `path` and `detail` strings. Callers may
//! release descriptor arenas immediately after validation and retain the
//! `Diagnostic` until calling `deinit(allocator)` with the same allocator.
//!
//! Allocation failures (`error.OutOfMemory`) always propagate directly and are
//! never converted into a `Diagnostic`.
//!
//! ## Example
//!
//! Save as `example_test.zig` in `zast/` and run
//! `zig test --dep zast -Mroot=example_test.zig -Mzast=src/root.zig`.
//!
//! ```zig
//! const std = @import("std");
//! const Diagnostics = @import("zast").Diagnostics;
//!
//! test "format a validation diagnostic" {
//!     const allocator = std.testing.allocator;
//!     var diag = try Diagnostics.Diagnostic.init(
//!         allocator,
//!         .invalid_identifier,
//!         "declaration(\"evaluate\") -> statements[2] -> binary.right",
//!         "invalid identifier spelling",
//!     );
//!     defer diag.deinit(allocator);
//!
//!     try std.testing.expectEqualStrings(
//!         "declaration(\"evaluate\") -> statements[2] -> binary.right",
//!         diag.path,
//!     );
//! }
//! ```
//!
//! ### Expected result
//!
//! No text is printed. `diag.path` equals
//! `declaration("evaluate") -> statements[2] -> binary.right`.

const std = @import("std");
const errors = @import("errors.zig");
const Allocator = std.mem.Allocator;

/// Stable machine-readable category for a validation, lifecycle, or invariant failure.
pub const Code = enum {
    /// Structural descriptor error (missing field/parameter type, non-contiguous fields,
    /// invalid branch statement, missing/unexpected backing type, incompatible enum field
    /// type, or invalid function/parameter modifier or extern body).
    invalid_descriptor,
    /// Empty or malformed identifier or builtin spelling.
    invalid_identifier,
    /// Malformed integer, string, or character literal spelling.
    invalid_literal,
    /// Empty, primitive, or malformed capture spelling in `if`, `for`, or `while`.
    invalid_capture,
    /// Descriptor pointer or slice graph contains a cycle.
    cycle_detected,
    /// Descriptor nesting exceeded `Validation.Options.max_depth`.
    depth_limit_exceeded,
    /// Estimated emitted AST node count exceeded `Validation.Options.max_emitted_nodes`.
    node_budget_exceeded,
    /// Node, token, source-byte, extra-data, or `for`-input count exceeded AST bounds.
    index_overflow,
    /// `AstContext` lifecycle or root-node precondition failed.
    invalid_lifecycle,
    /// Descriptor combination unsupported by Zig or `zast` (such as `[*c]allowzero`).
    unsupported_descriptor,
    /// Opaque custom descriptor rejected under `Validation.OpaquePolicy.reject`.
    opaque_descriptor_unchecked,
    /// Constructed `AstContext` buffers violated a structural AST invariant.
    invalid_ast_invariant,
};

/// Self-contained diagnostic produced when validation or checked emission fails.
///
/// Owns `path` and `detail`. Release with `deinit(allocator)` using the allocator
/// that created it.
pub const Diagnostic = struct {
    /// Machine-readable diagnostic category.
    code: Code,
    /// Formatted descriptor path from the validated root to the failing site.
    path: []const u8,
    /// Human-readable description of why validation failed.
    detail: []const u8,

    /// Allocate a self-contained `Diagnostic` by cloning `path` and `detail`.
    ///
    /// Leaves no allocations behind on `error.OutOfMemory`. Free the returned
    /// diagnostic with `deinit(allocator)`.
    pub fn init(
        allocator: Allocator,
        code: Code,
        path: []const u8,
        detail: []const u8,
    ) Allocator.Error!Diagnostic {
        const owned_path = try allocator.dupe(u8, path);
        errdefer allocator.free(owned_path);
        return initOwned(allocator, code, owned_path, detail);
    }

    /// Construct a `Diagnostic` taking ownership of `owned_path` on success and cloning `detail`.
    pub fn initOwned(
        allocator: Allocator,
        code: Code,
        owned_path: []const u8,
        detail: []const u8,
    ) Allocator.Error!Diagnostic {
        return .{ .code = code, .path = owned_path, .detail = try allocator.dupe(u8, detail) };
    }

    /// Release `path` and `detail` with `allocator`.
    ///
    /// Call at most once; invalidates `self.* = undefined`.
    pub fn deinit(self: *Diagnostic, allocator: Allocator) void {
        allocator.free(self.path);
        allocator.free(self.detail);
        self.* = undefined;
    }

    /// Format this diagnostic as `[code] path: detail` via `{f}`.
    pub fn format(self: Diagnostic, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const display_path = if (self.path.len == 0) "<root>" else self.path;
        try writer.print("[{s}] {s}: {s}", .{ @tagName(self.code), display_path, self.detail });
    }

    /// Allocate and return the complete formatted diagnostic (`[code] path: detail`).
    pub fn formatAlloc(self: Diagnostic, allocator: Allocator) Allocator.Error![]u8 {
        return std.fmt.allocPrint(allocator, "{f}", .{self});
    }
};

/// Map any `zast` or custom error to its corresponding `Diagnostics.Code`.
///
/// Unknown custom errors map to `.invalid_descriptor`. Note that capture
/// validation failures return `IdentifierError` alongside a `Diagnostic` whose
/// `code` is `.invalid_capture`.
pub fn codeFromError(err: anyerror) Code {
    inline for (@typeInfo(errors.Error).error_set.error_names.?) |err_name| {
        if (err == @field(errors.Error, err_name)) {
            return switch (@field(errors.Error, err_name)) {
                error.EmptyIdentifier, error.InvalidIdentifier => .invalid_identifier,
                error.InvalidLiteral => .invalid_literal,
                error.CycleDetected => .cycle_detected,
                error.DepthLimitExceeded => .depth_limit_exceeded,
                error.NodeBudgetExceeded => .node_budget_exceeded,
                error.IndexOverflow => .index_overflow,
                error.InvalidLifecycle,
                error.MissingRootNode,
                error.InvalidRootNode,
                => .invalid_lifecycle,
                error.OpaqueDescriptorUnchecked => .opaque_descriptor_unchecked,
                error.InvalidAstInvariant => .invalid_ast_invariant,
                error.UnsupportedPointerQualifier => .unsupported_descriptor,
                error.UnexpectedEnumFieldType, error.MissingTokenSpelling => .invalid_descriptor,
                else => |desc_err| switch (@as(errors.DescriptorError, desc_err)) {
                    else => .invalid_descriptor,
                },
            };
        }
    }
    return .invalid_descriptor;
}

/// Map any `zast` error to a human-readable diagnostic detail string.
pub fn errorDetail(err: anyerror) []const u8 {
    return switch (err) {
        error.IndexOverflow => "AST index or count exceeds u32 bounds",
        error.MissingRootNode => "context has no root node (nodes.len == 0)",
        error.InvalidRootNode => "node zero is not .root",
        error.InvalidLifecycle => "context is not in .building state or already has .eof",
        error.MissingTokenSpelling => "token tag requires an explicit spelling",
        error.InvalidAstInvariant => "built AST buffers violate a structural invariant",
        error.InvalidComptimeDeclaration => "comptime var is only allowed on private local vars",
        error.MissingBackingType => "enum requires an explicit backing_type",
        error.MissingFieldType => "field requires a type_expression",
        error.MissingParameterName => "named function parameter requires a non-null name",
        error.MissingParameterType => "function parameter requires type_expression or is_anytype",
        error.ConflictingParameterType => "anytype parameter cannot also set type_expression",
        error.ConflictingParameterModifier => "parameter cannot combine comptime and noalias",
        error.InvalidFunctionModifier => "invalid function modifier or prototype clause",
        error.UnexpectedFunctionBody => "extern function declaration cannot specify a body",
        error.ParameterCountMismatch => "emitted parameter count diverged from reserved count",
        error.NonContiguousFields => "struct fields must form one contiguous group",
        error.UnexpectedBackingType => "only packed structs may specify a backing_type",
        error.EmptyForInputs => "for loop requires at least one input",
        error.CaptureCountMismatch => "for loop capture count must match input count",
        error.InvalidBranchStatement => "invalid statement kind in control-flow branch",
        error.InvalidSwitchProng => "switch prong items slice must be null or non-empty",
        error.EmptyIdentifier => "identifier spelling must not be empty",
        error.InvalidIdentifier => "invalid Zig identifier or builtin spelling",
        error.InvalidLiteral => "invalid Zig literal spelling",
        error.CycleDetected => "cycle detected in descriptor graph",
        error.DepthLimitExceeded => "descriptor nesting exceeds max_depth",
        error.NodeBudgetExceeded => "estimated emitted AST nodes exceed max_emitted_nodes",
        error.OpaqueDescriptorUnchecked => "opaque Expression.fromType descriptor " ++
            "cannot be validated under reject policy",
        error.UnsupportedPointerQualifier => "C pointers ([*c]T) reject allowzero",
        error.UnexpectedEnumFieldType => "enum fields cannot specify a type_expression",
        else => @errorName(err),
    };
}
