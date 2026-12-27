//! Preflight descriptor-graph validation, structured diagnostics, and post-emission AST checks.
//!
//! `Validation` provides two independent safety layers alongside the nested
//! `Diagnostics` namespace (also re-exported at the package root as
//! `zast.Diagnostics`):
//!
//! 1. **Preflight descriptor validation** (`validate`, accepting a tagged
//!    `Target` with optional `Options.declaration_name` for named root
//!    declarations): walks borrowed descriptor graphs in `O(|V| + |E|)` time
//!    using three-color DFS with memoized subtree metrics. Detects pointer and
//!    slice cycles (`CycleDetected`), excessive nesting (`DepthLimitExceeded`),
//!    exponential shared-DAG expansion (`NodeBudgetExceeded`), malformed token
//!    spellings (`IdentifierError`, `LiteralError`), unsupported qualifiers
//!    (`UnsupportedPointerQualifier`), invalid enum field types
//!    (`UnexpectedEnumFieldType`), opaque descriptors under `.reject`
//!    (`OpaqueDescriptorUnchecked`), and all descriptor-level structural rules
//!    (`DescriptorError`) before any AST buffer is mutated.
//! 2. **Post-emission AST invariant validation** (`validateAstInvariants`):
//!    performs a zero-allocation structural audit of an `AstContext` before
//!    finalization or rendering, checking root presence, node/token/source/extra
//!    bounds, monotonic token offsets, absence of stray `.eof` tokens, valid
//!    declaration indices, and filled `ChildNodes` slots (`InvalidAstInvariant`).
//!
//! ## Ownership and errors
//!
//! Preflight functions allocate temporary traversal tables using `allocator` and
//! free them before returning. When `diagnostic_out` is non-null, it is reset to
//! `null` on entry and populated on any non-allocation validation error with an
//! owned `Diagnostics.Diagnostic` that the caller frees with `deinit(allocator)`.
//! `error.OutOfMemory` always propagates directly without constructing a
//! diagnostic.
//!
//! `validateAstInvariants` allocates nothing and mutates nothing.
//!
//! ## Example
//!
//! Save as `example_test.zig` in `zast/` and run
//! `zig test --dep zast -Mroot=example_test.zig -Mzast=src/root.zig`.
//!
//! ```zig
//! const std = @import("std");
//! const zast = @import("zast");
//!
//! test "validate a shared expression DAG" {
//!     const allocator = std.testing.allocator;
//!     const leaf: zast.Expression = .{ .identifier = "wire" };
//!     const doubled: zast.Expression = .{ .binary = .{
//!         .operator = .add,
//!         .left = &leaf,
//!         .right = &leaf,
//!     } };
//!     const report = try zast.Validation.validate(
//!         allocator,
//!         .{ .expression = &doubled },
//!         .{},
//!         null,
//!     );
//!     try std.testing.expectEqual(@as(usize, 2), report.unique_nodes);
//!     try std.testing.expectEqual(@as(usize, 1), report.max_depth_seen);
//!     try std.testing.expectEqual(@as(usize, 3), report.estimated_emitted_nodes);
//! }
//! ```
//!
//! ### Expected result
//!
//! No text is printed. `report` records 2 unique nodes (`doubled` and `leaf`),
//! max depth 1, and 3 estimated emitted AST nodes after shared-DAG expansion.

const std = @import("std");
const descriptor_check = @import("descriptor_check.zig");
const errors = @import("errors.zig");
const AstContext = @import("AstContext.zig");
const Block = @import("Block.zig");
const Container = @import("Container.zig");
const ControlFlow = @import("ControlFlow.zig");
const Declaration = @import("Declaration.zig");
const Expression = @import("Expression.zig").Expression;
const Field = @import("Field.zig");
const FunctionDeclaration = @import("FunctionDeclaration.zig");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const NameRole = descriptor_check.NameRole;
const NodeKey = descriptor_check.NodeKey;
const Segment = descriptor_check.Segment;

/// Graph-validation error domain (`errors.ValidationError`).
pub const Error = errors.ValidationError;

/// Combined error set returned by preflight descriptor validators.
pub const CheckError = Allocator.Error || errors.Error;

