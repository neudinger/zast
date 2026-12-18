//! Preflight descriptor-graph validation and post-emission AST invariant checks.
//!
//! `Validation` provides two independent safety layers:
//!
//! 1. **Preflight descriptor validation** (`validateDeclaration` for named root
//!    declarations and `validate` for standalone built-in descriptors): walks
//!    borrowed descriptor graphs in `O(|V| + |E|)` time using three-color DFS
//!    with memoized subtree metrics. Detects pointer and slice cycles
//!    (`CycleDetected`), excessive nesting (`DepthLimitExceeded`), exponential
//!    shared-DAG expansion (`NodeBudgetExceeded`), malformed token spellings
//!    (`IdentifierError`, `LiteralError`), unsupported qualifiers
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
//!     const report = try zast.Validation.validate(allocator, &doubled, .{}, null);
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
const Diagnostics = @import("Diagnostics.zig");
const AstContext = @import("AstContext.zig");
const Block = @import("Block.zig");
const ControlFlow = @import("ControlFlow.zig");
const Declaration = @import("Declaration.zig");
const EnumDeclaration = @import("EnumDeclaration.zig");
const Expression = @import("Expression.zig").Expression;
const Field = @import("Field.zig");
const FunctionDeclaration = @import("FunctionDeclaration.zig");
const Identifier = @import("Identifier.zig");
const Literal = @import("Literal.zig");
const StructDeclaration = @import("StructDeclaration.zig");
const UnionDeclaration = @import("UnionDeclaration.zig");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const Diagnostic = Diagnostics.Diagnostic;
const PathSegment = Diagnostics.PathSegment;

/// Graph-validation error domain (`errors.ValidationError`).
pub const Error = errors.ValidationError;

/// Combined error set returned by preflight descriptor validators.
pub const CheckError = Allocator.Error || errors.Error;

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

/// Validate one named root declaration descriptor before emitting it.
///
/// Accepts both built-in descriptors (`Declaration`, `EnumDeclaration`,
/// `UnionDeclaration`, `StructDeclaration`, `FunctionDeclaration`, by value or
/// single-item pointer) and custom root emitters (governed by
/// `options.opaque_policy`). Validates `name` as a binding identifier when
/// `options.validate_token_spellings` is `true`.
///
/// Resets `diagnostic_out.*` to `null` when provided; on any non-allocation
/// error, populates it with an owned `Diagnostic` freed via `deinit(allocator)`.
pub fn validateDeclaration(
    allocator: Allocator,
    description: anytype,
    name: []const u8,
    options: Options,
    diagnostic_out: ?*?Diagnostic,
) CheckError!Report {
    const BaseType = DerefType(@TypeOf(description));
    const desc_ptr: *const BaseType = if (@TypeOf(description) == BaseType)
        &description
    else
        description;
    return runRoot(allocator, true, desc_ptr, name, options, diagnostic_out);
}

/// Validate a standalone built-in descriptor graph starting at `target`.
///
/// Accepts `Expression`, `Block`, `Declaration`, `EnumDeclaration`,
/// `UnionDeclaration`, `StructDeclaration`, or `FunctionDeclaration` (by value
/// or single-item pointer; prefer passing `&target` to preserve root pointer
/// identity on direct self-cycles). Named function definitions require named
/// parameters. Unsupported types are rejected at compile time.
///
/// Resets `diagnostic_out.*` to `null` when provided and populates an owned
/// `Diagnostic` on any non-allocation error.
pub fn validate(
    allocator: Allocator,
    target: anytype,
    options: Options,
    diagnostic_out: ?*?Diagnostic,
) CheckError!Report {
    const BaseType = DerefType(@TypeOf(target));
    const target_ptr: *const BaseType = if (@TypeOf(target) == BaseType) &target else target;
    return runRoot(allocator, false, target_ptr, null, options, diagnostic_out);
}

fn runRoot(
    allocator: Allocator,
    comptime allow_opaque: bool,
    target_ptr: anytype,
    declaration_name: ?[]const u8,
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

    if (declaration_name) |name| {
        try validator.pushPath(.{ .declaration = name });
        try validator.checkName(.binding, name);
    }
    defer if (declaration_name != null) validator.popPath();

    const BaseType = @typeInfo(@TypeOf(target_ptr)).pointer.child;
    _ = switch (BaseType) {
        Declaration,
        EnumDeclaration,
        UnionDeclaration,
        StructDeclaration,
        FunctionDeclaration,
        => try validator.visitValue(target_ptr, 0),
        Expression, Block => if (allow_opaque)
            try validator.visitOpaque(0, "custom root emitter")
        else
            try validator.visitValue(target_ptr, 0),
        else => if (allow_opaque)
            try validator.visitOpaque(0, "custom root emitter")
        else
            @compileError("Validation.validate expects a built-in descriptor, found " ++
                @typeName(BaseType)),
    };
    return validator.totals;
}

