//! Structured diagnostic records and descriptor-graph paths for `zast` validation.
//!
//! Validation routines return ordinary Zig errors from `errors.Error` (and
//! `std.mem.Allocator.Error`) while optionally populating a `Diagnostic` that
//! identifies the exact failing descriptor path and machine-readable `Code`.
//!
//! ## Ownership and errors
//!
//! `Diagnostic` owns all memory it references, including cloned `path` slices,
//! cloned string payloads inside `PathSegment` variants, and `detail`. Callers
//! may release descriptor arenas immediately after validation and retain the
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
//! test "format a validation diagnostic path" {
//!     const allocator = std.testing.allocator;
//!     var diag = try Diagnostics.Diagnostic.init(
//!         allocator,
//!         .invalid_identifier,
//!         &.{
//!             .{ .declaration = "evaluate" },
//!             .{ .statement = 2 },
//!             .{ .slot = "binary.right" },
//!         },
//!         "invalid identifier spelling",
//!     );
//!     defer diag.deinit(allocator);
//!
//!     const path_text = try diag.formatPathAlloc(allocator);
//!     defer allocator.free(path_text);
//!     try std.testing.expectEqualStrings(
//!         "declaration(\"evaluate\") -> statements[2] -> binary.right",
//!         path_text,
//!     );
//! }
//! ```
//!
//! ### Expected result
//!
//! No text is printed. `path_text` equals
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

/// One step along a descriptor graph path from the validated root to a failing site.
///
/// String payloads are borrowed when constructing slices for `Diagnostic.init` and
/// deep-cloned inside an owned `Diagnostic`.
pub const PathSegment = union(enum) {
    /// Named top-level or nested declaration (formats as `declaration("name")`).
    declaration: []const u8,
    /// Named struct member (formats as `member("name")`).
    member: []const u8,
    /// Positional index in `StructDeclaration.members` (formats as `members[i]`).
    member_index: usize,
    /// Named container or initializer field (formats as `field("name")`).
    field: []const u8,
    /// Positional index in `fields` (formats as `fields[i]`).
    field_index: usize,
    /// Positional index in `FunctionDeclaration.parameters` (formats as `parameters[i]`).
    parameter: usize,
    /// Positional index in `Block.statements` (formats as `statements[i]`).
    statement: usize,
    /// Positional index in call or builtin `arguments` (formats as `arguments[i]`).
    argument: usize,
    /// Positional index in `array_init.elements` (formats as `elements[i]`).
    element: usize,
    /// Positional index in `ControlFlow.For.inputs` (formats as `inputs[i]`).
    for_input: usize,
    /// Positional index in `ControlFlow.For.captures` (formats as `captures[i]`).
    for_capture: usize,
    /// Positional index in `Expression.error_set_type` (formats as `error_set[i]`).
    error_name: usize,
    /// Positional index in `ControlFlow.Switch.prongs` (formats as `prongs[i]`).
    switch_prong: usize,
    /// Positional index in `ControlFlow.SwitchProng.items` (formats as `items[i]`).
    switch_item: usize,
    /// Named structural child slot (for example `binary.right` or `return_type`).
    slot: []const u8,

    /// Format this segment for human-readable diagnostic paths via `{f}`.
    pub fn format(self: PathSegment, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            inline .declaration, .member, .field => |name, tag| try writer.print(
                @tagName(tag) ++ "(\"{f}\")",
                .{std.zig.fmtString(name)},
            ),
            .member_index => |index| try writer.print("members[{d}]", .{index}),
            .field_index => |index| try writer.print("fields[{d}]", .{index}),
            .parameter => |index| try writer.print("parameters[{d}]", .{index}),
            .statement => |index| try writer.print("statements[{d}]", .{index}),
            .argument => |index| try writer.print("arguments[{d}]", .{index}),
            .element => |index| try writer.print("elements[{d}]", .{index}),
            .for_input => |index| try writer.print("inputs[{d}]", .{index}),
            .for_capture => |index| try writer.print("captures[{d}]", .{index}),
            .error_name => |index| try writer.print("error_set[{d}]", .{index}),
            .switch_prong => |index| try writer.print("prongs[{d}]", .{index}),
            .switch_item => |index| try writer.print("items[{d}]", .{index}),
            .slot => |name| try writer.writeAll(name),
        }
    }

    fn clone(self: PathSegment, allocator: Allocator) Allocator.Error!PathSegment {
        return switch (self) {
            inline .declaration, .member, .field, .slot => |text, tag| @unionInit(
                PathSegment,
                @tagName(tag),
                try allocator.dupe(u8, text),
            ),
            else => self,
        };
    }

    fn deinit(self: PathSegment, allocator: Allocator) void {
        switch (self) {
            .declaration, .member, .field, .slot => |text| allocator.free(text),
            else => {},
        }
    }
};