/// Structured diagnostic records and descriptor-graph paths for `zast` validation.
///
/// Validation routines return ordinary Zig errors from `errors.Error` (and
/// `std.mem.Allocator.Error`) while optionally populating a `Diagnostic` that
/// identifies the exact failing descriptor path and machine-readable `Code`.
///
/// ## Ownership and errors
///
/// `Diagnostic` owns its formatted `path` and `detail` strings. Callers may
/// release descriptor arenas immediately after validation and retain the
/// `Diagnostic` until calling `deinit(allocator)` with the same allocator.
///
/// Allocation failures (`error.OutOfMemory`) always propagate directly and are
/// never converted into a `Diagnostic`.
///
/// ## Example
///
/// Save as `example_test.zig` in `zast/` and run
/// `zig test --dep zast -Mroot=example_test.zig -Mzast=src/root.zig`.
///
/// ```zig
/// const std = @import("std");
/// const Diagnostics = @import("zast").Diagnostics;
///
/// test "format a validation diagnostic" {
///     const allocator = std.testing.allocator;
///     var diag = try Diagnostics.Diagnostic.init(
///         allocator,
///         .invalid_identifier,
///         "declaration(\"evaluate\") -> statements[2] -> binary.right",
///         "invalid identifier spelling",
///     );
///     defer diag.deinit(allocator);
///
///     try std.testing.expectEqualStrings(
///         "declaration(\"evaluate\") -> statements[2] -> binary.right",
///         diag.path,
///     );
/// }
/// ```
///
/// ### Expected result
///
/// No text is printed. `diag.path` equals
/// `declaration("evaluate") -> statements[2] -> binary.right`.
pub const Diagnostics = struct {
    /// Stable machine-readable category for a validation, lifecycle, or invariant failure.
    pub const Code = enum {
        /// Structural descriptor error (missing field/parameter type, non-contiguous fields,
        /// invalid branch statement, missing/unexpected backing type, incompatible enum field
        /// type, or invalid function/parameter modifier or extern body).
        invalid_descriptor,
        /// Empty or malformed identifier or builtin spelling.
        invalid_identifier,
        /// Malformed integer, float, string, multiline string, character, doc-comment,
        /// `extern` library, or `test`-name literal spelling.
        invalid_literal,
        /// Empty, primitive, or malformed capture spelling in `if`, `for`, `while`,
        /// `catch`, or `switch`.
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
        const Self = @This();

        /// Machine-readable diagnostic category.
        code: Diagnostics.Code,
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
            code: Diagnostics.Code,
            path: []const u8,
            detail: []const u8,
        ) Allocator.Error!Self {
            const owned_path = try allocator.dupe(u8, path);
            errdefer allocator.free(owned_path);
            return initOwned(allocator, code, owned_path, detail);
        }

        /// Construct a `Diagnostic` taking ownership of `owned_path` on success and cloning
        /// `detail`.
        pub fn initOwned(
            allocator: Allocator,
            code: Diagnostics.Code,
            owned_path: []const u8,
            detail: []const u8,
        ) Allocator.Error!Self {
            return .{ .code = code, .path = owned_path, .detail = try allocator.dupe(u8, detail) };
        }

        /// Release `path` and `detail` with `allocator`.
        ///
        /// Call at most once; invalidates `self.* = undefined`.
        pub fn deinit(self: *Self, allocator: Allocator) void {
            allocator.free(self.path);
            allocator.free(self.detail);
            self.* = undefined;
        }

        /// Format this diagnostic as `[code] path: detail` via `{f}`.
        pub fn format(self: Self, writer: *std.Io.Writer) std.Io.Writer.Error!void {
            const path = if (self.path.len == 0) "<root>" else self.path;
            try writer.print("[{s}] {s}: {s}", .{ @tagName(self.code), path, self.detail });
        }

        /// Allocate and return the complete formatted diagnostic (`[code] path: detail`).
        pub fn formatAlloc(self: Self, allocator: Allocator) Allocator.Error![]u8 {
            return std.fmt.allocPrint(allocator, "{f}", .{self});
        }
    };

    /// Map any `zast` or custom error to its corresponding `Diagnostics.Code`.
    ///
    /// Unknown custom errors map to `.invalid_descriptor`. Note that capture
    /// validation failures return `IdentifierError` alongside a `Diagnostic` whose
    /// `code` is `.invalid_capture`.
    pub fn codeFromError(err: anyerror) Diagnostics.Code {
        return switch (err) {
            error.IndexOverflow => .index_overflow,
            error.MissingRootNode, error.InvalidRootNode => .invalid_lifecycle,
            error.InvalidLifecycle => .invalid_lifecycle,
            error.InvalidAstInvariant => .invalid_ast_invariant,
            error.EmptyIdentifier, error.InvalidIdentifier => .invalid_identifier,
            error.InvalidLiteral => .invalid_literal,
            error.CycleDetected => .cycle_detected,
            error.DepthLimitExceeded => .depth_limit_exceeded,
            error.NodeBudgetExceeded => .node_budget_exceeded,
            error.OpaqueDescriptorUnchecked => .opaque_descriptor_unchecked,
            error.UnsupportedPointerQualifier => .unsupported_descriptor,
            else => .invalid_descriptor,
        };
    }

    /// Map any `zast` error to a human-readable diagnostic detail string.
    pub fn errorDetail(err: anyerror) []const u8 {
        return switch (err) {
            error.IndexOverflow => "AST index or count exceeds u32 bounds",
            error.MissingRootNode => "context has no root node (nodes.len == 0)",
            error.InvalidRootNode => "node zero is not .root",
            error.InvalidLifecycle => "context is not building or already has .eof",
            error.MissingTokenSpelling => "token tag requires an explicit spelling",
            error.InvalidAstInvariant => "AST violates an invariant",
            error.InvalidComptimeDeclaration => "comptime var requires private local var",
            error.InvalidDeclaration => "invalid declaration modifier, clause, or initializer",
            error.MissingBackingType => "enum requires an explicit backing_type",
            error.MissingFieldType => "field requires a type_expression",
            error.MissingParameterName => "named function parameter requires a name",
            error.InvalidFunctionModifier => "invalid function modifier or clause",
            error.UnexpectedFunctionBody => "extern function cannot specify a body",
            error.ParameterCountMismatch => "emitted parameter count diverged",
            error.NonContiguousFields => "container fields must be one contiguous group",
            error.UnexpectedBackingType => "only packed structs allow backing_type",
            error.InvalidFieldQualifier => "invalid comptime or align field qualifier",
            error.EmptyForInputs => "for loop requires at least one input",
            error.CaptureCountMismatch => "for loop capture count must match inputs",
            error.InvalidBranchStatement => "invalid statement kind in branch",
            error.InvalidSwitchProng => "switch prong items must be null or non-empty",
            error.EmptyIdentifier => "identifier spelling must not be empty",
            error.InvalidIdentifier => "invalid Zig identifier or builtin spelling",
            error.InvalidLiteral => "invalid Zig literal spelling",
            error.CycleDetected => "cycle detected in descriptor graph",
            error.DepthLimitExceeded => "descriptor nesting exceeds max_depth",
            error.NodeBudgetExceeded => "estimated emitted AST nodes exceed max_emitted_nodes",
            error.OpaqueDescriptorUnchecked => "opaque Expression.fromType descriptor " ++
                "cannot be validated under reject policy",
            error.UnsupportedPointerQualifier => "C pointer rejects allowzero",
            error.UnexpectedEnumFieldType => "enum fields cannot have type_expression",
            else => @errorName(err),
        };
    }

    comptime {
        for (@typeInfo(errors.Error).error_set.error_names.?) |err_name| {
            const known: anyerror = @field(errors.Error, err_name);
            if (std.mem.eql(u8, errorDetail(known), err_name))
                @compileError("errorDetail missing explicit entry for error." ++ err_name);
        }
    }
};

/// Convenience alias for `Diagnostics.Diagnostic`.
pub const Diagnostic = Diagnostics.Diagnostic;

/// Convenience alias for `Diagnostics.Code`.
pub const Code = Diagnostics.Code;

/// Policy governing opaque custom descriptors (`Expression.fromType` and custom
/// root emitters) whose internal structure cannot be inspected by `Validation`.
pub const OpaquePolicy = enum {
    /// Permit opaque descriptors as unchecked leaves and count them in
    /// `Report.opaque_nodes_seen` without falsely claiming internal validation.
    allow_trusted,
    /// Reject any opaque descriptor with `error.OpaqueDescriptorUnchecked`.
    reject,
};

