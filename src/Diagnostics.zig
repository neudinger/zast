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
        const path = if (self.path.len == 0) "<root>" else self.path;
        try writer.print("[{s}] {s}: {s}", .{ @tagName(self.code), path, self.detail });
    }

    /// Allocate and return the complete formatted diagnostic (`[code] path: detail`).
    pub fn formatAlloc(self: Diagnostic, allocator: Allocator) Allocator.Error![]u8 {
        return std.fmt.allocPrint(allocator, "{f}", .{self});
    }
};

fn errorInfo(err: anyerror) struct { Code, []const u8 } {
    const desc: Code = .invalid_descriptor;
    const life: Code = .invalid_lifecycle;
    const ident: Code = .invalid_identifier;
    return switch (err) {
        error.IndexOverflow => .{ .index_overflow, "AST index or count exceeds u32 bounds" },
        error.MissingRootNode => .{ life, "context has no root node (nodes.len == 0)" },
        error.InvalidRootNode => .{ life, "node zero is not .root" },
        error.InvalidLifecycle => .{ life, "context is not building or already has .eof" },
        error.MissingTokenSpelling => .{ desc, "token tag requires an explicit spelling" },
        error.InvalidAstInvariant => .{ .invalid_ast_invariant, "AST violates an invariant" },
        error.InvalidComptimeDeclaration => .{ desc, "comptime var requires private local var" },
        error.InvalidDeclaration => .{
            desc,
            "invalid declaration modifier, clause, or initializer",
        },
        error.MissingBackingType => .{ desc, "enum requires an explicit backing_type" },
        error.MissingFieldType => .{ desc, "field requires a type_expression" },
        error.MissingParameterName => .{ desc, "named function parameter requires a name" },
        error.InvalidFunctionModifier => .{ desc, "invalid function modifier or clause" },
        error.UnexpectedFunctionBody => .{ desc, "extern function cannot specify a body" },
        error.ParameterCountMismatch => .{ desc, "emitted parameter count diverged" },
        error.NonContiguousFields => .{ desc, "struct fields must be one contiguous group" },
        error.UnexpectedBackingType => .{ desc, "only packed structs allow backing_type" },
        error.InvalidFieldQualifier => .{ desc, "invalid comptime or align field qualifier" },
        error.EmptyForInputs => .{ desc, "for loop requires at least one input" },
        error.CaptureCountMismatch => .{ desc, "for loop capture count must match inputs" },
        error.InvalidBranchStatement => .{ desc, "invalid statement kind in branch" },
        error.InvalidSwitchProng => .{ desc, "switch prong items must be null or non-empty" },
        error.EmptyIdentifier => .{ ident, "identifier spelling must not be empty" },
        error.InvalidIdentifier => .{ ident, "invalid Zig identifier or builtin spelling" },
        error.InvalidLiteral => .{ .invalid_literal, "invalid Zig literal spelling" },
        error.CycleDetected => .{ .cycle_detected, "cycle detected in descriptor graph" },
        error.DepthLimitExceeded => .{
            .depth_limit_exceeded,
            "descriptor nesting exceeds max_depth",
        },
        error.NodeBudgetExceeded => .{
            .node_budget_exceeded,
            "estimated emitted AST nodes exceed max_emitted_nodes",
        },
        error.OpaqueDescriptorUnchecked => .{
            .opaque_descriptor_unchecked,
            "opaque Expression.fromType descriptor cannot be validated under reject policy",
        },
        error.UnsupportedPointerQualifier => .{
            .unsupported_descriptor,
            "C pointer rejects allowzero",
        },
        error.UnexpectedEnumFieldType => .{ desc, "enum fields cannot have type_expression" },
        else => .{ desc, @errorName(err) },
    };
}

comptime {
    for (@typeInfo(errors.Error).error_set.error_names.?) |err_name| {
        const known: anyerror = @field(errors.Error, err_name);
        if (std.mem.eql(u8, errorInfo(known)[1], err_name)) {
            @compileError("Diagnostics.errorInfo missing explicit entry for error." ++ err_name);
        }
    }
}

/// Map any `zast` or custom error to its corresponding `Diagnostics.Code`.
///
/// Unknown custom errors map to `.invalid_descriptor`. Note that capture
/// validation failures return `IdentifierError` alongside a `Diagnostic` whose
/// `code` is `.invalid_capture`.
pub fn codeFromError(err: anyerror) Code {
    return errorInfo(err)[0];
}

/// Map any `zast` error to a human-readable diagnostic detail string.
pub fn errorDetail(err: anyerror) []const u8 {
    return errorInfo(err)[1];
}