/// Self-contained diagnostic produced when validation or checked emission fails.
///
/// Owns `path`, every string inside `path`, and `detail`. Release with
/// `deinit(allocator)` using the allocator that created it.
pub const Diagnostic = struct {
    /// Machine-readable diagnostic category.
    code: Code,
    /// Ordered descriptor path from the validated root to the failing site.
    path: []const PathSegment,
    /// Human-readable description of why validation failed.
    detail: []const u8,

    /// Allocate a self-contained `Diagnostic` by cloning `path`, its strings, and `detail`.
    ///
    /// Leaves no allocations behind on `error.OutOfMemory`. Free the returned
    /// diagnostic with `deinit(allocator)`.
    pub fn init(
        allocator: Allocator,
        code: Code,
        path: []const PathSegment,
        detail: []const u8,
    ) Allocator.Error!Diagnostic {
        const owned_path = try allocator.alloc(PathSegment, path.len);
        var cloned_count: usize = 0;
        errdefer {
            for (owned_path[0..cloned_count]) |segment| segment.deinit(allocator);
            allocator.free(owned_path);
        }
        for (path, owned_path) |segment, *slot| {
            slot.* = try segment.clone(allocator);
            cloned_count += 1;
        }
        const owned_detail = try allocator.dupe(u8, detail);
        return .{
            .code = code,
            .path = owned_path,
            .detail = owned_detail,
        };
    }

    /// Release all path segments, cloned strings, and `detail` with `allocator`.
    ///
    /// Call at most once; invalidates `self.* = undefined`.
    pub fn deinit(self: *Diagnostic, allocator: Allocator) void {
        for (self.path) |segment| segment.deinit(allocator);
        allocator.free(self.path);
        allocator.free(self.detail);
        self.* = undefined;
    }

    /// Write the formatted path (`a -> b -> c`, or `<root>` when empty) to `writer`.
    pub fn formatPath(self: Diagnostic, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.path.len == 0) {
            try writer.writeAll("<root>");
            return;
        }
        for (self.path, 0..) |segment, index| {
            if (index != 0) try writer.writeAll(" -> ");
            try segment.format(writer);
        }
    }

    /// Format this diagnostic as `[code] path: detail` via `{f}`.
    pub fn format(self: Diagnostic, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("[{s}] ", .{@tagName(self.code)});
        try self.formatPath(writer);
        try writer.print(": {s}", .{self.detail});
    }

    /// Allocate and return the formatted path string owned by the caller.
    pub fn formatPathAlloc(self: Diagnostic, allocator: Allocator) Allocator.Error![]u8 {
        var buffer: std.Io.Writer.Allocating = .init(allocator);
        errdefer buffer.deinit();
        self.formatPath(&buffer.writer) catch return error.OutOfMemory;
        return buffer.toOwnedSlice();
    }

    /// Allocate and return the complete formatted diagnostic (`[code] path: detail`).
    pub fn formatAlloc(self: Diagnostic, allocator: Allocator) Allocator.Error![]u8 {
        return std.fmt.allocPrint(allocator, "{f}", .{self});
    }
};

/// Map any non-allocation `zast` error to its corresponding `Diagnostics.Code`.
///
/// Note that capture validation failures return `IdentifierError` alongside a
/// `Diagnostic` whose `code` is `.invalid_capture`.
pub fn codeFromError(err: errors.Error) Code {
    return switch (err) {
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
        error.InvalidComptimeDeclaration,
        error.MissingBackingType,
        error.MissingFieldType,
        error.NonContiguousFields,
        error.UnexpectedBackingType,
        error.MissingParameterName,
        error.MissingParameterType,
        error.ConflictingParameterType,
        error.ConflictingParameterModifier,
        error.InvalidFunctionModifier,
        error.UnexpectedFunctionBody,
        error.ParameterCountMismatch,
        error.EmptyForInputs,
        error.CaptureCountMismatch,
        error.UnexpectedElseCapture,
        error.InvalidBranchStatement,
        error.InvalidSwitchProng,
        error.UnexpectedEnumFieldType,
        error.MissingTokenSpelling,
        => .invalid_descriptor,
    };
}