/// Configuration limits and policies for preflight descriptor graph validation.
pub const Options = struct {
    /// Optional root declaration name; when non-null, validates the name as a
    /// binding identifier and prefixes diagnostic paths with `declaration("<name>")`.
    declaration_name: ?[]const u8 = null,
    /// Maximum nesting depth from the validated root before `DepthLimitExceeded`.
    max_depth: usize = 512,
    /// Maximum estimated emitted AST node count (after shared-DAG expansion)
    /// before `NodeBudgetExceeded`.
    max_emitted_nodes: usize = 1_000_000,
    /// Validate identifier, builtin, literal, and capture spellings when `true`.
    validate_token_spellings: bool = true,
    /// How opaque custom descriptors (`Expression.fromType` and custom root
    /// emitters) are treated during preflight validation.
    opaque_policy: OpaquePolicy = .allow_trusted,
};

/// Summary metrics collected during a successful preflight validation pass.
pub const Report = struct {
    /// Distinct descriptor nodes visited across the validated graph.
    unique_nodes: usize = 0,
    /// Deepest nesting depth observed across all paths from the root.
    max_depth_seen: usize = 0,
    /// Estimated emitted AST node count after expanding shared DAG references.
    estimated_emitted_nodes: usize = 0,
    /// Expanded count of opaque custom descriptor occurrences encountered.
    opaque_nodes_seen: usize = 0,
};

/// Concrete descriptor root passed to `Validation.validate`.
///
/// Pointer variants preserve root pointer identity so direct self-cycles are
/// detected on the first back-edge. Use `.opaque_custom` for user-defined root
/// emitters governed by `Options.opaque_policy`.
pub const Target = union(enum) {
    /// Named or standalone `const`/`var` declaration descriptor.
    declaration: *const Declaration,
    /// Top-level or nested `test` declaration descriptor.
    @"test": *const Declaration.Test,
    /// `struct`, `union`, or `enum` container descriptor.
    container: *const Container,
    /// Named function declaration descriptor.
    function: *const FunctionDeclaration,
    /// Standalone expression descriptor.
    expression: *const Expression,
    /// Standalone statement block descriptor.
    block: *const Block,
    /// Custom user-defined root emitter whose internals cannot be inspected.
    opaque_custom,
};

/// Validate a descriptor graph starting at `target`.
///
/// Pass a tagged `Target` (for example `.{ .expression = &expr }` or
/// `.{ .container = &record }`, or `.opaque_custom` for custom root emitters).
/// When `options.declaration_name` is non-null, validates the name as a binding
/// identifier and prefixes diagnostic paths with `declaration("<name>")`.
///
/// Resets `diagnostic_out.*` to `null` when provided and populates an owned
/// `Diagnostic` on any non-allocation error.
pub fn validate(
    allocator: Allocator,
    target: Target,
    options: Options,
    diagnostic_out: ?*?Diagnostic,
) CheckError!Report {
    if (diagnostic_out) |slot| slot.* = null;
    var validator: Validator = .{
        .allocator = allocator,
        .options = options,
        .diagnostic_out = diagnostic_out,
    };
    defer validator.deinit();

    if (options.declaration_name) |name| {
        try validator.pushPath(.{ .named = .{ "declaration", name } });
        try validator.checkName(null, .binding, name);
    }

    _ = switch (target) {
        .opaque_custom => try validator.visitOpaque(0),
        inline else => |ptr| try validator.visitValue(ptr, 0),
    };
    return validator.totals;
}

/// Verify structural AST buffer invariants on an unfinalized `AstContext`.
///
/// Pure, zero-allocation read-only check invoked automatically by
/// `AstContext.finishOwned` (and `finish`) before finalization transfers buffers.
/// Checks:
///
/// - Node zero exists (`MissingRootNode`), has tag `.root` (`InvalidRootNode`),
///   and has `main_token == 0` (`InvalidAstInvariant`).
/// - No non-root node has tag `.root`; every non-root node has an in-bounds
///   `main_token`, valid child node indices (rejecting root `0` and unfilled
///   `ChildNodes` `.none` sentinels), and valid `extra_data` indices/ranges
///   matching Zig `0.17.0` layouts.
/// - Every token is non-`.eof` with monotonically non-decreasing byte offsets
///   within `source.items.len`.
/// - Every registered root declaration in `declarations` is a valid non-root node.
///
/// Covers all Zig `0.17.0` `Ast.Node.Tag` layouts (including nodes produced by
/// trusted custom `Expression.fromType` emitters). Does not check node-graph
/// acyclicity or Zig syntax/semantics.
pub const validateAstInvariants = AstInvariants.validate;

