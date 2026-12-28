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
//!    exponential shared-DAG node or byte expansion (`NodeBudgetExceeded`,
//!    `ByteBudgetExceeded`), malformed token spellings (`IdentifierError`,
//!    `LiteralError`), pointer-discard captures (`|*_ |`), unsupported qualifiers
//!    (`UnsupportedPointerQualifier`), invalid enum field types
//!    (`UnexpectedEnumFieldType`), opaque descriptors under `.reject`
//!    (`OpaqueDescriptorUnchecked`), and all descriptor-level structural rules
//!    (`DescriptorError`) before any AST buffer is mutated.
//! 2. **Post-emission AST invariant validation** (`validateAstInvariants`):
//!    performs a zero-allocation structural audit of an `AstContext` before
//!    finalization or rendering, checking root presence, node/token/source/extra
//!    bounds, monotonic in-range token offsets, absence of stray `.eof`/`.invalid`
//!    tokens, valid root member declaration tags, tree-uniqueness / reachable
//!    acyclicity, main-token tags and neighbor offsets, child `firstToken`
//!    lower bounds, and filled `ChildNodes` slots (`InvalidAstInvariant`).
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
const token_check = @import("token_check.zig");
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
        /// Estimated emitted source bytes exceeded `Validation.Options.max_emitted_bytes`.
        byte_budget_exceeded,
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
            error.ByteBudgetExceeded => .byte_budget_exceeded,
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
            error.EmptyOperandList => "operand slice must not be empty",
            error.EmptyIdentifier => "identifier spelling must not be empty",
            error.InvalidIdentifier => "invalid Zig identifier or builtin spelling",
            error.InvalidLiteral => "invalid Zig literal spelling",
            error.CycleDetected => "cycle detected in descriptor graph",
            error.DepthLimitExceeded => "descriptor nesting exceeds max_depth",
            error.NodeBudgetExceeded => "estimated emitted AST nodes exceed max_emitted_nodes",
            error.ByteBudgetExceeded => "estimated emitted source bytes exceed max_emitted_bytes",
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
///
/// Set `Options.opaque_policy = .reject` in pipelines that accept untrusted or
/// externally supplied descriptor graphs so opaque custom emitters cannot bypass
/// preflight graph and spelling validation.
pub const OpaquePolicy = enum {
    /// Permit opaque descriptors as unchecked leaves and count them in
    /// `Report.opaque_nodes_seen` without falsely claiming internal validation.
    allow_trusted,
    /// Reject any opaque descriptor with `error.OpaqueDescriptorUnchecked`.
    /// Recommended for untrusted-input pipelines.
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
    /// Maximum estimated emitted source bytes (after shared-DAG expansion)
    /// before `ByteBudgetExceeded`.
    max_emitted_bytes: usize = 64 * 1024 * 1024,
    /// Validate identifier, builtin, literal, and capture spellings when `true`.
    validate_token_spellings: bool = true,
    /// When `true`, additionally reject raw non-UTF-8 byte sequences and Unicode
    /// bidirectional control characters (`U+061C`, `U+200E`, `U+200F`,
    /// `U+202A..U+202E`, `U+2066..U+2069`, Trojan Source) across validated names,
    /// literals, multiline strings, doc comments, `extern` library names, `test`
    /// names, and inline block comments.
    strict_unicode: bool = false,
    /// How opaque custom descriptors (`Expression.fromType` and custom root
    /// emitters) are treated during preflight validation. Defaults to
    /// `.allow_trusted`; set `.reject` when validating untrusted inputs.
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
    /// Estimated emitted source bytes after expanding shared DAG references.
    estimated_emitted_bytes: usize = 0,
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
        try validator.checkName(null, null, .binding, name);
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
///   `main_token` matching its expected token tag and neighbor bounds, valid child
///   node indices (rejecting root `0`, self-loops, duplicate parent edges /
///   reachable cycles, and unfilled `ChildNodes` `.none` sentinels), valid
///   `extra_data` indices/ranges matching Zig `0.17.0` layouts, and safe child
///   `firstToken` lower bounds for `Ast.render`.
/// - Every token is non-`.eof` and non-`.invalid` with monotonically
///   non-decreasing byte offsets strictly less than `source.items.len`.
/// - Every registered root declaration in `declarations` is a distinct, valid
///   non-root member node (`.fn_decl`, `.fn_proto*`, `*_var_decl`, `.test_decl`,
///   `.container_field*`, or `.@"comptime"`).
///
/// Covers all Zig `0.17.0` `Ast.Node.Tag` layouts (including nodes produced by
/// trusted custom `Expression.fromType` emitters). Checks structural AST buffers
/// rather than re-lexing `source` text or verifying full Zig syntax/semantics.
pub const validateAstInvariants = AstInvariants.validate;

/// Zero-allocation structural AST buffer verifier isolated from descriptor-graph DFS.
pub const AstInvariants = struct {
    const ContextError = errors.ContextError;
    const DataField = std.meta.FieldEnum(Ast.Node.Data);
    const ExtraIdx = Ast.ExtraIndex;
    const NodeTag = Ast.Node.Tag;
    const TokenTag = std.zig.Token.Tag;
    const bit_words = 1024;
    const bit_window = bit_words * 64;

    const FirstKind = enum(u4) {
        main,
        main_minus_1,
        lhs_node,
        fn_prefix,
        var_prefix,
        field_prefix,
        block_prefix,
        container_prefix,
        loop_prefix,
        switch_case,
        destructure,
    };

    const SlotKind = enum { expr, statement, member, asm_item };
    const NodeCategory = enum { expr, var_decl, member_only, asm_item };

    const NodeMeta = struct {
        base: NodeTag,
        layout: ?DataField = null,
        main_tok: ?TokenTag = null,
        prev_tok: ?TokenTag = null,
        first_kind: FirstKind = .main,
        category: NodeCategory = .expr,
        is_member: bool = false,
        is_container: bool = false,
        nonempty_subrange: bool = false,
        nonempty_two: bool = false,
        nonempty_one: bool = false,

        fn allows(self: NodeMeta, slot: SlotKind) bool {
            return switch (slot) {
                .member => self.is_member,
                .asm_item => self.category == .asm_item,
                .statement => self.category == .expr or self.category == .var_decl,
                .expr => self.category == .expr,
            };
        }
    };

    /// Verify structural AST buffer invariants on an unfinalized `AstContext`.
    ///
    /// See `Validation.validateAstInvariants` for the complete list of checked invariants.
    pub fn validate(context: *const AstContext) ContextError!void {
        const node_count = context.nodes.len;
        if (node_count == 0) return error.MissingRootNode;
        const view: Ast = .{
            .source = "",
            .tokens = context.tokens.slice(),
            .nodes = context.nodes.slice(),
            .extra_data = context.extra_data.items,
            .errors = &.{},
        };
        const node_tags = view.nodes.items(.tag);
        const main_tokens = view.nodes.items(.main_token);
        const node_data = view.nodes.items(.data);
        if (node_tags[0] != .root) return error.InvalidRootNode;
        if (main_tokens[0] != 0) return error.InvalidAstInvariant;

        const token_tags = view.tokens.items(.tag);
        const token_starts = view.tokens.items(.start);
        var prev_start: Ast.ByteOffset = 0;
        for (token_tags, token_starts) |tok_tag, tok_start| {
            if (tok_tag == .eof or tok_tag == .invalid or
                tok_start >= context.source.items.len or tok_start < prev_start)
                return error.InvalidAstInvariant;
            prev_start = tok_start;
        }

        var seen: [bit_words]u64 = undefined;
        var bounds: AstBounds = .{
            .view = view,
            .node_tags = node_tags,
            .main_tokens = main_tokens,
            .node_data = node_data,
            .token_tags = token_tags,
            .extra = view.extra_data,
            .seen = &seen,
        };
        var window_base: usize = 0;
        while (window_base < node_count) : (window_base += bit_window) {
            const words = (@min(node_count - window_base, bit_window) + 63) / 64;
            @memset(seen[0..words], 0);
            bounds.window_base = window_base;
            bounds.parent_index = 0;
            bounds.slot_kind = .member;
            try bounds.nodeWords(context.declarations.items);
            for (1..node_count) |node_index| {
                bounds.parent_index = node_index;
                if (window_base == 0) try bounds.token(main_tokens[node_index]);
                try bounds.nodeData(node_tags[node_index], node_data[node_index]);
            }
        }
        for (1..node_count) |node_index| try bounds.checkNodeSemantics(
            @fromBackingInt(@intCast(node_index)),
            node_tags[node_index],
            main_tokens[node_index],
            node_data[node_index],
        );
    }

    const node_meta: std.EnumArray(NodeTag, NodeMeta) = buildNodeMeta();

    fn baseTag(tag: NodeTag) NodeTag {
        const name = @tagName(tag);
        if (std.mem.startsWith(u8, name, "switch_case_inline"))
            return @field(NodeTag, "switch_case" ++ name["switch_case_inline".len..]);
        for ([_][]const u8{ "_comma", "_trailing", "_semicolon" }) |suffix|
            if (std.mem.endsWith(u8, name, suffix))
                return @field(NodeTag, name[0 .. name.len - suffix.len]);
        return tag;
    }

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

    fn baseMainToken(base: NodeTag) ?TokenTag {
        return switch (base) {
            inline .identifier, .number_literal, .string_literal, .char_literal => |tag| @field(
                TokenTag,
                @tagName(tag),
            ),
            .enum_literal => .identifier,
            .unreachable_literal => .keyword_unreachable,
            .anyframe_literal, .anyframe_type => .keyword_anyframe,
            .grouped_expression => .l_paren,
            inline .@"return", .@"break", .@"continue", .@"defer", .@"errdefer" => |tag| @field(
                TokenTag,
                "keyword_" ++ @tagName(tag),
            ),
            inline .@"comptime", .@"try", .@"catch", .@"orelse" => |tag| @field(
                TokenTag,
                "keyword_" ++ @tagName(tag),
            ),
            .@"if", .if_simple => .keyword_if,
            .@"while", .while_simple, .while_cont => .keyword_while,
            .@"for", .for_simple => .keyword_for,
            .@"asm", .asm_simple => .keyword_asm,
            .error_value, .error_set_decl => .keyword_error,
            .array_type, .array_type_sentinel => .l_bracket,
            .fn_decl, .fn_proto_simple, .fn_proto_multi, .fn_proto_one, .fn_proto => .keyword_fn,
            .test_decl => .keyword_test,
            .block, .block_two, .array_init_dot, .array_init_dot_two => .l_brace,
            .struct_init_dot, .struct_init_dot_two, .struct_init_one, .struct_init => .l_brace,
            .switch_case_one, .switch_case => .equal_angle_bracket_right,
            else => null,
        };
    }

    fn baseFirstKind(base: NodeTag, layout: ?DataField) FirstKind {
        return switch (base) {
            .enum_literal, .asm_output, .asm_input => .main_minus_1,
            .array_init_dot, .array_init_dot_two => .main_minus_1,
            .struct_init_dot, .struct_init_dot_two => .main_minus_1,
            .fn_decl, .fn_proto_simple, .fn_proto_multi, .fn_proto_one, .fn_proto => .fn_prefix,
            .global_var_decl, .local_var_decl, .simple_var_decl, .aligned_var_decl => .var_prefix,
            .container_field_init, .container_field_align, .container_field => .field_prefix,
            .block, .block_two => .block_prefix,
            .container_decl, .container_decl_two, .container_decl_arg => .container_prefix,
            .tagged_union, .tagged_union_two, .tagged_union_enum_tag => .container_prefix,
            .while_simple, .while_cont, .@"while", .for_simple, .@"for" => .loop_prefix,
            .switch_case_one, .switch_case => .switch_case,
            .assign_destructure => .destructure,
            .deref, .field_access, .unwrap_optional, .for_range, .call_one => .lhs_node,
            .struct_init_one, .slice, .slice_sentinel, .array_init => .lhs_node,
            .struct_init, .call => .lhs_node,
            else => if (layout == .node_and_node and base != .array_type and base != .if_simple)
                .lhs_node
            else
                .main,
        };
    }

    fn buildNodeMeta() std.EnumArray(NodeTag, NodeMeta) {
        @setEvalBranchQuota(12_000);
        var op_layouts = std.EnumArray(NodeTag, ?DataField).initFill(null);
        inline for (.{
            .{ Expression.BinaryOperator, "", DataField.node_and_node },
            .{ Block.CompoundAssignOperator, "assign_", DataField.node_and_node },
            .{ Expression.UnaryOperator, "", DataField.node },
        }) |spec| {
            for (@typeInfo(spec[0]).@"enum".field_names) |name|
                op_layouts.set(@field(NodeTag, spec[1] ++ name), spec[2]);
        }
        var table = std.EnumArray(NodeTag, NodeMeta).initUndefined();
        for (std.meta.tags(NodeTag)) |tag| {
            const base = baseTag(tag);
            const layout: ?DataField = op_layouts.get(base) orelse baseNodeLayout(base);
            if (layout == null) switch (tag) {
                .root, .identifier, .number_literal, .string_literal, .char_literal => {},
                .enum_literal, .anyframe_literal, .unreachable_literal, .error_value => {},
                else => @compileError("missing Ast.Node.Tag layout: " ++ @tagName(tag)),
            };
            const first_kind = baseFirstKind(base, layout);
            const is_container = first_kind == .container_prefix;
            const category: NodeCategory = if (tag == .asm_output or tag == .asm_input)
                .asm_item
            else if (tag == .fn_decl or tag == .test_decl or first_kind == .field_prefix)
                .member_only
            else if (first_kind == .var_prefix)
                .var_decl
            else
                .expr;
            const is_member = category == .member_only or category == .var_decl or
                first_kind == .fn_prefix or tag == .@"comptime";
            const nonempty_subrange = layout == .extra_range or switch (tag) {
                .call, .call_comma, .array_init, .array_init_comma => true,
                .struct_init, .struct_init_comma, .container_decl_arg_trailing => true,
                .tagged_union_enum_tag_trailing, .switch_comma => true,
                else => false,
            };
            table.set(tag, .{
                .base = base,
                .layout = layout,
                .main_tok = baseMainToken(base),
                .prev_tok = if (first_kind != .main_minus_1)
                    null
                else if (base == .asm_output or base == .asm_input)
                    .l_bracket
                else
                    .period,
                .first_kind = first_kind,
                .category = category,
                .is_member = is_member,
                .is_container = is_container,
                .nonempty_subrange = nonempty_subrange,
                .nonempty_two = layout == .opt_node_and_opt_node and tag != base,
                .nonempty_one = tag == .call_one_comma or tag == .struct_init_one_comma,
            });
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
            } else {
                buf[len] = if (upper) std.ascii.toUpper(byte) else byte;
                len += 1;
                upper = false;
            }
        }
        const name = buf[0..len];
        return if (@hasDecl(Ast.Node, name)) @field(Ast.Node, name) else Ast.Node.SubRange;
    }

    const AstBounds = struct {
        view: Ast,
        node_tags: []const NodeTag,
        main_tokens: []const Ast.TokenIndex,
        node_data: []const Ast.Node.Data,
        token_tags: []const TokenTag,
        extra: []const u32,
        seen: *[bit_words]u64,
        window_base: usize = 0,
        parent_index: usize = 0,
        total_refs: usize = 0,
        slot_kind: SlotKind = .expr,
        require_nonempty_range: bool = false,

        fn nodeWord(self: *AstBounds, word: u32) ContextError!void {
            if (word == 0 or word >= self.node_tags.len or word == self.parent_index)
                return error.InvalidAstInvariant;
            if (self.window_base == 0) {
                if (!node_meta.get(self.node_tags[word]).allows(self.slot_kind))
                    return error.InvalidAstInvariant;
                self.total_refs += 1;
                if (self.total_refs >= self.node_tags.len) return error.InvalidAstInvariant;
            }
            if (word >= self.window_base and word - self.window_base < bit_window) {
                const rel = word - self.window_base;
                const bit = @as(u64, 1) << @intCast(rel & 63);
                if ((self.seen[rel >> 6] & bit) != 0) return error.InvalidAstInvariant;
                self.seen[rel >> 6] |= bit;
            }
        }

        fn nodeWords(self: *AstBounds, words: []const u32) ContextError!void {
            for (words) |word| try self.nodeWord(word);
        }

        fn token(self: *const AstBounds, index: Ast.TokenIndex) ContextError!void {
            if (index >= self.token_tags.len) return error.InvalidAstInvariant;
        }

        fn extraSlice(self: *const AstBounds, start: usize, count: usize) ContextError![]const u32 {
            if (start > self.extra.len or count > self.extra.len - start)
                return error.InvalidAstInvariant;
            return self.extra[start .. start + count];
        }

        fn subRange(self: *AstBounds, range: Ast.Node.SubRange) ContextError!void {
            const start: usize = @backingInt(range.start);
            const end: usize = @backingInt(range.end);
            if (start > end or end > self.extra.len) return error.InvalidAstInvariant;
            if (self.require_nonempty_range and start == end) return error.InvalidAstInvariant;
            try self.nodeWords(self.extra[start..end]);
        }

        fn validateField(self: *AstBounds, value: anytype) ContextError!void {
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

        fn extraFields(self: *AstBounds, comptime Extra: type, idx: ExtraIdx) ContextError!void {
            const field_types = @typeInfo(Extra).@"struct".field_types;
            const words = try self.extraSlice(@backingInt(idx), field_types.len);
            comptime var offset: usize = 0;
            inline while (offset < field_types.len) {
                const FieldType = field_types[offset];
                if (FieldType == ExtraIdx) {
                    comptime std.debug.assert(offset + 1 < field_types.len and
                        field_types[offset + 1] == ExtraIdx);
                    const prev_slot = self.slot_kind;
                    if (Extra == Ast.Node.Asm) self.slot_kind = .asm_item;
                    defer self.slot_kind = prev_slot;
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
        }

        fn validateExtra(self: *AstBounds, tag: NodeTag, idx: ExtraIdx) ContextError!void {
            @setEvalBranchQuota(4_000);
            switch (tag) {
                .assign_destructure => {
                    const start: usize = @backingInt(idx);
                    const count_word = (try self.extraSlice(start, 1))[0];
                    if (count_word == 0) return error.InvalidAstInvariant;
                    const prev_slot = self.slot_kind;
                    self.slot_kind = .statement;
                    defer self.slot_kind = prev_slot;
                    try self.nodeWords(try self.extraSlice(start + 1, count_word));
                },
                inline else => |active| {
                    const field = comptime node_meta.get(active).layout;
                    if (comptime field != .extra_and_opt_node and
                        field != .extra_and_node and field != .node_and_extra) unreachable;
                    try self.extraFields(comptime extraStructFor(active), idx);
                },
            }
        }

        fn nodeData(self: *AstBounds, tag: NodeTag, data: Ast.Node.Data) ContextError!void {
            if (tag == .root) return error.InvalidAstInvariant;
            const meta = node_meta.get(tag);
            const field = meta.layout orelse return;
            self.slot_kind = if (meta.is_container and field != .node_and_extra)
                .member
            else if (meta.first_kind == .block_prefix)
                .statement
            else
                .expr;
            self.require_nonempty_range = meta.nonempty_subrange;
            switch (field) {
                .token_and_token => {
                    try self.validateField(data.token_and_token);
                    if (data.token_and_token[0] > data.token_and_token[1])
                        return error.InvalidAstInvariant;
                },
                .opt_node_and_opt_node => {
                    const first, const second = data.opt_node_and_opt_node;
                    if (meta.nonempty_two and first == .none and second == .none)
                        return error.InvalidAstInvariant;
                    if (tag == .fn_proto_simple and second == .none)
                        return error.InvalidAstInvariant;
                    if (self.window_base == 0 and first == .none and second == .none and
                        (tag == .container_decl_two or tag == .tagged_union_two))
                    {
                        const base_tok = self.main_tokens[self.parent_index];
                        const min_off: usize = if (tag == .tagged_union_two) 5 else 2;
                        if (self.token_tags.len - base_tok <= min_off)
                            return error.InvalidAstInvariant;
                        var end_tok: usize = base_tok + min_off;
                        while (end_tok < self.token_tags.len and
                            self.token_tags[end_tok] == .container_doc_comment) : (end_tok += 1)
                        {}
                        if (end_tok >= self.token_tags.len) return error.InvalidAstInvariant;
                    }
                    try self.validateField(data.opt_node_and_opt_node);
                },
                .node_and_opt_node => {
                    if (meta.nonempty_one and data.node_and_opt_node[1] == .none)
                        return error.InvalidAstInvariant;
                    try self.validateField(data.node_and_opt_node);
                },
                inline .extra_and_opt_node, .extra_and_node, .node_and_extra => |active| {
                    const pair = @field(data, @tagName(active));
                    const extra_slot = comptime @intFromBool(active == .node_and_extra);
                    if (active == .extra_and_opt_node and meta.first_kind == .fn_prefix and
                        pair[1] == .none) return error.InvalidAstInvariant;
                    self.slot_kind = if (meta.is_container and active == .node_and_extra)
                        .member
                    else
                        .expr;
                    try self.validateExtra(tag, pair[extra_slot]);
                    self.slot_kind = .expr;
                    self.require_nonempty_range = false;
                    try self.validateField(pair[1 - extra_slot]);
                },
                .@"for" => {
                    const extra_index, const for_info = data.@"for";
                    if (for_info.inputs == 0) return error.InvalidAstInvariant;
                    const count = @as(usize, for_info.inputs) + 1 +
                        @intFromBool(for_info.has_else);
                    try self.nodeWords(try self.extraSlice(@backingInt(extra_index), count));
                },
                inline else => |active| try self.validateField(@field(data, @tagName(active))),
            }
        }

        fn scanPrefix(
            self: *const AstBounds,
            tok: Ast.TokenIndex,
            tags: []const TokenTag,
        ) Ast.TokenIndex {
            var cur = tok;
            while (cur > 0) {
                cur -= 1;
                if (std.mem.indexOfScalar(TokenTag, tags, self.token_tags[cur]) == null)
                    return cur + 1;
            }
            return 0;
        }

        fn safeFirstToken(self: *const AstBounds, start: u32) ContextError!Ast.TokenIndex {
            var cur = start;
            var minus: u32 = 0;
            for (0..self.node_tags.len) |_| {
                const tag = self.node_tags[cur];
                const tok = self.main_tokens[cur];
                const data = self.node_data[cur];
                const meta = node_meta.get(tag);
                const resolved: Ast.TokenIndex = switch (meta.first_kind) {
                    .main => tok,
                    .main_minus_1 => if (tok == 0) return error.InvalidAstInvariant else tok - 1,
                    .lhs_node => {
                        cur = @backingInt(switch (meta.layout.?) {
                            .node => data.node,
                            .node_and_node => data.node_and_node[0],
                            .node_and_opt_node => data.node_and_opt_node[0],
                            .node_and_token => data.node_and_token[0],
                            .node_and_extra => data.node_and_extra[0],
                            else => unreachable,
                        });
                        continue;
                    },
                    .destructure => {
                        cur = self.extra[@backingInt(data.extra_and_node[0]) + 1];
                        continue;
                    },
                    .fn_prefix => self.scanPrefix(tok, &.{
                        .keyword_extern, .keyword_export,   .keyword_pub,
                        .keyword_inline, .keyword_noinline, .string_literal,
                    }),
                    .var_prefix => self.scanPrefix(tok, &.{
                        .keyword_extern, .keyword_export,      .keyword_comptime,
                        .keyword_pub,    .keyword_threadlocal, .string_literal,
                    }),
                    .field_prefix => tok - @intFromBool(
                        self.view.isTokenPrecededByTags(tok, &.{.keyword_comptime}),
                    ),
                    .block_prefix => tok - if (self.view.isTokenPrecededByTags(
                        tok,
                        &.{ .identifier, .colon },
                    )) @as(u32, 2) else 0,
                    .container_prefix => tok - @intFromBool(tok > 0 and
                        (self.token_tags[tok - 1] == .keyword_packed or
                            self.token_tags[tok - 1] == .keyword_extern)),
                    .loop_prefix => loop_blk: {
                        var res = tok;
                        if (self.view.isTokenPrecededByTags(res, &.{.keyword_inline})) res -= 1;
                        if (self.view.isTokenPrecededByTags(res, &.{ .identifier, .colon }))
                            res -= 2;
                        break :loop_blk res;
                    },
                    .switch_case => case_blk: {
                        const is_inl = tag == .switch_case_inline_one or tag == .switch_case_inline;
                        if (self.switchCaseFirstValue(meta.base, data)) |val_node| {
                            minus += @intFromBool(is_inl);
                            cur = @backingInt(val_node);
                            continue;
                        }
                        const sub: u32 = 1 + @as(u32, @intFromBool(is_inl));
                        if (tok < sub) return error.InvalidAstInvariant;
                        break :case_blk tok - sub;
                    },
                };
                if (resolved < minus) return error.InvalidAstInvariant;
                return resolved - minus;
            }
            return error.InvalidAstInvariant;
        }

        fn switchCaseFirstValue(
            self: *const AstBounds,
            base: NodeTag,
            data: Ast.Node.Data,
        ) ?Ast.Node.Index {
            if (base == .switch_case_one) return data.opt_node_and_node[0].unwrap();
            const range = self.view.extraData(data.extra_and_node[0], Ast.Node.SubRange);
            const start: usize = @backingInt(range.start);
            const end: usize = @backingInt(range.end);
            return if (start < end) @fromBackingInt(self.extra[start]) else null;
        }

        fn expectMinTok(
            self: *const AstBounds,
            node: anytype,
            min_tok: Ast.TokenIndex,
        ) ContextError!void {
            const idx: Ast.Node.Index = if (@TypeOf(node) == Ast.Node.OptionalIndex)
                node.unwrap() orelse return
            else
                node;
            if (try self.safeFirstToken(@backingInt(idx)) < min_tok)
                return error.InvalidAstInvariant;
        }

        fn expectRangeMinTok(
            self: *const AstBounds,
            range: Ast.Node.SubRange,
            min_tok: Ast.TokenIndex,
        ) ContextError!void {
            const words = self.extra[@backingInt(range.start)..@backingInt(range.end)];
            for (words) |word| {
                const idx: Ast.Node.Index = @fromBackingInt(word);
                try self.expectMinTok(idx, min_tok);
            }
        }

        fn checkPtrClauses(
            self: *const AstBounds,
            tok: Ast.TokenIndex,
            sentinel: Ast.Node.OptionalIndex,
            align_node: Ast.Node.OptionalIndex,
            addrspace_node: Ast.Node.OptionalIndex,
            child_type: Ast.Node.Index,
        ) ContextError!void {
            const tok_tag = self.token_tags[tok];
            const tok_len = self.token_tags.len;
            const prefix_len: usize = if (tok_tag == .asterisk)
                1
            else if (tok_tag == .l_bracket) prefix_blk: {
                if (tok + 1 >= tok_len) return error.InvalidAstInvariant;
                if (self.token_tags[tok + 1] != .asterisk) break :prefix_blk 2;
                if (tok + 2 >= tok_len) return error.InvalidAstInvariant;
                if (self.token_tags[tok + 2] == .identifier) {
                    if (tok + 3 >= tok_len) return error.InvalidAstInvariant;
                    break :prefix_blk 4;
                }
                break :prefix_blk 3;
            } else return error.InvalidAstInvariant;

            try self.expectMinTok(sentinel, 1);
            var first_clause = try self.safeFirstToken(@backingInt(child_type));
            inline for (.{
                .{ align_node, TokenTag.keyword_align },
                .{ addrspace_node, TokenTag.keyword_addrspace },
            }) |spec| if (spec[0].unwrap()) |clause_node| {
                const clause_first = try self.safeFirstToken(@backingInt(clause_node));
                if (clause_first < 2 or self.token_tags[clause_first - 2] != spec[1])
                    return error.InvalidAstInvariant;
                first_clause = @min(first_clause, clause_first - 2);
            };
            if (sentinel == .none) {
                const qual_start = tok + prefix_len;
                if (qual_start <= first_clause)
                    for (self.token_tags[qual_start..first_clause]) |qual_tag| switch (qual_tag) {
                        .keyword_allowzero, .keyword_const, .keyword_volatile => {},
                        else => return error.InvalidAstInvariant,
                    };
            }
        }

        fn checkCapturePipe(
            self: *const AstBounds,
            start: usize,
            allow_two: bool,
        ) ContextError!void {
            const tok_len = self.token_tags.len;
            var ident_tok = start;
            if (allow_two and ident_tok < tok_len and self.token_tags[ident_tok] == .asterisk)
                ident_tok += 1;
            if (ident_tok + 1 >= tok_len or self.token_tags[ident_tok] != .identifier)
                return error.InvalidAstInvariant;
            if (allow_two and self.token_tags[ident_tok + 1] == .comma) {
                ident_tok += 2;
                if (ident_tok + 1 >= tok_len or self.token_tags[ident_tok] != .identifier)
                    return error.InvalidAstInvariant;
            }
            if (self.token_tags[ident_tok + 1] != .pipe) return error.InvalidAstInvariant;
        }

        fn checkNodeSemantics(
            self: *const AstBounds,
            node: Ast.Node.Index,
            tag: NodeTag,
            tok: Ast.TokenIndex,
            data: Ast.Node.Data,
        ) ContextError!void {
            const meta = node_meta.get(tag);
            const tok_tag = self.token_tags[tok];
            const tok_len = self.token_tags.len;
            if (self.view.lastToken(node) >= tok_len) return error.InvalidAstInvariant;
            if (meta.main_tok) |want| if (tok_tag != want) return error.InvalidAstInvariant;
            if (meta.prev_tok) |want| if (!self.view.isTokenPrecededByTags(tok, &.{want}))
                return error.InvalidAstInvariant;
            if (meta.is_container) {
                if (tok_tag != .keyword_struct and tok_tag != .keyword_enum and
                    tok_tag != .keyword_union and tok_tag != .keyword_opaque)
                    return error.InvalidAstInvariant;
                var member_buf: [2]Ast.Node.Index = undefined;
                const decl = self.view.fullContainerDecl(&member_buf, node).?;
                const lbrace: usize = if (decl.ast.enum_token) |enum_tok|
                    if (decl.ast.arg.unwrap()) |arg| tagged_blk: {
                        if (@as(usize, enum_tok) + 1 >= tok_len) return error.InvalidAstInvariant;
                        break :tagged_blk @as(usize, self.view.lastToken(arg)) + 3;
                    } else @as(usize, enum_tok) + 2
                else if (decl.ast.arg.unwrap()) |arg| arg_blk: {
                    if (@as(usize, tok) + 1 >= tok_len) return error.InvalidAstInvariant;
                    break :arg_blk @as(usize, self.view.lastToken(arg)) + 2;
                } else @as(usize, tok) + 1;
                if (lbrace >= self.view.lastToken(node)) return error.InvalidAstInvariant;
                return;
            }
            switch (meta.base) {
                .@"switch" => {
                    const switch_tok: usize = if (tok_tag == .identifier)
                        @as(usize, tok) + 2
                    else if (tok_tag == .keyword_switch)
                        tok
                    else
                        return error.InvalidAstInvariant;
                    if (switch_tok + 1 >= tok_len or
                        self.token_tags[switch_tok] != .keyword_switch or
                        @as(usize, self.view.lastToken(data.node_and_extra[0])) + 2 >= tok_len)
                        return error.InvalidAstInvariant;
                },
                .error_value => if (tok + 2 >= tok_len) return error.InvalidAstInvariant,
                .asm_output => {
                    if (tok_tag != .identifier or @as(usize, tok) + 4 >= tok_len)
                        return error.InvalidAstInvariant;
                    if (self.token_tags[tok + 4] == .arrow) {
                        if (data.opt_node_and_token[0] == .none) return error.InvalidAstInvariant;
                    } else if (@as(usize, tok) + 5 >= tok_len or
                        self.token_tags[tok + 4] != .identifier)
                    {
                        return error.InvalidAstInvariant;
                    }
                },
                .asm_input => if (tok_tag != .identifier or @as(usize, tok) + 3 >= tok_len)
                    return error.InvalidAstInvariant,
                .asm_simple => {
                    if (@as(usize, tok) + 1 >= tok_len) return error.InvalidAstInvariant;
                    if (self.token_tags[tok + 1] == .keyword_volatile and
                        @as(usize, tok) + 2 >= tok_len) return error.InvalidAstInvariant;
                    if (@as(usize, self.view.lastToken(data.node_and_token[0])) + 1 !=
                        data.node_and_token[1]) return error.InvalidAstInvariant;
                },
                .@"asm" => {
                    if (@as(usize, tok) + 1 >= tok_len) return error.InvalidAstInvariant;
                    if (self.token_tags[tok + 1] == .keyword_volatile and
                        @as(usize, tok) + 2 >= tok_len) return error.InvalidAstInvariant;
                    const asm_node = self.view.asmFull(node);
                    for (asm_node.inputs) |item|
                        if (self.node_tags[@backingInt(item)] != .asm_input)
                            return error.InvalidAstInvariant;
                    const rparen: usize = asm_node.ast.rparen;
                    const colon_first: usize =
                        @as(usize, self.view.lastToken(asm_node.ast.template)) + 1;
                    if (asm_node.ast.items.len == 0) {
                        if (asm_node.ast.clobbers.unwrap()) |clobbers| {
                            try self.expectMinTok(clobbers, 3);
                        } else if (colon_first != rparen) {
                            if (colon_first + 1 >= tok_len) return error.InvalidAstInvariant;
                            if (colon_first + 1 != rparen and colon_first + 2 >= tok_len)
                                return error.InvalidAstInvariant;
                        }
                    } else {
                        if (colon_first >= tok_len or colon_first == rparen)
                            return error.InvalidAstInvariant;
                        const colon_second: usize = if (asm_node.outputs.len != 0) out_blk: {
                            for (asm_node.outputs[1..]) |item| try self.expectMinTok(item, 1);
                            const last_out = asm_node.outputs[asm_node.outputs.len - 1];
                            const after_out: usize =
                                @as(usize, self.view.lastToken(last_out)) + 1;
                            if (after_out >= tok_len) return error.InvalidAstInvariant;
                            break :out_blk after_out +
                                @intFromBool(self.token_tags[after_out] == .comma);
                        } else colon_first + 1;
                        if (colon_second >= tok_len) return error.InvalidAstInvariant;
                        if (asm_node.inputs.len != 0) {
                            if (colon_second == rparen) return error.InvalidAstInvariant;
                            for (asm_node.inputs[1..]) |item| try self.expectMinTok(item, 1);
                        } else if (colon_second != rparen and colon_second + 1 >= tok_len) {
                            return error.InvalidAstInvariant;
                        }
                        if (asm_node.ast.clobbers.unwrap()) |clobbers| {
                            if (colon_second == rparen) return error.InvalidAstInvariant;
                            try self.expectMinTok(clobbers, 1);
                        }
                    }
                },
                .error_set_decl => {
                    const lbrace, const rbrace = data.token_and_token;
                    if (lbrace >= rbrace or self.token_tags[lbrace] != .l_brace or
                        self.token_tags[rbrace] != .r_brace) return error.InvalidAstInvariant;
                    if (lbrace + 2 == rbrace) {
                        if (self.token_tags[lbrace + 1] != .identifier)
                            return error.InvalidAstInvariant;
                    } else for (lbrace + 1..rbrace) |idx| switch (self.token_tags[idx]) {
                        .identifier, .doc_comment => {},
                        .comma => if (idx == lbrace + 1 or
                            self.token_tags[idx - 1] != .identifier)
                            return error.InvalidAstInvariant,
                        else => return error.InvalidAstInvariant,
                    };
                },
                .anyframe_type => if (tok + 1 >= tok_len) return error.InvalidAstInvariant,
                .builtin_call_two, .builtin_call => {
                    if (tok_tag != .builtin or @as(usize, tok) + 2 >= tok_len)
                        return error.InvalidAstInvariant;
                    var next_tok: usize = @as(usize, tok) + 2;
                    while (next_tok < tok_len and
                        self.token_tags[next_tok] == .builtin) : (next_tok += 2)
                    {
                        if (next_tok + 2 >= tok_len) return error.InvalidAstInvariant;
                    }
                },
                .array_init_dot_two, .struct_init_dot_two => {
                    const first, const second = data.opt_node_and_opt_node;
                    if (first == .none and second == .none and tok + 1 >= tok_len)
                        return error.InvalidAstInvariant;
                    if (meta.base == .struct_init_dot_two) {
                        try self.expectMinTok(first, 3);
                        try self.expectMinTok(second, 3);
                    }
                },
                .struct_init_dot => try self.expectRangeMinTok(data.extra_range, 3),
                .struct_init_one => try self.expectMinTok(data.node_and_opt_node[1], 3),
                .struct_init => {
                    const range = self.view.extraData(data.node_and_extra[1], Ast.Node.SubRange);
                    try self.expectRangeMinTok(range, 3);
                },
                .array_access, .array_type => try self.expectMinTok(data.node_and_node[1], 1),
                .array_type_sentinel => {
                    const extra = self.view.extraData(
                        data.node_and_extra[1],
                        Ast.Node.ArrayTypeSentinel,
                    );
                    try self.expectMinTok(extra.sentinel, 1);
                    try self.expectMinTok(extra.elem_type, 1);
                },
                .slice_sentinel => {
                    const extra = self.view.extraData(
                        data.node_and_extra[1],
                        Ast.Node.SliceSentinel,
                    );
                    try self.expectMinTok(extra.sentinel, 1);
                },
                .@"catch" => {
                    const rhs_first = try self.safeFirstToken(@backingInt(data.node_and_node[1]));
                    if (rhs_first == 0 or tok >= rhs_first) return error.InvalidAstInvariant;
                    const prev = self.token_tags[rhs_first - 1];
                    if (prev != .pipe and prev != .keyword_catch) return error.InvalidAstInvariant;
                },
                .field_access => {
                    const name_tok = data.node_and_token[1];
                    if (name_tok == 0 or self.token_tags[name_tok] != .identifier or
                        self.token_tags[name_tok - 1] != .period) return error.InvalidAstInvariant;
                },
                .unwrap_optional => if (data.node_and_token[1] == 0)
                    return error.InvalidAstInvariant,
                .@"break", .@"continue" => if (data.opt_token_and_opt_node[0].unwrap()) |lbl| {
                    if (lbl == 0 or self.token_tags[lbl] != .identifier or
                        self.token_tags[lbl - 1] != .colon) return error.InvalidAstInvariant;
                },
                .assign_destructure => {
                    if (@as(usize, tok) + 1 >= tok_len) return error.InvalidAstInvariant;
                    const first_var = self.extra[@backingInt(data.extra_and_node[0]) + 1];
                    if (node_meta.get(self.node_tags[first_var]).first_kind != .var_prefix)
                        try self.expectMinTok(@as(Ast.Node.Index, @fromBackingInt(first_var)), 1);
                },
                inline .ptr_type_aligned, .ptr_type_sentinel => |active| try self.checkPtrClauses(
                    tok,
                    if (active == .ptr_type_sentinel) data.opt_node_and_node[0] else .none,
                    if (active == .ptr_type_aligned) data.opt_node_and_node[0] else .none,
                    .none,
                    data.opt_node_and_node[1],
                ),
                inline .ptr_type, .ptr_type_bit_range => |active| {
                    const Extra = if (active == .ptr_type)
                        Ast.Node.PtrType
                    else
                        Ast.Node.PtrTypeBitRange;
                    const extra = self.view.extraData(data.extra_and_node[0], Extra);
                    if (active == .ptr_type_bit_range) {
                        try self.expectMinTok(extra.bit_range_start, 1);
                        try self.expectMinTok(extra.bit_range_end, 1);
                    }
                    const align_opt = if (active == .ptr_type)
                        extra.align_node
                    else
                        extra.align_node.toOptional();
                    try self.checkPtrClauses(
                        tok,
                        extra.sentinel,
                        align_opt,
                        extra.addrspace_node,
                        data.extra_and_node[1],
                    );
                },
                .fn_decl => {
                    const proto_tag = self.node_tags[@backingInt(data.node_and_node[0])];
                    if (node_meta.get(proto_tag).first_kind != .fn_prefix or proto_tag == .fn_decl)
                        return error.InvalidAstInvariant;
                },
                .fn_proto_simple, .fn_proto_multi, .fn_proto_one, .fn_proto => {
                    if (tok + 1 >= tok_len) return error.InvalidAstInvariant;
                    const lparen = tok + 1 + @intFromBool(self.token_tags[tok + 1] == .identifier);
                    if (lparen >= tok_len or self.token_tags[lparen] != .l_paren)
                        return error.InvalidAstInvariant;
                    var param_buf: [1]Ast.Node.Index = undefined;
                    const proto = self.view.fullFnProto(&param_buf, node).?;
                    const ret = proto.ast.return_type.unwrap() orelse
                        return error.InvalidAstInvariant;
                    const ret_first = try self.safeFirstToken(@backingInt(ret));
                    if (ret_first == 0) return error.InvalidAstInvariant;
                    const maybe_bang = ret_first - 1;
                    const is_bang = self.token_tags[maybe_bang] == .bang;
                    if (is_bang and maybe_bang == 0) return error.InvalidAstInvariant;
                    var rparen = maybe_bang - @intFromBool(is_bang);
                    inline for (.{
                        proto.ast.align_expr,   proto.ast.addrspace_expr,
                        proto.ast.section_expr, proto.ast.callconv_expr,
                    }) |clause| if (clause.unwrap()) |clause_node| {
                        const clause_first = try self.safeFirstToken(@backingInt(clause_node));
                        if (clause_first < 3 or
                            @as(usize, self.view.lastToken(clause_node)) + 1 >= tok_len)
                            return error.InvalidAstInvariant;
                        rparen = @min(rparen, clause_first - 3);
                    };
                    if (rparen <= lparen or self.token_tags[rparen] != .r_paren)
                        return error.InvalidAstInvariant;
                    var param_index: usize = 0;
                    var cur: usize = lparen;
                    while (true) {
                        cur += 1;
                        if (cur >= rparen) {
                            if (cur == rparen) break;
                            return error.InvalidAstInvariant;
                        }
                        switch (self.token_tags[cur]) {
                            .doc_comment, .comma, .keyword_anytype => continue,
                            .ellipsis3 => break,
                            .keyword_noalias, .keyword_comptime => {
                                cur += 1;
                                if (cur >= rparen) return error.InvalidAstInvariant;
                            },
                            else => {},
                        }
                        if (self.token_tags[cur] == .identifier and cur + 1 < rparen and
                            self.token_tags[cur + 1] == .colon)
                        {
                            cur += 2;
                            if (cur >= rparen) return error.InvalidAstInvariant;
                        }
                        if (self.token_tags[cur] == .keyword_anytype) continue;
                        if (param_index >= proto.ast.params.len) return error.InvalidAstInvariant;
                        const param = proto.ast.params[param_index];
                        param_index += 1;
                        const param_first = try self.safeFirstToken(@backingInt(param));
                        const param_last = self.view.lastToken(param);
                        if (param_first != cur or param_last < param_first or param_last >= rparen)
                            return error.InvalidAstInvariant;
                        cur = param_last;
                    }
                    if (param_index != proto.ast.params.len) return error.InvalidAstInvariant;
                },
                .for_simple, .@"for" => {
                    if (tok + 1 >= tok_len or self.token_tags[tok + 1] != .l_paren)
                        return error.InvalidAstInvariant;
                    const last_input: Ast.Node.Index = if (tag == .for_simple)
                        data.node_and_node[0]
                    else
                        @fromBackingInt(self.extra[
                            @backingInt(data.@"for"[0]) +
                                data.@"for"[1].inputs - 1
                        ]);
                    const last_cond = self.view.lastToken(last_input);
                    if (last_cond >= tok_len or tok_len - last_cond <= 3)
                        return error.InvalidAstInvariant;
                    const payload_tok = last_cond + 3 +
                        @intFromBool(self.token_tags[last_cond + 1] == .comma);
                    if (payload_tok >= tok_len or self.token_tags[payload_tok - 1] != .pipe)
                        return error.InvalidAstInvariant;
                    var cur = payload_tok;
                    while (true) {
                        if (cur >= tok_len) return error.InvalidAstInvariant;
                        if (self.token_tags[cur] == .asterisk) cur += 1;
                        if (cur + 1 >= tok_len or self.token_tags[cur] != .identifier)
                            return error.InvalidAstInvariant;
                        cur += 1;
                        if (self.token_tags[cur] == .comma) cur += 1;
                        if (cur >= tok_len) return error.InvalidAstInvariant;
                        if (self.token_tags[cur] == .pipe) break;
                    }
                    if (tag == .@"for" and data.@"for"[1].has_else) {
                        const then_node: Ast.Node.Index = @fromBackingInt(self.extra[
                            @backingInt(data.@"for"[0]) +
                                data.@"for"[1].inputs
                        ]);
                        if (@as(usize, self.view.lastToken(then_node)) + 1 >= tok_len)
                            return error.InvalidAstInvariant;
                    }
                },
                .test_decl => if (data.opt_token_and_node[0].unwrap()) |name_tok| {
                    const name_tag = self.token_tags[name_tok];
                    if (name_tag != .string_literal and name_tag != .identifier)
                        return error.InvalidAstInvariant;
                },
                .simple_var_decl, .aligned_var_decl, .local_var_decl, .global_var_decl => {
                    const var_decl = self.view.fullVarDecl(node).?;
                    const need: usize = if (var_decl.ast.type_node != .none) 2 else 1;
                    if ((tok_tag != .keyword_const and tok_tag != .keyword_var) or
                        tok + need >= tok_len) return error.InvalidAstInvariant;
                    try self.expectMinTok(var_decl.ast.align_node, 2);
                    try self.expectMinTok(var_decl.ast.addrspace_node, 2);
                    try self.expectMinTok(var_decl.ast.section_node, 2);
                    try self.expectMinTok(var_decl.ast.init_node, 1);
                },
                .if_simple, .@"if", .while_simple, .while_cont, .@"while" => {
                    if (@as(usize, tok) + 1 >= tok_len) return error.InvalidAstInvariant;
                    const cond_node, const then_node, const cont_opt, const has_else =
                        switch (meta.base) {
                            .if_simple, .while_simple => .{
                                data.node_and_node[0],
                                data.node_and_node[1],
                                Ast.Node.OptionalIndex.none,
                                false,
                            },
                            .@"if" => branch_blk: {
                                const extra = self.view.extraData(
                                    data.node_and_extra[1],
                                    Ast.Node.If,
                                );
                                break :branch_blk .{
                                    data.node_and_extra[0],
                                    extra.then_expr,
                                    Ast.Node.OptionalIndex.none,
                                    true,
                                };
                            },
                            .while_cont => cont_blk: {
                                const extra = self.view.extraData(
                                    data.node_and_extra[1],
                                    Ast.Node.WhileCont,
                                );
                                break :cont_blk .{
                                    data.node_and_extra[0],
                                    extra.then_expr,
                                    extra.cont_expr.toOptional(),
                                    false,
                                };
                            },
                            .@"while" => while_blk: {
                                const extra = self.view.extraData(
                                    data.node_and_extra[1],
                                    Ast.Node.While,
                                );
                                break :while_blk .{
                                    data.node_and_extra[0],
                                    extra.then_expr,
                                    extra.cont_expr,
                                    true,
                                };
                            },
                            else => unreachable,
                        };
                    const cond_last: usize = self.view.lastToken(cond_node);
                    if (cond_last + 2 >= tok_len) return error.InvalidAstInvariant;
                    if (self.token_tags[cond_last + 2] == .pipe)
                        try self.checkCapturePipe(cond_last + 3, true);
                    if (cont_opt.unwrap()) |cont_node| {
                        try self.expectMinTok(cont_node, 2);
                        if (@as(usize, self.view.lastToken(cont_node)) + 1 >= tok_len)
                            return error.InvalidAstInvariant;
                    }
                    if (has_else) {
                        const else_tok: usize = @as(usize, self.view.lastToken(then_node)) + 1;
                        if (else_tok + 1 >= tok_len) return error.InvalidAstInvariant;
                        if (self.token_tags[else_tok + 1] == .pipe)
                            try self.checkCapturePipe(else_tok + 2, false);
                    }
                },
                .container_field_init => try self.expectMinTok(data.node_and_opt_node[1], 1),
                .container_field_align => try self.expectMinTok(data.node_and_node[1], 2),
                .container_field => {
                    const extra = self.view.extraData(
                        data.node_and_extra[1],
                        Ast.Node.ContainerField,
                    );
                    try self.expectMinTok(extra.align_expr, 2);
                    try self.expectMinTok(extra.value_expr, 1);
                },
                .switch_case_one, .switch_case => {
                    const is_inl = tag == .switch_case_inline_one or tag == .switch_case_inline;
                    if (self.switchCaseFirstValue(meta.base, data)) |first_val| {
                        const val_tok = try self.safeFirstToken(@backingInt(first_val));
                        if (tok == 0 or (is_inl and val_tok == 0) or val_tok > tok)
                            return error.InvalidAstInvariant;
                    } else if (tok < 1 + @as(u32, @intFromBool(is_inl)))
                        return error.InvalidAstInvariant;
                    if (@as(usize, tok) + 1 >= tok_len) return error.InvalidAstInvariant;
                    if (self.token_tags[tok + 1] == .pipe)
                        try self.checkCapturePipe(@as(usize, tok) + 2, true);
                },
                else => {},
            }
        }
    };
};

const Metrics = struct {
    const visiting: Metrics = .{ .max_depth = std.math.maxInt(usize) };

    max_depth: usize = 0,
    emitted_nodes: usize = 0,
    emitted_bytes: usize = 0,
    opaque_nodes: usize = 0,

    fn merge(self: *Metrics, child: Metrics, depth_step: usize) void {
        self.max_depth = @max(self.max_depth, depth_step +| child.max_depth);
        self.emitted_nodes +|= child.emitted_nodes;
        self.emitted_bytes +|= child.emitted_bytes;
        self.opaque_nodes +|= child.opaque_nodes;
    }
};

const VisitToken = struct { key: NodeKey, slot: *Metrics, cap: u32 };
const VisitResult = union(enum) { cached: Metrics, entered: VisitToken };

const Validator = struct {
    const Self = @This();
    const Writer = std.Io.Writer;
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

    fn run(self: *Self, comptime func: anytype, args: anytype) CheckError!void {
        var fail_path: check.FailPath = .{};
        const out: ?*check.FailPath = if (self.diagnostic_out != null) &fail_path else null;
        _ = @call(.auto, func, args ++ .{out}) catch |err| return self.fail(fail_path.slice(), err);
    }

    fn writePath(self: *const Self, segs: []const Segment, writer: *Writer) Writer.Error!void {
        var first = true;
        for ([_][]const Segment{ self.path.items, segs }) |list| for (list) |seg| {
            if (!first) try writer.writeAll(" -> ");
            try seg.format(writer);
            first = false;
        };
    }

    fn formatPath(self: *const Self, segments: []const Segment) Allocator.Error![]u8 {
        if (self.path.items.len == 0 and segments.len == 0)
            return self.allocator.dupe(u8, "<root>");
        var scratch: [128]u8 = undefined;
        var counter: Writer.Discarding = .init(&scratch);
        self.writePath(segments, &counter.writer) catch unreachable;
        const len = std.math.cast(usize, counter.fullCount()) orelse return error.OutOfMemory;
        const buf = try self.allocator.alloc(u8, len);
        var fixed = Writer.fixed(buf);
        self.writePath(segments, &fixed) catch unreachable;
        std.debug.assert(fixed.end == buf.len);
        return buf;
    }

    fn failWithCode(self: *Self, segs: []const Segment, err: errors.Error, code: ?Code) CheckError {
        @branchHint(.cold);
        const slot = self.diagnostic_out orelse return err;
        const path = self.formatPath(segs) catch |alloc_err| return alloc_err;
        const diag_code = code orelse Diagnostics.codeFromError(err);
        const detail = Diagnostics.errorDetail(err);
        slot.* = Diagnostic.initOwned(self.allocator, diag_code, path, detail) catch |alloc_err| {
            self.allocator.free(path);
            return alloc_err;
        };
        return err;
    }

    fn fail(self: *Self, segments: []const Segment, err: errors.Error) CheckError {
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

    fn addBytes(self: *Self, metrics: ?*Metrics, count: usize) CheckError!void {
        self.totals.estimated_emitted_bytes +|= count;
        if (self.totals.estimated_emitted_bytes > self.options.max_emitted_bytes)
            return self.fail(&.{}, error.ByteBudgetExceeded);
        if (metrics) |acc| acc.emitted_bytes +|= count;
    }

    fn beginNode(self: *Self, cost: usize) CheckError!Metrics {
        self.totals.unique_nodes += 1;
        try self.addEmittedNodes(cost);
        try self.addBytes(null, cost);
        return .{ .emitted_nodes = cost, .emitted_bytes = cost };
    }

    fn beginVisit(self: *Self, key: NodeKey, depth: usize) CheckError!VisitResult {
        const gop = try self.states.getOrPut(self.allocator, key);
        const slot = gop.value_ptr;
        if (gop.found_existing) {
            if (slot.max_depth == Metrics.visiting.max_depth)
                return self.fail(&.{}, error.CycleDetected);
            try self.enterDepth(depth +| slot.max_depth);
            try self.addEmittedNodes(slot.emitted_nodes);
            try self.addBytes(null, slot.emitted_bytes);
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

    fn checkUnicode(
        self: *Self,
        segs: []const Segment,
        text: []const u8,
        err: errors.Error,
        code: ?Code,
    ) CheckError!void {
        if (self.options.strict_unicode and !token_check.isSafeUnicode(text))
            return self.failWithCode(segs, err, code);
    }

    fn checkName(
        self: *Self,
        metrics: ?*Metrics,
        seg: ?Segment,
        role: NameRole,
        maybe: ?[]const u8,
    ) CheckError!void {
        const spelling = maybe orelse return;
        try self.addBytes(metrics, spelling.len);
        if (!self.options.validate_token_spellings) return;
        const segs: []const Segment = if (seg) |item| &.{item} else &.{};
        const code: Code = if (role == .capture) .invalid_capture else .invalid_identifier;
        check.validateNameRole(role, spelling) catch |err|
            return self.failWithCode(segs, err, code);
        try self.checkUnicode(segs, spelling, error.InvalidIdentifier, code);
    }

    fn checkCapture(
        self: *Self,
        metrics: ?*Metrics,
        seg: Segment,
        maybe: ?ControlFlow.Capture,
    ) CheckError!void {
        const cap = maybe orelse return;
        try self.checkName(metrics, seg, .capture, cap.name);
        if (cap.by_pointer and check.isRenderedUnderscore(cap.name))
            return self.failWithCode(&.{seg}, error.InvalidIdentifier, .invalid_capture);
    }

    fn checkSlot(
        self: *Self,
        metrics: ?*Metrics,
        slot: []const u8,
        role: NameRole,
        text: ?[]const u8,
    ) CheckError!void {
        return self.checkName(metrics, .{ .slot = slot }, role, text);
    }

    fn checkNamed(
        self: *Self,
        metrics: ?*Metrics,
        comptime plural: []const u8,
        role: NameRole,
        name: []const u8,
        index: usize,
    ) CheckError!Segment {
        try self.checkName(metrics, .{ .indexed = .{ plural, index } }, role, name);
        return check.namedOrIndexed(plural[0 .. plural.len - 1], plural, name, index);
    }

    const SpellingKind = enum { doc, extern_lib, comment };

    fn checkSpelling(
        self: *Self,
        metrics: ?*Metrics,
        comptime kind: SpellingKind,
        value: anytype,
    ) CheckError!void {
        const text: ?[]const u8 = if (kind != .extern_lib) value else switch (value) {
            .@"extern" => |lib| lib,
            else => null,
        };
        if (text) |bytes| try self.addBytes(metrics, bytes.len + if (kind == .comment) 4 else 0);
        if (!self.options.validate_token_spellings) return;
        const result = if (kind != .extern_lib)
            check.docComment(text)
        else
            check.externLibrary(value);
        const slot = switch (kind) {
            .doc => "doc_comment",
            .extern_lib => "modifier.extern",
            .comment => "comment",
        };
        result catch |err| return self.fail(&.{.{ .slot = slot }}, err);
        if (text) |bytes|
            try self.checkUnicode(&.{.{ .slot = slot }}, bytes, error.InvalidLiteral, null);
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
                try self.checkSpelling(metrics, .doc, field_val);
            } else if (FieldType == Declaration.Modifier) {
                try self.checkSpelling(metrics, .extern_lib, field_val);
            } else if (FieldType == Declaration.Test.Name) {
                switch (field_val) {
                    .none => {},
                    inline .string, .identifier => |text| try self.addBytes(metrics, text.len),
                }
                if (self.options.validate_token_spellings) {
                    try self.run(check.testName, .{field_val});
                    switch (field_val) {
                        .none => {},
                        inline .string, .identifier => |text, name_tag| try self.checkUnicode(
                            &.{.{ .slot = "name" }},
                            text,
                            if (name_tag == .string)
                                error.InvalidLiteral
                            else
                                error.InvalidIdentifier,
                            null,
                        ),
                    }
                }
            } else if (FieldType == Container.Kind) {
                switch (field_val) {
                    inline .@"struct", .@"enum" => |info| {
                        try self.mergeChild(metrics, "backing_type", info.backing_type, depth);
                    },
                    .@"union" => |tag| switch (tag) {
                        inline else => |payload, name| {
                            const tag_slot = "tag_type." ++ @tagName(name);
                            try self.mergeChild(metrics, tag_slot, payload, depth);
                        },
                    },
                }
            } else if (FieldType == Expression.Initializer.Entries) switch (field_val) {
                inline else => |list, tag| try self.mergeSlice(metrics, list, @tagName(tag), depth),
            } else if (FieldType == Expression.Postfix.Operation) switch (field_val) {
                .deref, .unwrap_optional => {},
                .field => |name| try self.checkSlot(metrics, "postfix.field", .identifier, name),
                .index => |idx| try self.mergeChild(metrics, "postfix.index", idx, depth),
                .slice => |ptr| metrics.merge(try self.visitValue(ptr, depth), 0),
            } else if (Inner == []const u8) {
                if (ParentType == Field and comptime std.mem.eql(u8, field_name, "name")) continue;
                const role = comptime check.stringFieldRole(ParentType, field_name);
                try self.checkSlot(metrics, slot, role, field_val);
            } else if (FieldType == ?ControlFlow.Capture) {
                try self.checkCapture(metrics, .{ .slot = slot }, field_val);
            } else if (FieldType == ?ControlFlow.ElseBranch) {
                if (field_val) |branch| {
                    const cap_slot = prefix ++ "else_capture";
                    try self.checkSlot(metrics, cap_slot, .capture, branch.capture);
                    try self.mergeChild(metrics, prefix ++ "else_body", branch.body, depth);
                }
            } else if (comptime is_slice) {
                try self.mergeSlice(metrics, field_val, field_name, depth);
            } else switch (inner_info) {
                .void, .bool, .int, .float, .@"enum" => {},
                else => try self.mergeChild(metrics, slot, field_val, depth),
            }
        }
    }

    fn mergeSlice(
        self: *Self,
        metrics: *Metrics,
        items: anytype,
        comptime kind: []const u8,
        depth: usize,
    ) CheckError!void {
        if (@typeInfo(@TypeOf(items)) == .optional) {
            if (items) |slice| try self.mergeSlice(metrics, slice, kind, depth);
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
        var acc: Metrics = .{};
        for (items, 0..) |*item, index| switch (ElemType) {
            ControlFlow.Capture => try self.checkCapture(
                &acc,
                .{ .indexed = .{ "captures", index } },
                item.*,
            ),
            Expression.InitializerField => {
                const seg = try self.checkNamed(&acc, "fields", .identifier, item.name, index);
                try self.mergeAt(&acc, seg, &item.value, child_depth, 0);
            },
            Container.Member => switch (item.*) {
                .field => |field| {
                    const seg = try self.checkNamed(&acc, "fields", .identifier, field.name, index);
                    try self.mergeAt(&acc, seg, field, child_depth, 0);
                },
                .@"test" => |test_item| try self.mergeAt(
                    &acc,
                    .{ .indexed = .{ "members", index } },
                    test_item,
                    child_depth,
                    0,
                ),
                inline .function, .declaration => |entry| {
                    const seg = try self.checkNamed(&acc, "members", .binding, entry.name, index);
                    try self.mergeAt(&acc, seg, entry.declaration, child_depth, 0);
                },
            },
            else => {
                const seg: Segment = .{ .indexed = .{ kind, index } };
                try self.mergeAt(&acc, seg, item, child_depth, 0);
            },
        };
        self.finishVisit(token, acc);
        metrics.merge(acc, 1);
    }

    fn structPrefix(comptime ValueType: type) struct { bool, []const u8 } {
        return switch (ValueType) {
            ControlFlow.IfExpression => .{ false, "if." },
            Expression.PointerType => .{ false, "pointer_type." },
            Expression.Initializer => .{ false, "initializer." },
            Expression.Postfix.Slice => .{ false, "slice." },
            Block.Jump => .{ false, "" },
            Block.Assignment => .{ true, "assignment." },
            ControlFlow.If => .{ true, "if." },
            ControlFlow.While => .{ true, "while." },
            ControlFlow.For => .{ true, "for." },
            @FieldType(ControlFlow.ForInput, "range"),
            @FieldType(ControlFlow.SwitchCaseItem, "range"),
            => .{ true, "range." },
            else => .{ true, "" },
        };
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
            Block.Statement => self.visitStatement(value, depth),
            FunctionDeclaration => self.visitFunction(value, true, depth),
            ControlFlow.Body,
            ControlFlow.ContinueExpression,
            ControlFlow.ForInput,
            ControlFlow.SwitchCaseItem,
            => switch (value) {
                inline else => |payload| self.visitValue(payload, depth),
            },
            FunctionDeclaration.Parameter => param_blk: {
                var param_metrics: Metrics = .{};
                const spec_bytes: usize = if (value.type_spec == .@"anytype") 9 else 2;
                const qual_bytes: usize = if (value.qualifier != .none) 9 else 0;
                try self.addBytes(&param_metrics, spec_bytes + qual_bytes);
                try self.checkName(&param_metrics, null, .parameter, value.name);
                if (value.type_spec != .explicit) break :param_blk param_metrics;
                try self.pushPath(.{ .slot = "type_expression" });
                defer self.popPath();
                param_metrics.merge(try self.visitValue(value.type_spec.explicit, depth), 0);
                break :param_blk param_metrics;
            },
            else => struct_blk: {
                if (@typeInfo(ValueType) != .@"struct")
                    @compileError("unsupported descriptor type: " ++ @typeName(ValueType));
                const is_node, const prefix = comptime structPrefix(ValueType);
                if (is_node) try self.enterDepth(depth);
                switch (ValueType) {
                    Declaration => try self.run(check.declaration, .{value}),
                    Declaration.Test => try self.run(check.testDeclaration, .{value}),
                    Container => try self.run(check.container, .{ value, true }),
                    ControlFlow.Switch => try self.run(check.switchProngs, .{value.prongs}),
                    ControlFlow.If, ControlFlow.While, ControlFlow.For => try self
                        .run(check.controlFlow, .{value}),
                    Expression.PointerType => if (value.kind == .c and value.is_allowzero) {
                        const seg: Segment = .{ .slot = "pointer_type.is_allowzero" };
                        return self.fail(&.{seg}, error.UnsupportedPointerQualifier);
                    },
                    else => {},
                }
                const extra_node = ValueType == Container and
                    value.kind == .@"enum" and value.kind.@"enum".non_exhaustive;
                var metrics = if (is_node)
                    try self.beginNode(1 + @as(usize, @intFromBool(extra_node)))
                else
                    Metrics{};
                try self.visitStructFields(&metrics, prefix, value, depth);
                break :struct_blk metrics;
            },
        };
    }

    fn visitFunction(
        self: *Self,
        function: FunctionDeclaration,
        comptime is_named: bool,
        depth: usize,
    ) CheckError!Metrics {
        try self.enterDepth(depth);
        try self.run(check.functionHeader, .{ &function, is_named });
        var metrics: Metrics = .{};
        try self.checkSpelling(&metrics, .doc, function.doc_comment);
        try self.checkSpelling(&metrics, .extern_lib, function.modifier);
        try self.run(check.functionParams, .{ function.parameters, is_named });
        const cost: usize = if (!is_named or function.modifier == .@"extern") 1 else 2;
        metrics.merge(try self.beginNode(cost), 0);
        try self.mergeSlice(&metrics, function.parameters, "parameters", depth);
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
            .declaration => |local| {
                var metrics: Metrics = .{};
                try self.checkSlot(&metrics, "declaration.name", .binding, local.name);
                try self.run(check.localDeclaration, .{local});
                metrics.merge(try self.beginNode(1), 0);
                inline for (.{ "type_expression", "alignment", "value" }) |slot|
                    try self.mergeChild(&metrics, slot, @field(local, slot), depth);
                return metrics;
            },
            inline .@"comptime", .@"defer", .@"errdefer" => |payload, tag| {
                const slot = @tagName(tag);
                check.branchStatement(payload, false) catch |err|
                    return self.fail(&.{.{ .slot = slot }}, err);
                var metrics = try self.beginNode(1);
                try self.mergeChild(&metrics, slot, payload, depth);
                return metrics;
            },
            .comment => |text| {
                var metrics: Metrics = .{};
                try self.checkSpelling(&metrics, .comment, text);
                return metrics;
            },
            inline else => |payload| self.visitValue(payload, depth),
        };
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
                        if (comptime ptr.child == u8) {
                            try self.addBytes(&metrics, payload.len);
                        } else if (comptime ptr.child == []const u8) {
                            for (payload) |item| try self.addBytes(&metrics, item.len + 2);
                        } else @compileError("unhandled expression slice: " ++ @tagName(tag));
                        if (self.options.validate_token_spellings) {
                            try self.run(check.exprLeaf, .{expr});
                            if (self.options.strict_unicode) {
                                const is_ident = tag == .identifier or tag == .enum_literal or
                                    tag == .error_value or tag == .error_set_type;
                                const unicode_err: errors.Error = if (is_ident)
                                    error.InvalidIdentifier
                                else
                                    error.InvalidLiteral;
                                if (comptime ptr.child == u8) {
                                    try self.checkUnicode(&.{}, payload, unicode_err, null);
                                } else for (payload, 0..) |item, idx| {
                                    const seg_name = if (tag == .error_set_type)
                                        "error_set"
                                    else
                                        "multiline_string_literal";
                                    try self.checkUnicode(
                                        &.{.{ .indexed = .{ seg_name, idx } }},
                                        item,
                                        unicode_err,
                                        null,
                                    );
                                }
                            }
                        }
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