fn DerefType(comptime TargetType: type) type {
    return switch (@typeInfo(TargetType)) {
        .pointer => |info| if (info.size == .one) info.child else TargetType,
        else => TargetType,
    };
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
pub fn validateAstInvariants(context: *const AstContext) errors.ContextError!void {
    const node_count = context.nodes.len;
    if (node_count == 0) return error.MissingRootNode;

    const node_tags = context.nodes.items(.tag);
    const main_tokens = context.nodes.items(.main_token);
    const node_data = context.nodes.items(.data);
    if (node_tags[0] != .root) return error.InvalidRootNode;
    if (main_tokens[0] != 0) return error.InvalidAstInvariant;

    const token_tags = context.tokens.items(.tag);
    const token_starts = context.tokens.items(.start);
    const source_len = context.source.items.len;
    var prev_start: Ast.ByteOffset = 0;
    for (token_tags, token_starts, 0..) |tok_tag, tok_start, tok_idx| {
        if (tok_tag == .eof or tok_start > source_len) return error.InvalidAstInvariant;
        if (tok_idx != 0 and tok_start < prev_start) return error.InvalidAstInvariant;
        prev_start = tok_start;
    }

    const bounds: AstBounds = .{
        .node_count = node_count,
        .token_count = token_tags.len,
        .extra = context.extra_data.items,
    };
    for (context.declarations.items) |decl_word| try bounds.nodeWord(decl_word);
    for (1..node_count) |node_index| {
        try bounds.token(main_tokens[node_index]);
        try bounds.validateNodeData(node_tags[node_index], node_data[node_index]);
    }
}

const ExtraItem = enum { node, opt_node, token, sub_range };

const AstBounds = struct {
    node_count: usize,
    token_count: usize,
    extra: []const u32,

    fn nodeWord(self: AstBounds, word: u32) errors.ContextError!void {
        if (word == 0 or word >= self.node_count) return error.InvalidAstInvariant;
    }

    fn node(self: AstBounds, index: Ast.Node.Index) errors.ContextError!void {
        try self.nodeWord(@backingInt(index));
    }

    fn optNode(self: AstBounds, opt: Ast.Node.OptionalIndex) errors.ContextError!void {
        if (opt.unwrap()) |index| try self.node(index);
    }

    fn token(self: AstBounds, index: Ast.TokenIndex) errors.ContextError!void {
        if (index >= self.token_count) return error.InvalidAstInvariant;
    }

    fn optToken(self: AstBounds, opt: Ast.OptionalTokenIndex) errors.ContextError!void {
        if (opt.unwrap()) |index| try self.token(index);
    }

    fn extraSlice(
        self: AstBounds,
        extra_index: Ast.ExtraIndex,
        count: usize,
    ) errors.ContextError![]const u32 {
        const start: usize = @backingInt(extra_index);
        if (start > self.extra.len or count > self.extra.len - start) {
            return error.InvalidAstInvariant;
        }
        return self.extra[start .. start + count];
    }

    fn subRange(self: AstBounds, range: Ast.Node.SubRange) errors.ContextError!void {
        const start: usize = @backingInt(range.start);
        const end: usize = @backingInt(range.end);
        if (start > end or end > self.extra.len) return error.InvalidAstInvariant;
        for (self.extra[start..end]) |word| try self.nodeWord(word);
    }

    fn extraLayout(
        self: AstBounds,
        extra_index: Ast.ExtraIndex,
        comptime layout: []const ExtraItem,
    ) errors.ContextError!void {
        comptime var word_count: usize = 0;
        inline for (layout) |item| word_count += if (item == .sub_range) 2 else 1;
        const words = try self.extraSlice(extra_index, word_count);
        comptime var offset: usize = 0;
        inline for (layout) |item| {
            switch (item) {
                .node => try self.nodeWord(words[offset]),
                .opt_node => try self.optNode(@fromBackingInt(words[offset])),
                .token => try self.token(words[offset]),
                .sub_range => try self.subRange(.{
                    .start = @fromBackingInt(words[offset]),
                    .end = @fromBackingInt(words[offset + 1]),
                }),
            }
            offset += if (item == .sub_range) 2 else 1;
        }
    }

    fn validateNodeData(
        self: AstBounds,
        tag: Ast.Node.Tag,
        data: Ast.Node.Data,
    ) errors.ContextError!void {
        switch (tag) {
            .root => return error.InvalidAstInvariant,
            .identifier,
            .number_literal,
            .string_literal,
            .char_literal,
            .enum_literal,
            .anyframe_literal,
            .unreachable_literal,
            .error_value,
            => {},
            .negation,
            .negation_wrap,
            .bit_not,
            .bool_not,
            .address_of,
            .@"try",
            .optional_type,
            .deref,
            .@"errdefer",
            .@"defer",
            .@"suspend",
            .@"resume",
            .@"comptime",
            .@"nosuspend",
            => try self.node(data.node),
            .@"return" => try self.optNode(data.opt_node),
            .assign,
            .assign_mul,
            .assign_div,
            .assign_mod,
            .assign_add,
            .assign_sub,
            .assign_shl,
            .assign_shl_sat,
            .assign_shr,
            .assign_bit_and,
            .assign_bit_xor,
            .assign_bit_or,
            .assign_mul_wrap,
            .assign_add_wrap,
            .assign_sub_wrap,
            .assign_mul_sat,
            .assign_add_sat,
            .assign_sub_sat,
            .fn_decl,
            .array_type,
            .array_init_one,
            .array_init_one_comma,
            .error_union,
            .merge_error_sets,
            .@"orelse",
            .@"catch",
            .bool_or,
            .bool_and,
            .equal_equal,
            .bang_equal,
            .less_than,
            .greater_than,
            .less_or_equal,
            .greater_or_equal,
            .bit_and,
            .bit_xor,
            .bit_or,
            .shl,
            .shl_sat,
            .shr,
            .add,
            .sub,
            .add_wrap,
            .sub_wrap,
            .add_sat,
            .sub_sat,
            .array_cat,
            .mul,
            .div,
            .mod,
            .mul_wrap,
            .mul_sat,
            .array_access,
            .if_simple,
            .while_simple,
            .for_simple,
            .slice_open,
            .switch_range,
            .container_field_align,
            => {
                try self.node(data.node_and_node[0]);
                try self.node(data.node_and_node[1]);
            },
            .simple_var_decl,
            .fn_proto_simple,
            .block_two,
            .block_two_semicolon,
            .builtin_call_two,
            .builtin_call_two_comma,
            .struct_init_dot_two,
            .struct_init_dot_two_comma,
            .array_init_dot_two,
            .array_init_dot_two_comma,
            .container_decl_two,
            .container_decl_two_trailing,
            .tagged_union_two,
            .tagged_union_two_trailing,
            => {
                try self.optNode(data.opt_node_and_opt_node[0]);
                try self.optNode(data.opt_node_and_opt_node[1]);
            },
            .aligned_var_decl,
            .container_field_init,
            .call_one,
            .call_one_comma,
            .struct_init_one,
            .struct_init_one_comma,
            .for_range,
            => {
                try self.node(data.node_and_opt_node[0]);
                try self.optNode(data.node_and_opt_node[1]);
            },
            .ptr_type_aligned,
            .ptr_type_sentinel,
            .switch_case_one,
            .switch_case_inline_one,
            => {
                try self.optNode(data.opt_node_and_node[0]);
                try self.node(data.opt_node_and_node[1]);
            },
            .grouped_expression, .field_access, .unwrap_optional, .asm_simple, .asm_input => {
                try self.node(data.node_and_token[0]);
                try self.token(data.node_and_token[1]);
            },
            .asm_output => {
                try self.optNode(data.opt_node_and_token[0]);
                try self.token(data.opt_node_and_token[1]);
            },
            .anyframe_type => {
                try self.token(data.token_and_node[0]);
                try self.node(data.token_and_node[1]);
            },
            .test_decl => {
                try self.optToken(data.opt_token_and_node[0]);
                try self.node(data.opt_token_and_node[1]);
            },
            .error_set_decl, .multiline_string_literal => {
                try self.token(data.token_and_token[0]);
                try self.token(data.token_and_token[1]);
                if (data.token_and_token[0] > data.token_and_token[1]) {
                    return error.InvalidAstInvariant;
                }
            },
            .@"break", .@"continue" => {
                try self.optToken(data.opt_token_and_opt_node[0]);
                try self.optNode(data.opt_token_and_opt_node[1]);
            },
            .block,
            .block_semicolon,
            .builtin_call,
            .builtin_call_comma,
            .struct_init_dot,
            .struct_init_dot_comma,
            .array_init_dot,
            .array_init_dot_comma,
            .container_decl,
            .container_decl_trailing,
            .tagged_union,
            .tagged_union_trailing,
            => try self.subRange(data.extra_range),
            inline .fn_proto_multi,
            .global_var_decl,
            .local_var_decl,
            .fn_proto_one,
            .fn_proto,
            => |active| {
                const layout: []const ExtraItem = comptime switch (active) {
                    .fn_proto_multi => &.{.sub_range},
                    .global_var_decl => &.{ .opt_node, .opt_node, .opt_node, .opt_node },
                    .local_var_decl => &.{ .node, .node },
                    .fn_proto_one => &.{ .opt_node, .opt_node, .opt_node, .opt_node, .opt_node },
                    .fn_proto => &.{ .sub_range, .opt_node, .opt_node, .opt_node, .opt_node },
                    else => unreachable,
                };
                try self.extraLayout(data.extra_and_opt_node[0], layout);
                try self.optNode(data.extra_and_opt_node[1]);
            },
            inline .ptr_type,
            .ptr_type_bit_range,
            .switch_case,
            .switch_case_inline,
            => |active| {
                const layout: []const ExtraItem = comptime switch (active) {
                    .ptr_type => &.{ .opt_node, .opt_node, .opt_node },
                    .ptr_type_bit_range => &.{ .opt_node, .node, .opt_node, .node, .node },
                    .switch_case, .switch_case_inline => &.{.sub_range},
                    else => unreachable,
                };
                try self.extraLayout(data.extra_and_node[0], layout);
                try self.node(data.extra_and_node[1]);
            },
            .assign_destructure => {
                const extra_index, const value_expr = data.extra_and_node;
                const count_word = (try self.extraSlice(extra_index, 1))[0];
                if (count_word == 0) return error.InvalidAstInvariant;
                const start: Ast.ExtraIndex = @fromBackingInt(@backingInt(extra_index) + 1);
                for (try self.extraSlice(start, count_word)) |word| try self.nodeWord(word);
                try self.node(value_expr);
            },
            inline .call,
            .call_comma,
            .struct_init,
            .struct_init_comma,
            .array_init,
            .array_init_comma,
            .container_decl_arg,
            .container_decl_arg_trailing,
            .tagged_union_enum_tag,
            .tagged_union_enum_tag_trailing,
            .@"switch",
            .switch_comma,
            .array_type_sentinel,
            .slice,
            .@"if",
            .while_cont,
            .container_field,
            .slice_sentinel,
            .@"while",
            .@"asm",
            => |active| {
                const layout: []const ExtraItem = comptime switch (active) {
                    .array_type_sentinel, .slice, .@"if", .while_cont, .container_field => &.{
                        .node, .node,
                    },
                    .slice_sentinel => &.{ .node, .opt_node, .node },
                    .@"while" => &.{ .opt_node, .node, .node },
                    .@"asm" => &.{ .sub_range, .opt_node, .token },
                    else => &.{.sub_range},
                };
                try self.node(data.node_and_extra[0]);
                try self.extraLayout(data.node_and_extra[1], layout);
            },
            .@"for" => {
                const extra_index, const for_info = data.@"for";
                if (for_info.inputs == 0) return error.InvalidAstInvariant;
                const count: usize =
                    @as(usize, for_info.inputs) + 1 + @intFromBool(for_info.has_else);
                for (try self.extraSlice(extra_index, count)) |word| try self.nodeWord(word);
            },
        }
    }
};

fn typeKey(comptime Target: type) usize {
    const Marker = struct {
        comptime {
            _ = Target;
        }
        var byte: u8 = 0;
    };
    return @intFromPtr(&Marker.byte);
}

const NodeKey = struct {
    type_key: usize,
    addr: usize,
    len: usize,

    fn fromPtr(ptr: anytype) NodeKey {
        return .{ .type_key = typeKey(@TypeOf(ptr)), .addr = @intFromPtr(ptr), .len = 0 };
    }

    fn fromSlice(slice: anytype) NodeKey {
        return .{
            .type_key = typeKey(@TypeOf(slice)),
            .addr = @intFromPtr(slice.ptr),
            .len = slice.len,
        };
    }
};

const SubtreeMetrics = struct {
    max_depth: usize = 0,
    emitted_nodes: usize = 0,
    opaque_nodes: usize = 0,

    fn merge(self: *SubtreeMetrics, child: SubtreeMetrics, depth_step: usize) void {
        self.max_depth = @max(self.max_depth, depth_step +| child.max_depth);
        self.emitted_nodes +|= child.emitted_nodes;
        self.opaque_nodes +|= child.opaque_nodes;
    }
};

const VisitState = union(enum) { visiting, visited: SubtreeMetrics };
const NameKind = enum { identifier, builtin, binding, capture, parameter };
const ExprSliceRole = enum { argument, element };

const Validator = struct {
    allocator: Allocator,
    options: Options,
    diagnostic_out: ?*?Diagnostic,
    states: std.AutoHashMapUnmanaged(NodeKey, VisitState) = .empty,
    path: std.ArrayList(PathSegment) = .empty,
    totals: Report = .{},

    fn deinit(self: *Validator) void {
        self.states.deinit(self.allocator);
        self.path.deinit(self.allocator);
    }

    fn pushPath(self: *Validator, segment: PathSegment) Allocator.Error!void {
        if (self.diagnostic_out != null) try self.path.append(self.allocator, segment);
    }

    fn popPath(self: *Validator) void {
        if (self.diagnostic_out != null) _ = self.path.pop();
    }

    fn failCode(
        self: *Validator,
        err: errors.Error,
        code: Diagnostics.Code,
        detail: []const u8,
    ) CheckError {
        if (self.diagnostic_out) |slot| {
            slot.* = Diagnostic.init(self.allocator, code, self.path.items, detail) catch |alloc| {
                return alloc;
            };
        }
        return err;
    }

    fn fail(self: *Validator, err: errors.Error, detail: []const u8) CheckError {
        return self.failCode(err, Diagnostics.codeFromError(err), detail);
    }

    fn failAt(
        self: *Validator,
        segment: PathSegment,
        err: errors.Error,
        detail: []const u8,
    ) CheckError {
        self.pushPath(segment) catch |alloc| return alloc;
        defer self.popPath();
        return self.fail(err, detail);
    }

    fn enterDepth(self: *Validator, current_depth: usize) CheckError!void {
        if (current_depth > self.options.max_depth) {
            return self.fail(error.DepthLimitExceeded, "descriptor nesting exceeds max_depth");
        }
        self.totals.max_depth_seen = @max(self.totals.max_depth_seen, current_depth);
    }

    fn addEmittedNodes(self: *Validator, count: usize) CheckError!void {
        self.totals.estimated_emitted_nodes +|= count;
        if (self.totals.estimated_emitted_nodes > self.options.max_emitted_nodes) {
            return self.fail(
                error.NodeBudgetExceeded,
                "estimated emitted AST nodes exceed max_emitted_nodes",
            );
        }
    }

    fn beginNode(self: *Validator, cost: usize) CheckError!SubtreeMetrics {
        self.totals.unique_nodes += 1;
        try self.addEmittedNodes(cost);
        return .{ .emitted_nodes = cost };
    }

    fn beginVisit(self: *Validator, key: NodeKey, depth: usize) CheckError!?SubtreeMetrics {
        const gop = try self.states.getOrPut(self.allocator, key);
        if (gop.found_existing) {
            switch (gop.value_ptr.*) {
                .visiting => return self.fail(
                    error.CycleDetected,
                    "cycle detected in descriptor graph",
                ),
                .visited => |cached| {
                    try self.enterDepth(depth +| cached.max_depth);
                    try self.addEmittedNodes(cached.emitted_nodes);
                    self.totals.opaque_nodes_seen +|= cached.opaque_nodes;
                    return cached;
                },
            }
        }
        gop.value_ptr.* = .visiting;
        return null;
    }

    fn finishVisit(self: *Validator, key: NodeKey, metrics: SubtreeMetrics) void {
        self.states.getPtr(key).?.* = .{ .visited = metrics };
    }

    fn checkName(self: *Validator, kind: NameKind, spelling: []const u8) CheckError!void {
        if (!self.options.validate_token_spellings) return;
        const code: Diagnostics.Code = if (kind == .capture)
            .invalid_capture
        else
            .invalid_identifier;
        const result = if (kind == .builtin)
            Identifier.validateBuiltin(spelling)
        else
            Identifier.validate(spelling);
        result catch |err| return self.failCode(
            err,
            code,
            if (err == error.EmptyIdentifier)
                "identifier spelling must not be empty"
            else
                "invalid Zig identifier or builtin spelling",
        );
        const disallowed = switch (kind) {
            .binding => std.zig.isUnderscore(spelling) or std.zig.isPrimitive(spelling),
            .capture, .parameter => std.zig.isPrimitive(spelling),
            .identifier, .builtin => false,
        };
        if (disallowed) {
            return self.failCode(
                error.InvalidIdentifier,
                code,
                "name cannot be '_' or shadow a primitive identifier in this position",
            );
        }
    }

    fn checkNameAt(
        self: *Validator,
        segment: PathSegment,
        kind: NameKind,
        spelling: []const u8,
    ) CheckError!void {
        if (!self.options.validate_token_spellings) return;
        try self.pushPath(segment);
        defer self.popPath();
        try self.checkName(kind, spelling);
    }

    fn checkOptName(
        self: *Validator,
        slot_name: []const u8,
        kind: NameKind,
        name: ?[]const u8,
    ) CheckError!void {
        if (name) |spelling| try self.checkNameAt(.{ .slot = slot_name }, kind, spelling);
    }

    fn mergeChild(
        self: *Validator,
        metrics: *SubtreeMetrics,
        slot_name: []const u8,
        target: anytype,
        depth: usize,
    ) CheckError!void {
        if (@typeInfo(@TypeOf(target)) == .optional) {
            if (target) |inner| try self.mergeChild(metrics, slot_name, inner, depth);
            return;
        }
        try self.pushPath(.{ .slot = slot_name });
        defer self.popPath();
        metrics.merge(try self.visitValue(target, depth + 1), 1);
    }

    fn visitOpaque(self: *Validator, depth: usize, detail: []const u8) CheckError!SubtreeMetrics {
        if (self.options.opaque_policy == .reject) {
            return self.fail(error.OpaqueDescriptorUnchecked, detail);
        }
        try self.enterDepth(depth);
        var metrics = try self.beginNode(1);
        self.totals.opaque_nodes_seen += 1;
        metrics.opaque_nodes = 1;
        return metrics;
    }

    fn visitStructFields(
        self: *Validator,
        metrics: *SubtreeMetrics,
        comptime prefix: []const u8,
        comptime skip_label: bool,
        value: anytype,
        depth: usize,
    ) CheckError!void {
        inline for (@typeInfo(@TypeOf(value)).@"struct".field_names) |field_name| {
            if (comptime skip_label and std.mem.eql(u8, field_name, "label")) continue;
            const field_val = @field(value, field_name);
            const FieldType = @TypeOf(field_val);
            switch (@typeInfo(FieldType)) {
                .void, .bool, .int, .float, .@"enum" => {},
                .pointer => |info| switch (info.size) {
                    .one => try self.mergeChild(metrics, prefix ++ field_name, field_val, depth),
                    .slice => {
                        if (info.child == u8) {
                            @compileError("Validation unhandled string field: " ++ field_name);
                        }
                        const role: ExprSliceRole = if (comptime std.mem.eql(
                            u8,
                            field_name,
                            "arguments",
                        )) .argument else .element;
                        try self.mergeSlice(metrics, field_val, role, depth);
                    },
                    else => @compileError(
                        "Validation unsupported pointer: " ++ @typeName(FieldType),
                    ),
                },
                else => try self.mergeChild(metrics, prefix ++ field_name, field_val, depth),
            }
        }
    }

    fn mergeSlice(
        self: *Validator,
        metrics: *SubtreeMetrics,
        items: anytype,
        comptime expr_role: ExprSliceRole,
        depth: usize,
    ) CheckError!void {
        if (items.len == 0) return;
        const ElemType = @typeInfo(@TypeOf(items)).pointer.child;
        const child_depth = depth + 1;
        const key = NodeKey.fromSlice(items);
        if (try self.beginVisit(key, child_depth)) |cached| {
            metrics.merge(cached, 1);
            return;
        }

        var slice_metrics: SubtreeMetrics = .{};
        for (items, 0..) |*item, index| {
            switch (ElemType) {
                Expression, Block.Statement => {
                    const seg: PathSegment = if (ElemType == Block.Statement)
                        .{ .statement = index }
                    else if (expr_role == .argument)
                        .{ .argument = index }
                    else
                        .{ .element = index };
                    try self.pushPath(seg);
                    defer self.popPath();
                    slice_metrics.merge(try self.visitValue(item, child_depth), 0);
                },
                ControlFlow.ForInput, ControlFlow.SwitchCaseItem => {
                    const seg: PathSegment = if (ElemType == ControlFlow.ForInput)
                        .{ .for_input = index }
                    else
                        .{ .switch_item = index };
                    try self.pushPath(seg);
                    defer self.popPath();
                    switch (item.*) {
                        .expression => |*expr| slice_metrics.merge(
                            try self.visitValue(expr, child_depth),
                            0,
                        ),
                        .range => |range| {
                            try self.enterDepth(child_depth);
                            var range_metrics = try self.beginNode(1);
                            try self.visitStructFields(
                                &range_metrics,
                                "range.",
                                false,
                                range,
                                child_depth,
                            );
                            slice_metrics.merge(range_metrics, 0);
                        },
                    }
                },
                ControlFlow.SwitchProng => {
                    try self.pushPath(.{ .switch_prong = index });
                    defer self.popPath();
                    try self.enterDepth(child_depth);
                    var prong_metrics = try self.beginNode(1);
                    try self.mergeSlice(&prong_metrics, item.items, .element, child_depth);
                    if (item.capture) |cap| try self.checkOptName("capture", .capture, cap.name);
                    try self.mergeChild(&prong_metrics, "body", item.body, child_depth);
                    slice_metrics.merge(prong_metrics, 0);
                },
                Expression.InitializerField => {
                    try self.checkNameAt(.{ .field_index = index }, .identifier, item.name);
                    try self.pushPath(fieldSegment(item.name, index));
                    defer self.popPath();
                    slice_metrics.merge(try self.visitValue(&item.value, child_depth), 0);
                },
                StructDeclaration.Member => switch (item.*) {
                    .field => |field| slice_metrics.merge(
                        try self.visitField(field, index, child_depth),
                        0,
                    ),
                    inline .function, .declaration => |entry| {
                        try self.checkNameAt(.{ .member_index = index }, .binding, entry.name);
                        try self.pushPath(memberSegment(entry.name, index));
                        defer self.popPath();
                        slice_metrics.merge(try self.visitValue(entry.declaration, child_depth), 0);
                    },
                },
                else => @compileError(
                    "Validation unsupported slice element: " ++ @typeName(ElemType),
                ),
            }
        }
        self.finishVisit(key, slice_metrics);
        metrics.merge(slice_metrics, 1);
    }

    fn visitValue(self: *Validator, value: anytype, depth: usize) CheckError!SubtreeMetrics {
        const ValueType = @TypeOf(value);
        switch (@typeInfo(ValueType)) {
            .void, .bool, .int, .float, .@"enum" => return .{},
            .optional => return if (value) |inner| self.visitValue(inner, depth) else .{},
            .pointer => |info| {
                if (info.size != .one) {
                    @compileError("Validation.visitValue expects single pointer, found " ++
                        @typeName(ValueType));
                }
                const key = NodeKey.fromPtr(value);
                if (try self.beginVisit(key, depth)) |cached| return cached;
                const metrics = try self.visitValue(value.*, depth);
                self.finishVisit(key, metrics);
                return metrics;
            },
            else => {},
        }
        return switch (ValueType) {
            Expression => self.visitExpr(value, depth),
            Declaration => self.visitDeclaration(value, false, depth),
            Block, Block.Assignment, Block.Jump, Block.LabeledJump => struct_blk: {
                try self.enterDepth(depth);
                if (@hasField(ValueType, "label")) {
                    const label: ?[]const u8 = value.label;
                    const slot = if (ValueType == Block) "block.label" else "label";
                    try self.checkOptName(slot, .binding, label);
                }
                var metrics = try self.beginNode(1);
                const prefix = if (ValueType == Block.Assignment) "assignment." else "";
                try self.visitStructFields(
                    &metrics,
                    prefix,
                    @hasField(ValueType, "label"),
                    value,
                    depth,
                );
                break :struct_blk metrics;
            },
            Block.Statement => self.visitStatement(value, depth),
            ControlFlow.Body, ControlFlow.ContinueExpression => switch (value) {
                inline else => |payload| self.visitValue(payload, depth),
            },
            ControlFlow.IfExpression => if_expr_blk: {
                var metrics: SubtreeMetrics = .{};
                try self.mergeChild(&metrics, "if.condition", value.condition, depth);
                if (value.payload_capture) |cap| {
                    try self.checkOptName("if.payload_capture", .capture, cap.name);
                }
                try self.mergeChild(&metrics, "if.then", value.then_expression, depth);
                try self.checkOptName("if.else_capture", .capture, value.else_capture);
                try self.mergeChild(&metrics, "if.else", value.else_expression, depth);
                break :if_expr_blk metrics;
            },
            ControlFlow.If, ControlFlow.While => self.visitIfOrWhile(value, depth),
            ControlFlow.For => self.visitFor(value, depth),
            ControlFlow.Switch => self.visitSwitch(value, depth),
            EnumDeclaration => self.visitEnum(value, depth),
            UnionDeclaration => self.visitUnion(value, depth),
            StructDeclaration => self.visitStruct(value, depth),
            FunctionDeclaration => self.visitFunction(value, depth),
            else => @compileError(
                "Validation unsupported descriptor type: " ++ @typeName(ValueType),
            ),
        };
    }

    fn visitDeclaration(
        self: *Validator,
        decl: Declaration,
        allow_local_comptime: bool,
        depth: usize,
    ) CheckError!SubtreeMetrics {
        try self.enterDepth(depth);
        descriptor_check.comptimeDeclaration(decl, allow_local_comptime, .private) catch |err| {
            return self.failAt(
                .{ .slot = "is_comptime" },
                err,
                "comptime var is only allowed on private local variable declarations",
            );
        };
        var metrics = try self.beginNode(1);
        try self.visitStructFields(&metrics, "", false, decl, depth);
        return metrics;
    }

    fn visitEnum(self: *Validator, decl: EnumDeclaration, depth: usize) CheckError!SubtreeMetrics {
        try self.enterDepth(depth);
        if (decl.backing_type) |backing| {
            try self.checkNameAt(.{ .slot = "backing_type" }, .identifier, backing);
        }
        if (descriptor_check.enumBacking(
            decl.backing_type,
            decl.non_exhaustive,
            decl.fields,
        )) |issue| switch (issue) {
            .non_exhaustive => return self.failAt(
                .{ .slot = "non_exhaustive" },
                error.MissingBackingType,
                "non-exhaustive enum requires an explicit backing_type",
            ),
            .field => |index| return self.failAt(
                .{ .field_index = index },
                error.MissingBackingType,
                "explicit enum values or '_' require an explicit backing_type",
            ),
        };
        const cost: usize = @as(usize, 1) +
            @intFromBool(decl.backing_type != null) +
            @intFromBool(decl.non_exhaustive);
        var metrics = try self.beginNode(cost);
        for (decl.fields, 0..) |field, index| {
            if (field.type_expression != null) {
                return self.failAt(
                    .{ .field_index = index },
                    error.UnexpectedEnumFieldType,
                    "enum fields cannot specify a type_expression",
                );
            }
            metrics.merge(try self.visitField(field, index, depth + 1), 1);
        }
        return metrics;
    }

    fn visitUnion(
        self: *Validator,
        decl: UnionDeclaration,
        depth: usize,
    ) CheckError!SubtreeMetrics {
        try self.enterDepth(depth);
        if (descriptor_check.untaggedUnionField(decl.tag_type, decl.fields)) |index| {
            return self.failAt(
                fieldSegment(decl.fields[index].name, index),
                error.MissingFieldType,
                "untagged union field requires a type_expression",
            );
        }
        var metrics = try self.beginNode(1);
        switch (decl.tag_type) {
            .untagged, .inferred => {},
            inline .backing_type, .enum_type => |tag_expr, tag| try self.mergeChild(
                &metrics,
                "tag_type." ++ @tagName(tag),
                tag_expr,
                depth,
            ),
        }
        for (decl.fields, 0..) |field, index| {
            metrics.merge(try self.visitField(field, index, depth + 1), 1);
        }
        return metrics;
    }

    fn failFunctionHeader(
        self: *Validator,
        issue: descriptor_check.FunctionHeaderIssue,
    ) CheckError {
        const detail = switch (issue) {
            .modifier => "function type cannot specify a function modifier",
            .alignment => "function type cannot specify an alignment",
            .calling_convention => "inline function cannot specify an explicit calling_convention",
            .inferred_error_set => "function prototype cannot have an inferred error set",
            .body => "extern function declaration cannot specify a body",
        };
        return self.failAt(.{ .slot = @tagName(issue) }, issue.toError(), detail);
    }

    fn visitStruct(
        self: *Validator,
        record: StructDeclaration,
        depth: usize,
    ) CheckError!SubtreeMetrics {
        try self.enterDepth(depth);
        descriptor_check.structBacking(record.layout, record.backing_type != null) catch |err| {
            return self.failAt(
                .{ .slot = "backing_type" },
                err,
                "only packed structs may specify a backing_type",
            );
        };
        if (descriptor_check.structMembers(record.members)) |issue| switch (issue) {
            .missing_field_type => |index| return self.failAt(
                fieldSegment(record.members[index].field.name, index),
                error.MissingFieldType,
                "struct field requires a type_expression",
            ),
            .non_contiguous_field => |index| return self.failAt(
                .{ .member_index = index },
                error.NonContiguousFields,
                "struct fields must form one contiguous group",
            ),
            .comptime_declaration => |index| {
                const entry = record.members[index].declaration;
                try self.pushPath(memberSegment(entry.name, index));
                defer self.popPath();
                return self.failAt(
                    .{ .slot = "is_comptime" },
                    error.InvalidComptimeDeclaration,
                    "comptime var is only allowed on private local variable declarations",
                );
            },
            .function_header => |info| {
                const entry = record.members[info.member_index].function;
                try self.pushPath(memberSegment(entry.name, info.member_index));
                defer self.popPath();
                return self.failFunctionHeader(info.issue);
            },
            .function_parameter => |info| {
                const entry = record.members[info.member_index].function;
                try self.pushPath(memberSegment(entry.name, info.member_index));
                defer self.popPath();
                return self.failAt(
                    .{ .parameter = info.parameter_index },
                    info.err,
                    functionErrorDetail(info.err),
                );
            },
        };
        var metrics = try self.beginNode(1);
        try self.mergeChild(&metrics, "backing_type", record.backing_type, depth);
        try self.mergeSlice(&metrics, record.members, .element, depth);
        return metrics;
    }

    fn visitField(
        self: *Validator,
        field: Field,
        index: usize,
        depth: usize,
    ) CheckError!SubtreeMetrics {
        try self.enterDepth(depth);
        try self.checkNameAt(.{ .field_index = index }, .identifier, field.name);
        var metrics = try self.beginNode(1);
        try self.pushPath(fieldSegment(field.name, index));
        defer self.popPath();
        try self.mergeChild(&metrics, "type_expression", field.type_expression, depth);
        try self.mergeChild(&metrics, "value", field.value, depth);
        return metrics;
    }

    fn visitFunction(
        self: *Validator,
        function: FunctionDeclaration,
        depth: usize,
    ) CheckError!SubtreeMetrics {
        try self.enterDepth(depth);
        if (descriptor_check.functionHeaderIssue(&function, true)) |issue| {
            return self.failFunctionHeader(issue);
        }
        if (self.options.validate_token_spellings) {
            descriptor_check.externLibrary(function.modifier, true) catch |err| return self.failAt(
                .{ .slot = "modifier.extern" },
                err,
                "invalid, empty, or NUL-containing extern library string literal",
            );
        }
        for (function.parameters, 0..) |param, index| {
            descriptor_check.parameter(param, true) catch |err| return self.failAt(
                .{ .parameter = index },
                err,
                functionErrorDetail(err),
            );
        }
        var metrics = try self.beginNode(if (function.modifier == .@"extern") 1 else 2);
        for (function.parameters, 0..) |param, index| {
            try self.pushPath(.{ .parameter = index });
            defer self.popPath();
            try self.checkName(.parameter, param.name.?);
            try self.mergeChild(&metrics, "type_expression", param.type_expression, depth);
        }
        try self.mergeChild(&metrics, "alignment", function.alignment, depth);
        try self.mergeChild(&metrics, "calling_convention", function.calling_convention, depth);
        try self.mergeChild(&metrics, "return_type", function.return_type, depth);
        if (function.modifier != .@"extern") {
            try self.mergeChild(&metrics, "body", function.body, depth);
        }
        return metrics;
    }

    fn visitStatement(
        self: *Validator,
        statement: Block.Statement,
        depth: usize,
    ) CheckError!SubtreeMetrics {
        try self.enterDepth(depth);
        return switch (statement) {
            .declaration => |binding| {
                try self.checkNameAt(.{ .slot = "declaration.name" }, .binding, binding.name);
                return self.visitDeclaration(binding.declaration, true, depth);
            },
            inline .@"comptime", .@"defer", .@"errdefer" => |body, tag| {
                try self.checkBranch(body, false, @tagName(tag));
                var metrics = try self.beginNode(1);
                try self.mergeChild(&metrics, @tagName(tag), body, depth);
                return metrics;
            },
            .@"continue" => self.beginNode(1),
            inline .return_value, .@"break" => |maybe_val, tag| jump_blk: {
                var metrics = try self.beginNode(1);
                const slot = if (tag == .return_value) "return" else "break";
                try self.mergeChild(&metrics, slot, maybe_val, depth);
                break :jump_blk metrics;
            },
            inline else => |payload| self.visitValue(payload, depth),
        };
    }

    fn checkBranch(
        self: *Validator,
        body: ControlFlow.Body,
        allow_control_flow: bool,
        slot_name: []const u8,
    ) CheckError!void {
        descriptor_check.branchStatement(body, allow_control_flow) catch |err| return self.failAt(
            .{ .slot = slot_name },
            err,
            "invalid statement kind in control-flow branch",
        );
    }

    fn validateControlBranches(
        self: *Validator,
        comptime prefix: []const u8,
        comptime body_slot: []const u8,
        body: ControlFlow.Body,
        else_body: ?ControlFlow.Body,
        else_capture: ?[]const u8,
    ) CheckError!void {
        if (else_capture != null and else_body == null) {
            return self.failAt(
                .{ .slot = prefix ++ ".else_capture" },
                error.UnexpectedElseCapture,
                "else_capture requires a non-null else_body",
            );
        }
        try self.checkBranch(body, false, prefix ++ "." ++ body_slot);
        if (else_body) |fallback| try self.checkBranch(fallback, true, prefix ++ ".else_body");
    }

    fn visitIfOrWhile(self: *Validator, stmt: anytype, depth: usize) CheckError!SubtreeMetrics {
        const is_while = @TypeOf(stmt) == ControlFlow.While;
        const prefix = if (is_while) "while" else "if";
        const body_slot = if (is_while) "body" else "then_body";
        const primary_body = if (is_while) stmt.body else stmt.then_body;

        try self.validateControlBranches(
            prefix,
            body_slot,
            primary_body,
            stmt.else_body,
            stmt.else_capture,
        );
        if (is_while) try self.checkOptName("while.label", .binding, stmt.label);
        var metrics = try self.beginNode(1);
        try self.mergeChild(&metrics, prefix ++ ".condition", stmt.condition, depth);
        if (stmt.payload_capture) |cap| {
            try self.checkOptName(prefix ++ ".payload_capture", .capture, cap.name);
        }
        if (is_while) {
            try self.mergeChild(&metrics, "while.continue", stmt.continue_expression, depth);
        }
        try self.mergeChild(&metrics, prefix ++ "." ++ body_slot, primary_body, depth);
        try self.checkOptName(prefix ++ ".else_capture", .capture, stmt.else_capture);
        try self.mergeChild(&metrics, prefix ++ ".else_body", stmt.else_body, depth);
        return metrics;
    }

    fn visitFor(self: *Validator, stmt: ControlFlow.For, depth: usize) CheckError!SubtreeMetrics {
        descriptor_check.forHeader(stmt.inputs.len, stmt.captures.len) catch |err| {
            const slot = if (err == error.CaptureCountMismatch) "for.captures" else "for.inputs";
            return self.failAt(.{ .slot = slot }, err, forHeaderDetail(err));
        };
        try self.validateControlBranches("for", "body", stmt.body, stmt.else_body, null);
        try self.checkOptName("for.label", .binding, stmt.label);

        var metrics = try self.beginNode(1);
        try self.mergeSlice(&metrics, stmt.inputs, .element, depth);
        for (stmt.captures, 0..) |capture, index| {
            try self.checkNameAt(.{ .for_capture = index }, .capture, capture.name);
        }
        try self.mergeChild(&metrics, "for.body", stmt.body, depth);
        try self.mergeChild(&metrics, "for.else_body", stmt.else_body, depth);
        return metrics;
    }

    fn visitSwitch(
        self: *Validator,
        stmt: ControlFlow.Switch,
        depth: usize,
    ) CheckError!SubtreeMetrics {
        try self.enterDepth(depth);
        try self.checkOptName("switch.label", .binding, stmt.label);
        for (stmt.prongs, 0..) |prong, index| {
            descriptor_check.switchProng(prong) catch |err| return self.failAt(
                .{ .switch_prong = index },
                err,
                if (err == error.InvalidSwitchProng)
                    "switch prong must set either is_else or non-empty items"
                else
                    "invalid statement kind in switch prong body",
            );
        }
        var metrics = try self.beginNode(1);
        try self.mergeChild(&metrics, "switch.condition", stmt.condition, depth);
        try self.mergeSlice(&metrics, stmt.prongs, .element, depth);
        return metrics;
    }

    fn visitExpr(self: *Validator, expr: Expression, depth: usize) CheckError!SubtreeMetrics {
        if (expr == .type_description) {
            return self.visitOpaque(
                depth,
                "opaque Expression.fromType descriptor cannot be validated under reject policy",
            );
        }
        try self.enterDepth(depth);
        var metrics = try self.beginNode(1);

        switch (expr) {
            .type_description => unreachable,
            inline .integer_literal, .string_literal, .char_literal => |spelling, tag| {
                if (self.options.validate_token_spellings) {
                    const check = switch (tag) {
                        .integer_literal => Literal.validateIntegerLiteral(spelling),
                        .string_literal => Literal.validateStringLiteral(spelling),
                        .char_literal => Literal.validateCharLiteral(spelling),
                        else => comptime unreachable,
                    };
                    check catch |err| return self.fail(err, "invalid Zig literal spelling");
                }
            },
            .identifier, .enum_literal => |spelling| try self.checkName(.identifier, spelling),
            .error_set_type => |names| for (names, 0..) |err_name, index| {
                try self.checkNameAt(.{ .error_name = index }, .identifier, err_name);
            },
            .pointer_type => |desc| {
                if (desc.kind == .c and desc.is_allowzero) {
                    return self.failAt(
                        .{ .slot = "pointer_type.is_allowzero" },
                        error.UnsupportedPointerQualifier,
                        "C pointers ([*c]T) already allow address zero and reject allowzero",
                    );
                }
                const sentinel = switch (desc.kind) {
                    .many => |item| item,
                    .single, .c => null,
                };
                try self.mergeChild(&metrics, "pointer_type.sentinel", sentinel, depth);
                try self.mergeChild(&metrics, "pointer_type.alignment", desc.alignment, depth);
                try self.mergeChild(&metrics, "pointer_type.child_type", desc.child_type, depth);
            },
            .field_access => |access| {
                try self.mergeChild(&metrics, "field_access.base", access.base, depth);
                try self.checkNameAt(.{ .slot = "field_access.name" }, .identifier, access.name);
            },
            .builtin_call => |invocation| {
                try self.checkNameAt(.{ .slot = "builtin_call.name" }, .builtin, invocation.name);
                try self.mergeSlice(&metrics, invocation.arguments, .argument, depth);
            },
            .@"catch" => |catch_expr| {
                try self.mergeChild(&metrics, "catch.left", catch_expr.left, depth);
                try self.checkOptName("catch.capture", .capture, catch_expr.capture);
                try self.mergeChild(&metrics, "catch.right", catch_expr.right, depth);
            },
            .@"if" => |cond_ptr| metrics.merge(try self.visitValue(cond_ptr, depth), 0),
            inline else => |payload, tag| {
                const payload_info = @typeInfo(@TypeOf(payload));
                if (payload_info == .pointer or payload_info == .optional) {
                    try self.mergeChild(&metrics, @tagName(tag), payload, depth);
                } else {
                    try self.visitStructFields(
                        &metrics,
                        @tagName(tag) ++ ".",
                        false,
                        payload,
                        depth,
                    );
                }
            },
        }
        return metrics;
    }
};

fn functionErrorDetail(err: errors.FunctionError) []const u8 {
    return switch (err) {
        error.MissingParameterName => "named function parameter requires a non-null name",
        error.MissingParameterType => "function parameter requires type_expression or is_anytype",
        error.ConflictingParameterType => "anytype parameter cannot also set type_expression",
        error.ConflictingParameterModifier,
        => "function parameter cannot combine comptime and noalias",
        error.InvalidFunctionModifier => "incompatible function modifier or prototype clause",
        error.UnexpectedFunctionBody => "extern function declaration cannot specify a body",
        error.ParameterCountMismatch => "emitted parameter count does not match reserved count",
    };
}

fn forHeaderDetail(err: (errors.ControlFlowError || errors.IndexError)) []const u8 {
    return switch (err) {
        error.EmptyForInputs => "for loop requires at least one input",
        error.CaptureCountMismatch => "for loop capture count must match input count",
        error.IndexOverflow => "for loop input count exceeds u31 AST limit",
        else => "invalid for loop header",
    };
}

fn fieldSegment(name: []const u8, index: usize) PathSegment {
    return if (name.len != 0) .{ .field = name } else .{ .field_index = index };
}

fn memberSegment(name: []const u8, index: usize) PathSegment {
    return if (name.len != 0) .{ .member = name } else .{ .member_index = index };
}