/// Zero-allocation structural AST buffer verifier isolated from descriptor-graph DFS.
pub const AstInvariants = struct {
    const ContextError = errors.ContextError;
    const DataField = std.meta.FieldEnum(Ast.Node.Data);
    const ExtraIdx = Ast.ExtraIndex;
    const NodeTag = Ast.Node.Tag;

    /// Verify structural AST buffer invariants on an unfinalized `AstContext`.
    ///
    /// See `Validation.validateAstInvariants` for the complete list of checked invariants.
    pub fn validate(context: *const AstContext) ContextError!void {
        const node_count = context.nodes.len;
        if (node_count == 0) return error.MissingRootNode;
        const node_tags = context.nodes.items(.tag);
        const main_tokens = context.nodes.items(.main_token);
        const node_data = context.nodes.items(.data);
        if (node_tags[0] != .root) return error.InvalidRootNode;
        if (main_tokens[0] != 0) return error.InvalidAstInvariant;

        const token_tags = context.tokens.items(.tag);
        const token_starts = context.tokens.items(.start);
        var prev_start: Ast.ByteOffset = 0;
        for (token_tags, token_starts) |tok_tag, tok_start| {
            if (tok_tag == .eof or tok_start > context.source.items.len or tok_start < prev_start)
                return error.InvalidAstInvariant;
            prev_start = tok_start;
        }

        const bounds: AstBounds = .{
            .node_count = node_count,
            .token_count = token_tags.len,
            .extra = context.extra_data.items,
        };
        try bounds.nodeWords(context.declarations.items);
        for (1..node_count) |node_index| {
            try bounds.token(main_tokens[node_index]);
            try bounds.nodeData(node_tags[node_index], node_data[node_index]);
        }
    }

    const node_layouts: std.EnumArray(NodeTag, ?DataField) = buildNodeLayouts();

    fn baseNodeLayout(tag: NodeTag) ?DataField {
        return switch (tag) {
            .optional_type, .deref, .@"errdefer", .@"defer" => .node,
            .@"suspend", .@"resume", .@"comptime", .@"nosuspend" => .node,
            .@"return" => .opt_node,
            .assign, .fn_decl, .array_type, .array_init_one, .error_union => .node_and_node,
            .@"catch", .array_access, .if_simple, .while_simple, .for_simple => .node_and_node,
            .slice_open, .switch_range, .container_field_align => .node_and_node,
            .simple_var_decl, .fn_proto_simple, .block_two => .opt_node_and_opt_node,
            .builtin_call_two, .struct_init_dot_two, .array_init_dot_two => .opt_node_and_opt_node,
            .container_decl_two, .tagged_union_two => .opt_node_and_opt_node,
            .aligned_var_decl, .container_field_init, .call_one => .node_and_opt_node,
            .struct_init_one, .for_range => .node_and_opt_node,
            .ptr_type_aligned, .ptr_type_sentinel, .switch_case_one => .opt_node_and_node,
            .grouped_expression, .field_access, .unwrap_optional => .node_and_token,
            .asm_simple, .asm_input => .node_and_token,
            .asm_output => .opt_node_and_token,
            .anyframe_type => .token_and_node,
            .test_decl => .opt_token_and_node,
            .error_set_decl, .multiline_string_literal => .token_and_token,
            .@"break", .@"continue" => .opt_token_and_opt_node,
            .block, .builtin_call, .struct_init_dot, .array_init_dot => .extra_range,
            .container_decl, .tagged_union => .extra_range,
            .fn_proto_multi, .global_var_decl, .local_var_decl => .extra_and_opt_node,
            .fn_proto_one, .fn_proto => .extra_and_opt_node,
            .ptr_type, .ptr_type_bit_range, .switch_case, .assign_destructure => .extra_and_node,
            .call, .struct_init, .array_init, .container_decl_arg => .node_and_extra,
            .@"switch", .tagged_union_enum_tag, .array_type_sentinel => .node_and_extra,
            .slice, .slice_sentinel, .@"if", .while_cont, .@"while" => .node_and_extra,
            .container_field, .@"asm" => .node_and_extra,
            .@"for" => .@"for",
            else => null,
        };
    }

    fn buildNodeLayouts() std.EnumArray(NodeTag, ?DataField) {
        @setEvalBranchQuota(4_000);
        var table = std.EnumArray(NodeTag, ?DataField).initFill(null);
        inline for (.{
            .{ Expression.BinaryOperator, "", DataField.node_and_node },
            .{ Block.CompoundAssignOperator, "assign_", DataField.node_and_node },
            .{ Expression.UnaryOperator, "", DataField.node },
        }) |spec| {
            for (@typeInfo(spec[0]).@"enum".field_names) |name|
                table.set(@field(NodeTag, spec[1] ++ name), spec[2]);
        }
        for (std.meta.tags(NodeTag)) |tag|
            if (baseNodeLayout(tag)) |field| table.set(tag, field);
        for (std.meta.tags(NodeTag)) |tag| {
            if (table.get(tag) != null) continue;
            switch (tag) {
                .root, .identifier, .number_literal, .string_literal, .char_literal => continue,
                .enum_literal, .anyframe_literal, .unreachable_literal, .error_value => continue,
                else => {},
            }
            const name = @tagName(tag);
            const base_name: []const u8 = derived_blk: {
                if (std.mem.startsWith(u8, name, "switch_case_inline"))
                    break :derived_blk "switch_case" ++ name["switch_case_inline".len..];
                for ([_][]const u8{ "_comma", "_trailing", "_semicolon" }) |suffix|
                    if (std.mem.endsWith(u8, name, suffix))
                        break :derived_blk name[0 .. name.len - suffix.len];
                @compileError("missing Ast.Node.Tag layout: " ++ name);
            };
            table.set(tag, table.get(@field(NodeTag, base_name)) orelse
                @compileError("missing base layout: " ++ name));
        }
        return table;
    }

    fn extraStructFor(comptime tag: NodeTag) type {
        const raw = @tagName(tag);
        var buf: [raw.len]u8 = undefined;
        var len: usize = 0;
        var upper = true;
        for (raw) |byte| {
            if (byte == '_') {
                upper = true;
                continue;
            }
            buf[len] = if (upper) std.ascii.toUpper(byte) else byte;
            len += 1;
            upper = false;
        }
        const name = buf[0..len];
        return if (@hasDecl(Ast.Node, name)) @field(Ast.Node, name) else Ast.Node.SubRange;
    }

    const AstBounds = struct {
        node_count: usize,
        token_count: usize,
        extra: []const u32,

        fn nodeWord(self: AstBounds, word: u32) ContextError!void {
            if (word == 0 or word >= self.node_count) return error.InvalidAstInvariant;
        }

        fn nodeWords(self: AstBounds, words: []const u32) ContextError!void {
            for (words) |word| try self.nodeWord(word);
        }

        fn token(self: AstBounds, index: Ast.TokenIndex) ContextError!void {
            if (index >= self.token_count) return error.InvalidAstInvariant;
        }

        fn extraSlice(self: AstBounds, idx: ExtraIdx, count: usize) ContextError![]const u32 {
            const start: usize = @backingInt(idx);
            if (start > self.extra.len or count > self.extra.len - start)
                return error.InvalidAstInvariant;
            return self.extra[start .. start + count];
        }

        fn subRange(self: AstBounds, range: Ast.Node.SubRange) ContextError!void {
            const start: usize = @backingInt(range.start);
            const end: usize = @backingInt(range.end);
            if (start > end or end > self.extra.len) return error.InvalidAstInvariant;
            try self.nodeWords(self.extra[start..end]);
        }

        fn validateField(self: AstBounds, value: anytype) ContextError!void {
            switch (@TypeOf(value)) {
                Ast.Node.Index => try self.nodeWord(@backingInt(value)),
                Ast.Node.OptionalIndex => if (value.unwrap()) |idx|
                    try self.nodeWord(@backingInt(idx)),
                Ast.TokenIndex => try self.token(value),
                Ast.OptionalTokenIndex => if (value.unwrap()) |idx| try self.token(idx),
                Ast.Node.SubRange => try self.subRange(value),
                else => inline for (value) |elem| try self.validateField(elem),
            }
        }

        fn validateExtra(self: AstBounds, tag: NodeTag, idx: ExtraIdx) ContextError!void {
            @setEvalBranchQuota(4_000);
            switch (tag) {
                .assign_destructure => {
                    const count_word = (try self.extraSlice(idx, 1))[0];
                    if (count_word == 0) return error.InvalidAstInvariant;
                    const start: ExtraIdx = @fromBackingInt(@backingInt(idx) + 1);
                    try self.nodeWords(try self.extraSlice(start, count_word));
                },
                inline else => |active| {
                    const field = comptime node_layouts.get(active);
                    if (comptime field != .extra_and_opt_node and
                        field != .extra_and_node and field != .node_and_extra) unreachable;
                    const Extra = comptime extraStructFor(active);
                    const field_types = @typeInfo(Extra).@"struct".field_types;
                    const words = try self.extraSlice(idx, field_types.len);
                    comptime var offset: usize = 0;
                    inline while (offset < field_types.len) {
                        const FieldType = field_types[offset];
                        if (FieldType == ExtraIdx) {
                            comptime std.debug.assert(offset + 1 < field_types.len and
                                field_types[offset + 1] == ExtraIdx);
                            try self.subRange(.{
                                .start = @fromBackingInt(words[offset]),
                                .end = @fromBackingInt(words[offset + 1]),
                            });
                            offset += 2;
                        } else {
                            const val: FieldType = if (FieldType == Ast.TokenIndex)
                                words[offset]
                            else
                                @fromBackingInt(words[offset]);
                            try self.validateField(val);
                            offset += 1;
                        }
                    }
                },
            }
        }

        fn nodeData(self: AstBounds, tag: NodeTag, data: Ast.Node.Data) ContextError!void {
            if (tag == .root) return error.InvalidAstInvariant;
            const field = node_layouts.get(tag) orelse return;
            switch (field) {
                .token_and_token => {
                    try self.validateField(data.token_and_token);
                    if (data.token_and_token[0] > data.token_and_token[1])
                        return error.InvalidAstInvariant;
                },
                inline .extra_and_opt_node, .extra_and_node, .node_and_extra => |active| {
                    const pair = @field(data, @tagName(active));
                    const extra_slot = comptime @intFromBool(active == .node_and_extra);
                    try self.validateExtra(tag, pair[extra_slot]);
                    try self.validateField(pair[1 - extra_slot]);
                },
                .@"for" => {
                    const extra_index, const for_info = data.@"for";
                    if (for_info.inputs == 0) return error.InvalidAstInvariant;
                    const count = @as(usize, for_info.inputs) + 1 +
                        @intFromBool(for_info.has_else);
                    try self.nodeWords(try self.extraSlice(extra_index, count));
                },
                inline else => |active| try self.validateField(@field(data, @tagName(active))),
            }
        }
    };
};

const Metrics = struct {
    const visiting: Metrics = .{ .max_depth = std.math.maxInt(usize) };

    max_depth: usize = 0,
    emitted_nodes: usize = 0,
    opaque_nodes: usize = 0,

    fn merge(self: *Metrics, child: Metrics, depth_step: usize) void {
        self.max_depth = @max(self.max_depth, depth_step +| child.max_depth);
        self.emitted_nodes +|= child.emitted_nodes;
        self.opaque_nodes +|= child.opaque_nodes;
    }
};

const VisitToken = struct { key: NodeKey, slot: *Metrics, cap: u32 };
const VisitResult = union(enum) { cached: Metrics, entered: VisitToken };

const Validator = struct {
    pub const Error = CheckError;
    const Self = @This();
    const check = descriptor_check;

    allocator: Allocator,
    options: Options,
    diagnostic_out: ?*?Diagnostic,
    states: NodeKey.Map(Metrics) = .empty,
    path: std.ArrayList(Segment) = .empty,
    totals: Report = .{},

    fn deinit(self: *Self) void {
        self.states.deinit(self.allocator);
        self.path.deinit(self.allocator);
    }

    fn pushPath(self: *Self, segment: Segment) Allocator.Error!void {
        if (self.diagnostic_out != null) try self.path.append(self.allocator, segment);
    }

    fn popPath(self: *Self) void {
        if (self.diagnostic_out != null) _ = self.path.pop();
    }

    fn recordDiag(
        self: *Self,
        segments: []const Segment,
        err: errors.Error,
        opt_code: ?Code,
    ) Allocator.Error!void {
        const slot = self.diagnostic_out orelse return;
        const path = if (self.path.items.len == 0 and segments.len == 0)
            try self.allocator.dupe(u8, "<root>")
        else path_blk: {
            var out: std.Io.Writer.Allocating = .init(self.allocator);
            errdefer out.deinit();
            var first = true;
            for ([_][]const Segment{ self.path.items, segments }) |list| for (list) |seg| {
                if (!first) out.writer.writeAll(" -> ") catch return error.OutOfMemory;
                seg.format(&out.writer) catch return error.OutOfMemory;
                first = false;
            };
            break :path_blk try out.toOwnedSlice();
        };
        errdefer self.allocator.free(path);
        const code = opt_code orelse Diagnostics.codeFromError(err);
        slot.* = try Diagnostic.initOwned(self.allocator, code, path, Diagnostics.errorDetail(err));
    }

    fn failWithCode(self: *Self, segs: []const Segment, err: errors.Error, code: ?Code) CheckError {
        self.recordDiag(segs, err, code) catch |alloc| return alloc;
        return err;
    }

    pub fn fail(self: *Self, segments: []const Segment, err: errors.Error) CheckError {
        return self.failWithCode(segments, err, null);
    }

    fn enterDepth(self: *Self, depth: usize) CheckError!void {
        if (depth > self.options.max_depth) return self.fail(&.{}, error.DepthLimitExceeded);
        self.totals.max_depth_seen = @max(self.totals.max_depth_seen, depth);
    }

    fn addEmittedNodes(self: *Self, count: usize) CheckError!void {
        self.totals.estimated_emitted_nodes +|= count;
        if (self.totals.estimated_emitted_nodes > self.options.max_emitted_nodes)
            return self.fail(&.{}, error.NodeBudgetExceeded);
    }

    fn beginNode(self: *Self, cost: usize) CheckError!Metrics {
        self.totals.unique_nodes += 1;
        try self.addEmittedNodes(cost);
        return .{ .emitted_nodes = cost };
    }

    fn beginVisit(self: *Self, key: NodeKey, depth: usize) CheckError!VisitResult {
        const gop = try self.states.getOrPut(self.allocator, key);
        const slot = gop.value_ptr;
        if (gop.found_existing) {
            if (slot.max_depth == Metrics.visiting.max_depth)
                return self.fail(&.{}, error.CycleDetected);
            try self.enterDepth(depth +| slot.max_depth);
            try self.addEmittedNodes(slot.emitted_nodes);
            self.totals.opaque_nodes_seen +|= slot.opaque_nodes;
            return .{ .cached = slot.* };
        }
        slot.* = Metrics.visiting;
        return .{ .entered = .{ .key = key, .slot = slot, .cap = self.states.capacity() } };
    }

    fn finishVisit(self: *Self, token: VisitToken, metrics: Metrics) void {
        const slot = if (self.states.capacity() == token.cap)
            token.slot
        else
            self.states.getPtr(token.key).?;
        slot.* = metrics;
    }

    fn checkName(self: *Self, seg: ?Segment, role: NameRole, maybe: ?[]const u8) CheckError!void {
        const spelling = maybe orelse return;
        if (!self.options.validate_token_spellings) return;
        check.validateNameRole(role, spelling) catch |err| {
            const code: Code = if (role == .capture) .invalid_capture else .invalid_identifier;
            return self.failWithCode(if (seg) |item| &.{item} else &.{}, err, code);
        };
    }

    fn checkSlot(self: *Self, slot: []const u8, role: NameRole, text: ?[]const u8) CheckError!void {
        return self.checkName(.{ .slot = slot }, role, text);
    }

    fn checkNamed(
        self: *Self,
        comptime plural: []const u8,
        role: NameRole,
        name: []const u8,
        index: usize,
    ) CheckError!Segment {
        try self.checkName(.{ .indexed = .{ plural, index } }, role, name);
        return check.namedOrIndexed(plural[0 .. plural.len - 1], plural, name, index);
    }

    const SpellingKind = enum { doc, extern_lib };

    fn checkSpelling(self: *Self, comptime kind: SpellingKind, value: anytype) CheckError!void {
        if (!self.options.validate_token_spellings) return;
        const result = if (kind == .doc) check.docComment(value) else check.externLibrary(value);
        const slot = if (kind == .doc) "doc_comment" else "modifier.extern";
        result catch |err| return self.fail(&.{.{ .slot = slot }}, err);
    }

    fn mergeAt(
        self: *Self,
        metrics: *Metrics,
        segment: Segment,
        target: anytype,
        depth: usize,
        step: usize,
    ) CheckError!void {
        try self.pushPath(segment);
        defer self.popPath();
        metrics.merge(try self.visitValue(target, depth + step), step);
    }

    fn mergeChild(
        self: *Self,
        metrics: *Metrics,
        slot: []const u8,
        target: anytype,
        depth: usize,
    ) CheckError!void {
        switch (@typeInfo(@TypeOf(target))) {
            .void => return,
            .optional => if (target) |inner|
                return self.mergeChild(metrics, slot, inner, depth)
            else
                return,
            else => if (@TypeOf(target) == Expression.PointerType.Kind) return switch (target) {
                inline else => |payload| self.mergeChild(metrics, slot, payload, depth),
            },
        }
        return self.mergeAt(metrics, .{ .slot = slot }, target, depth, 1);
    }

    fn visitOpaque(self: *Self, depth: usize) CheckError!Metrics {
        if (self.options.opaque_policy == .reject)
            return self.fail(&.{}, error.OpaqueDescriptorUnchecked);
        try self.enterDepth(depth);
        var metrics = try self.beginNode(1);
        self.totals.opaque_nodes_seen += 1;
        metrics.opaque_nodes = 1;
        return metrics;
    }

    fn visitStructFields(
        self: *Self,
        metrics: *Metrics,
        comptime prefix: []const u8,
        value: anytype,
        depth: usize,
    ) CheckError!void {
        const ParentType = @TypeOf(value);
        inline for (@typeInfo(ParentType).@"struct".field_names) |field_name| {
            const field_val = @field(value, field_name);
            const FieldType = @TypeOf(field_val);
            const Inner = if (@typeInfo(FieldType) == .optional)
                @typeInfo(FieldType).optional.child
            else
                FieldType;
            const inner_info = @typeInfo(Inner);
            const is_slice = inner_info == .pointer and inner_info.pointer.size == .slice;
            const slot = prefix ++ field_name;
            if (comptime std.mem.eql(u8, field_name, "doc_comment")) {
                try self.checkSpelling(.doc, field_val);
            } else if (FieldType == Declaration.Modifier) {
                // Validated in visitDecl.
            } else if (FieldType == Expression.Initializer.Entries) {
                switch (field_val) {
                    inline else => |items| try self.mergeSlice(metrics, items, "elements", depth),
                }
            } else if (FieldType == Expression.Postfix.Operation) switch (field_val) {
                .deref, .unwrap_optional => {},
                .field => |name| try self.checkSlot("postfix.field", .identifier, name),
                .index => |idx| try self.mergeChild(metrics, "postfix.index", idx, depth),
                .slice => |ptr| metrics.merge(try self.visitValue(ptr, depth), 0),
            } else if (Inner == []const u8) {
                const role = comptime check.stringFieldRole(ParentType, field_name);
                try self.checkSlot(slot, role, field_val);
            } else if (FieldType == ?ControlFlow.Capture) {
                const cap_name = if (field_val) |item| item.name else null;
                try self.checkSlot(slot, .capture, cap_name);
            } else if (FieldType == ?ControlFlow.ElseBranch) {
                if (field_val) |branch| {
                    try self.checkSlot(prefix ++ "else_capture", .capture, branch.capture);
                    try self.mergeChild(metrics, prefix ++ "else_body", branch.body, depth);
                }
            } else if (comptime is_slice) {
                const kind = if (comptime std.mem.eql(u8, field_name, "arguments"))
                    "arguments"
                else
                    "elements";
                try self.mergeSlice(metrics, field_val, kind, depth);
            } else switch (inner_info) {
                .void, .bool, .int, .float, .@"enum" => {},
                else => try self.mergeChild(metrics, slot, field_val, depth),
            }
        }
    }

    fn visitNodeStruct(
        self: *Self,
        comptime prefix: []const u8,
        value: anytype,
        depth: usize,
    ) CheckError!Metrics {
        var metrics = try self.beginNode(1);
        try self.visitStructFields(&metrics, prefix, value, depth);
        return metrics;
    }

    fn mergeSlice(
        self: *Self,
        metrics: *Metrics,
        items: anytype,
        comptime expr_kind: []const u8,
        depth: usize,
    ) CheckError!void {
        if (@typeInfo(@TypeOf(items)) == .optional) {
            if (items) |slice| try self.mergeSlice(metrics, slice, expr_kind, depth);
            return;
        }
        if (items.len == 0) return;
        const ElemType = @typeInfo(@TypeOf(items)).pointer.child;
        const child_depth = depth + 1;
        const token = switch (try self.beginVisit(NodeKey.fromPtr(items), child_depth)) {
            .cached => |cached| {
                metrics.merge(cached, 1);
                return;
            },
            .entered => |tok| tok,
        };
        var slice_metrics: Metrics = .{};
        for (items, 0..) |*item, index| switch (ElemType) {
            ControlFlow.Capture => try self.checkName(
                .{ .indexed = .{ "captures", index } },
                .capture,
                item.name,
            ),
            Expression.InitializerField => {
                const seg = try self.checkNamed("fields", .identifier, item.name, index);
                try self.mergeAt(&slice_metrics, seg, &item.value, child_depth, 0);
            },
            Container.Member => switch (item.*) {
                .field => |field| {
                    const seg = try self.checkNamed("fields", .identifier, field.name, index);
                    try self.mergeAt(&slice_metrics, seg, field, child_depth, 0);
                },
                .@"test" => |test_item| try self.mergeAt(
                    &slice_metrics,
                    .{ .indexed = .{ "members", index } },
                    test_item,
                    child_depth,
                    0,
                ),
                inline .function, .declaration => |entry| {
                    const seg = try self.checkNamed("members", .binding, entry.name, index);
                    try self.mergeAt(&slice_metrics, seg, entry.declaration, child_depth, 0);
                },
            },
            else => {
                const kind = switch (ElemType) {
                    Block.Statement => "statements",
                    Expression => expr_kind,
                    ControlFlow.ForInput => "inputs",
                    ControlFlow.SwitchCaseItem => "items",
                    ControlFlow.SwitchProng => "prongs",
                    FunctionDeclaration.Parameter => "parameters",
                    else => @compileError("unsupported slice element: " ++ @typeName(ElemType)),
                };
                const seg: Segment = .{ .indexed = .{ kind, index } };
                try self.mergeAt(&slice_metrics, seg, item, child_depth, 0);
            },
        };
        self.finishVisit(token, slice_metrics);
        metrics.merge(slice_metrics, 1);
    }

    fn visitValue(self: *Self, value: anytype, depth: usize) CheckError!Metrics {
        const ValueType = @TypeOf(value);
        if (@typeInfo(ValueType) == .pointer) {
            if (@typeInfo(ValueType).pointer.size != .one)
                @compileError("visitValue expects single pointer: " ++ @typeName(ValueType));
            const token = switch (try self.beginVisit(NodeKey.fromPtr(value), depth)) {
                .cached => |cached| return cached,
                .entered => |tok| tok,
            };
            const metrics = try self.visitValue(value.*, depth);
            self.finishVisit(token, metrics);
            return metrics;
        }
        return switch (ValueType) {
            Expression => self.visitExpr(value, depth),
            Declaration => self.visitDecl(value, false, depth),
            Declaration.Test => test_blk: {
                try self.enterDepth(depth);
                try check.testDeclaration(value, self);
                if (self.options.validate_token_spellings) try check.testName(value.name, self);
                var metrics = try self.beginNode(1);
                try self.mergeChild(&metrics, "body", value.body, depth);
                break :test_blk metrics;
            },
            Block, Block.Assignment, ControlFlow.SwitchProng, Field => struct_blk: {
                try self.enterDepth(depth);
                const prefix = if (ValueType == Block.Assignment) "assignment." else "";
                break :struct_blk self.visitNodeStruct(prefix, value, depth);
            },
            Block.Statement => self.visitStatement(value, depth),
            ControlFlow.Body, ControlFlow.ContinueExpression => switch (value) {
                inline else => |payload| self.visitValue(payload, depth),
            },
            ControlFlow.IfExpression,
            Expression.PointerType,
            Expression.Initializer,
            Expression.Postfix.Slice,
            Block.Jump,
            => sub_blk: {
                if (ValueType == Expression.PointerType) try check.pointerType(value, self);
                const prefix = switch (ValueType) {
                    ControlFlow.IfExpression => "if.",
                    Expression.PointerType => "pointer_type.",
                    Expression.Initializer => "initializer.",
                    Expression.Postfix.Slice => "slice.",
                    Block.Jump => "",
                    else => comptime unreachable,
                };
                var metrics: Metrics = .{};
                try self.visitStructFields(&metrics, prefix, value, depth);
                break :sub_blk metrics;
            },
            ControlFlow.If, ControlFlow.While, ControlFlow.For => self
                .visitControlFlow(value, depth),
            ControlFlow.Switch => switch_blk: {
                try self.enterDepth(depth);
                try check.switchProngs(value.prongs, self);
                break :switch_blk self.visitNodeStruct("", value, depth);
            },
            ControlFlow.ForInput, ControlFlow.SwitchCaseItem => switch (value) {
                .expression => |expr| self.visitValue(expr, depth),
                .range => |range| range_blk: {
                    try self.enterDepth(depth);
                    break :range_blk self.visitNodeStruct("range.", range, depth);
                },
            },
            FunctionDeclaration.Parameter => param_blk: {
                try self.checkName(null, .parameter, value.name);
                if (value.type_spec != .explicit) break :param_blk .{};
                try self.pushPath(.{ .slot = "type_expression" });
                defer self.popPath();
                break :param_blk self.visitValue(value.type_spec.explicit, depth);
            },
            Container => self.visitContainer(value, depth),
            FunctionDeclaration => self.visitFunction(value, true, depth),
            else => @compileError("unsupported descriptor type: " ++ @typeName(ValueType)),
        };
    }

    fn visitDecl(self: *Self, decl: Declaration, local: bool, depth: usize) CheckError!Metrics {
        try self.enterDepth(depth);
        try check.declaration(decl, local, .private, self);
        try self.checkSpelling(.extern_lib, decl.modifier);
        return self.visitNodeStruct("", decl, depth);
    }

    fn visitContainer(self: *Self, desc: Container, depth: usize) CheckError!Metrics {
        try self.enterDepth(depth);
        try check.container(desc, self);
        try self.checkSpelling(.doc, desc.doc_comment);
        const is_non_exhaustive = desc.kind == .@"enum" and desc.kind.@"enum".non_exhaustive;
        var metrics = try self.beginNode(1 + @as(usize, @intFromBool(is_non_exhaustive)));
        switch (desc.kind) {
            inline .@"struct", .@"enum" => |info| {
                try self.mergeChild(&metrics, "backing_type", info.backing_type, depth);
            },
            .@"union" => |tag| switch (tag) {
                inline else => |payload, name| {
                    try self.mergeChild(&metrics, "tag_type." ++ @tagName(name), payload, depth);
                },
            },
        }
        try self.mergeSlice(&metrics, desc.members, "elements", depth);
        return metrics;
    }

    fn visitFunction(
        self: *Self,
        function: FunctionDeclaration,
        comptime is_named: bool,
        depth: usize,
    ) CheckError!Metrics {
        try self.enterDepth(depth);
        try check.functionHeader(&function, is_named, self);
        try self.checkSpelling(.doc, function.doc_comment);
        try self.checkSpelling(.extern_lib, function.modifier);
        _ = try check.functionParams(function.parameters, is_named, self);
        const cost: usize = if (!is_named or function.modifier == .@"extern") 1 else 2;
        var metrics = try self.beginNode(cost);
        try self.mergeSlice(&metrics, function.parameters, "elements", depth);
        const clauses = .{ "alignment", "addrspace", "linksection", "calling_convention" };
        inline for (clauses ++ .{"return_type"}) |slot|
            try self.mergeChild(&metrics, slot, @field(function, slot), depth);
        if (is_named and function.modifier != .@"extern")
            try self.mergeChild(&metrics, "body", function.body, depth);
        return metrics;
    }

    fn visitStatement(self: *Self, stmt: Block.Statement, depth: usize) CheckError!Metrics {
        try self.enterDepth(depth);
        return switch (stmt) {
            .declaration => |binding| {
                try self.checkSlot("declaration.name", .binding, binding.name);
                return self.visitDecl(binding.declaration, true, depth);
            },
            inline .@"comptime", .@"defer", .@"errdefer" => |payload, tag| {
                const slot = @tagName(tag);
                const sub = check.prefixSink(self, .{ .slot = slot });
                try check.branchStatement(payload, false, sub);
                var metrics = try self.beginNode(1);
                try self.mergeChild(&metrics, slot, payload, depth);
                return metrics;
            },
            inline else => |payload| self.visitValue(payload, depth),
        };
    }

    fn visitControlFlow(self: *Self, stmt: anytype, depth: usize) CheckError!Metrics {
        const StmtType = @TypeOf(stmt);
        try self.enterDepth(depth);
        const prefix = switch (StmtType) {
            ControlFlow.If => "if",
            ControlFlow.While => "while",
            ControlFlow.For => "for",
            else => comptime unreachable,
        };
        if (StmtType == ControlFlow.For)
            try check.forHeader(stmt.inputs.len, stmt.captures.len, self);
        const body_slot = if (StmtType == ControlFlow.If) "then_body" else "body";
        const body = if (StmtType == ControlFlow.If) stmt.then_body else stmt.body;
        const else_body = if (StmtType == ControlFlow.For)
            stmt.else_body
        else if (stmt.else_branch) |branch| branch.body else null;
        try check.controlBranches(prefix, body_slot, body, else_body, self);
        return self.visitNodeStruct(prefix ++ ".", stmt, depth);
    }

    fn visitExpr(self: *Self, expr: Expression, depth: usize) CheckError!Metrics {
        switch (expr) {
            .type_description => return self.visitOpaque(depth),
            .container => |ptr| return self.visitValue(ptr, depth),
            inline .block, .@"switch" => |ptr, tag| {
                try self.pushPath(.{ .slot = @tagName(tag) });
                defer self.popPath();
                return self.visitValue(ptr, depth);
            },
            .function_type => |ptr| {
                const token = switch (try self.beginVisit(NodeKey.ofTagged(ptr, .fn_type), depth)) {
                    .cached => |cached| return cached,
                    .entered => |tok| tok,
                };
                const metrics = try self.visitFunction(ptr.*, false, depth);
                self.finishVisit(token, metrics);
                return metrics;
            },
            else => {},
        }
        try self.enterDepth(depth);
        var metrics = try self.beginNode(1);
        switch (expr) {
            .type_description, .container, .block, .@"switch", .function_type => unreachable,
            inline .@"if", .pointer_type, .initializer => |ptr| {
                metrics.merge(try self.visitValue(ptr, depth), 0);
            },
            inline .@"break", .@"continue" => |ptr, tag| {
                try self.mergeAt(&metrics, .{ .slot = @tagName(tag) }, ptr, depth, 0);
            },
            inline else => |payload, tag| switch (@typeInfo(@TypeOf(payload))) {
                .void => {},
                .pointer => |ptr| switch (ptr.size) {
                    .slice => {
                        if (comptime ptr.child != u8 and ptr.child != []const u8)
                            @compileError("unhandled expression slice: " ++ @tagName(tag));
                        if (self.options.validate_token_spellings) try check.exprLeaf(expr, self);
                    },
                    .one => try self.mergeChild(&metrics, @tagName(tag), payload, depth),
                    else => @compileError("unhandled expression pointer: " ++ @tagName(tag)),
                },
                .optional => try self.mergeChild(&metrics, @tagName(tag), payload, depth),
                else => try self.visitStructFields(&metrics, @tagName(tag) ++ ".", payload, depth),
            },
        }
        return metrics;
    }
};
