//! Preflight descriptor-graph validation and post-emission AST invariant checks.
//!
//! `Validation` provides two independent safety layers:
//!
//! 1. **Preflight descriptor validation** (`validate`, with optional
//!    `Options.declaration_name` for named root declarations): walks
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
const AstContext = @import("AstContext.zig");
const Block = @import("Block.zig");
const Container = @import("Container.zig");
const ControlFlow = @import("ControlFlow.zig");
const Declaration = @import("Declaration.zig");
const Diagnostics = @import("Diagnostics.zig");
const Expression = @import("Expression.zig").Expression;
const Field = @import("Field.zig");
const FunctionDeclaration = @import("FunctionDeclaration.zig");
const Literal = @import("Literal.zig");
const token_check = @import("token_check.zig");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const Diagnostic = Diagnostics.Diagnostic;
const NameRole = descriptor_check.NameRole;
const NodeKey = descriptor_check.NodeKey;
const Segment = descriptor_check.Segment;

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
    /// Optional root declaration name; when non-null, validates the name as a
    /// binding identifier, prefixes diagnostic paths with `declaration("<name>")`,
    /// and treats non-declaration roots as opaque custom emitters.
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

/// Validate a descriptor graph starting at `target`.
///
/// Accepts `Expression`, `Block`, `Declaration`, `Container`,
/// `FunctionDeclaration` (by value or
/// single-item pointer; prefer passing `&target` to preserve root pointer
/// identity on direct self-cycles), or custom root emitters (governed by
/// `options.opaque_policy`). When `options.declaration_name` is non-null,
/// validates the name as a binding identifier and prefixes diagnostic paths
/// with `declaration("<name>")`.
///
/// Resets `diagnostic_out.*` to `null` when provided and populates an owned
/// `Diagnostic` on any non-allocation error.
pub fn validate(
    allocator: Allocator,
    target: anytype,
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
        try validator.checkName(&.{}, .binding, name);
    }
    defer if (options.declaration_name != null) validator.popPath();

    const raw_ptr = &target;
    const target_ptr = switch (@typeInfo(@TypeOf(raw_ptr.*))) {
        .pointer => |info| if (info.size == .one) raw_ptr.* else raw_ptr,
        else => raw_ptr,
    };
    _ = switch (@typeInfo(@TypeOf(target_ptr)).pointer.child) {
        Declaration,
        Declaration.Test,
        Container,
        FunctionDeclaration,
        => try validator.visitValue(target_ptr, 0),
        Expression, Block => if (options.declaration_name != null)
            try validator.visitOpaque(0)
        else
            try validator.visitValue(target_ptr, 0),
        else => try validator.visitOpaque(0),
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
    /// Verify structural AST buffer invariants on an unfinalized `AstContext`.
    ///
    /// See `Validation.validateAstInvariants` for the complete list of checked invariants.
    pub fn validate(context: *const AstContext) errors.ContextError!void {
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

    const DataField = std.meta.FieldEnum(Ast.Node.Data);

    const ExtraKind = enum {
        none,
        SubRange,
        GlobalVarDecl,
        LocalVarDecl,
        FnProtoOne,
        FnProto,
        PtrType,
        PtrTypeBitRange,
        ArrayTypeSentinel,
        Slice,
        SliceSentinel,
        If,
        WhileCont,
        While,
        ContainerField,
        Asm,
    };

    const NodeLayout = struct {
        kind: union(enum) { invalid, none, assign_destructure, data: DataField },
        extra: ExtraKind = .none,
    };

    fn layoutOf(field: DataField) NodeLayout {
        return .{ .kind = .{ .data = field } };
    }

    fn extraLayout(field: DataField, extra: ExtraKind) NodeLayout {
        return .{ .kind = .{ .data = field }, .extra = extra };
    }

    const node_layouts: std.EnumArray(Ast.Node.Tag, NodeLayout) = buildNodeLayouts();

    fn baseNodeLayout(tag: Ast.Node.Tag) ?NodeLayout {
        return switch (tag) {
            .root => .{ .kind = .invalid },
            .identifier, .number_literal, .string_literal, .char_literal => .{ .kind = .none },
            .enum_literal,
            .anyframe_literal,
            .unreachable_literal,
            .error_value,
            => .{ .kind = .none },
            .optional_type, .deref, .@"errdefer", .@"defer" => layoutOf(.node),
            .@"suspend", .@"resume", .@"comptime", .@"nosuspend" => layoutOf(.node),
            .@"return" => layoutOf(.opt_node),
            .assign, .fn_decl, .array_type, .array_init_one => layoutOf(.node_and_node),
            .error_union, .@"catch", .array_access, .if_simple => layoutOf(.node_and_node),
            .while_simple, .for_simple, .slice_open, .switch_range => layoutOf(.node_and_node),
            .container_field_align => layoutOf(.node_and_node),
            .simple_var_decl, .fn_proto_simple, .block_two => layoutOf(.opt_node_and_opt_node),
            .builtin_call_two, .struct_init_dot_two => layoutOf(.opt_node_and_opt_node),
            .array_init_dot_two, .container_decl_two => layoutOf(.opt_node_and_opt_node),
            .tagged_union_two => layoutOf(.opt_node_and_opt_node),
            .aligned_var_decl, .container_field_init, .call_one => layoutOf(.node_and_opt_node),
            .struct_init_one, .for_range => layoutOf(.node_and_opt_node),
            .ptr_type_aligned,
            .ptr_type_sentinel,
            .switch_case_one,
            => layoutOf(.opt_node_and_node),
            .grouped_expression, .field_access, .unwrap_optional => layoutOf(.node_and_token),
            .asm_simple, .asm_input => layoutOf(.node_and_token),
            .asm_output => layoutOf(.opt_node_and_token),
            .anyframe_type => layoutOf(.token_and_node),
            .test_decl => layoutOf(.opt_token_and_node),
            .error_set_decl, .multiline_string_literal => layoutOf(.token_and_token),
            .@"break", .@"continue" => layoutOf(.opt_token_and_opt_node),
            .block, .builtin_call, .struct_init_dot => layoutOf(.extra_range),
            .array_init_dot, .container_decl, .tagged_union => layoutOf(.extra_range),
            .fn_proto_multi => extraLayout(.extra_and_opt_node, .SubRange),
            .global_var_decl => extraLayout(.extra_and_opt_node, .GlobalVarDecl),
            .local_var_decl => extraLayout(.extra_and_opt_node, .LocalVarDecl),
            .fn_proto_one => extraLayout(.extra_and_opt_node, .FnProtoOne),
            .fn_proto => extraLayout(.extra_and_opt_node, .FnProto),
            .ptr_type => extraLayout(.extra_and_node, .PtrType),
            .ptr_type_bit_range => extraLayout(.extra_and_node, .PtrTypeBitRange),
            .switch_case => extraLayout(.extra_and_node, .SubRange),
            .assign_destructure => .{ .kind = .assign_destructure },
            .call, .struct_init, .array_init => extraLayout(.node_and_extra, .SubRange),
            .container_decl_arg, .@"switch" => extraLayout(.node_and_extra, .SubRange),
            .tagged_union_enum_tag => extraLayout(.node_and_extra, .SubRange),
            .array_type_sentinel => extraLayout(.node_and_extra, .ArrayTypeSentinel),
            .slice => extraLayout(.node_and_extra, .Slice),
            .slice_sentinel => extraLayout(.node_and_extra, .SliceSentinel),
            .@"if" => extraLayout(.node_and_extra, .If),
            .while_cont => extraLayout(.node_and_extra, .WhileCont),
            .@"while" => extraLayout(.node_and_extra, .While),
            .container_field => extraLayout(.node_and_extra, .ContainerField),
            .@"asm" => extraLayout(.node_and_extra, .Asm),
            .@"for" => layoutOf(.@"for"),
            else => null,
        };
    }

    fn buildNodeLayouts() std.EnumArray(Ast.Node.Tag, NodeLayout) {
        @setEvalBranchQuota(4_000);
        var table = std.EnumArray(Ast.Node.Tag, ?NodeLayout).initFill(null);
        for (@typeInfo(Expression.BinaryOperator).@"enum".field_names) |name|
            table.set(@field(Ast.Node.Tag, name), layoutOf(.node_and_node));
        for (@typeInfo(Block.CompoundAssignOperator).@"enum".field_names) |name|
            table.set(@field(Ast.Node.Tag, "assign_" ++ name), layoutOf(.node_and_node));
        for (@typeInfo(Expression.UnaryOperator).@"enum".field_names) |name|
            table.set(@field(Ast.Node.Tag, name), layoutOf(.node));
        for (std.meta.tags(Ast.Node.Tag)) |tag|
            if (baseNodeLayout(tag)) |layout| table.set(tag, layout);
        var resolved: std.EnumArray(Ast.Node.Tag, NodeLayout) = undefined;
        for (std.meta.tags(Ast.Node.Tag)) |tag| {
            if (table.get(tag)) |layout| {
                resolved.set(tag, layout);
                continue;
            }
            const name = @tagName(tag);
            const base_name: []const u8 = derived_blk: {
                if (std.mem.startsWith(u8, name, "switch_case_inline"))
                    break :derived_blk "switch_case" ++ name["switch_case_inline".len..];
                for ([_][]const u8{ "_comma", "_trailing", "_semicolon" }) |suffix| {
                    if (std.mem.endsWith(u8, name, suffix))
                        break :derived_blk name[0 .. name.len - suffix.len];
                }
                @compileError("missing Ast.Node.Tag layout: " ++ name);
            };
            resolved.set(tag, table.get(@field(Ast.Node.Tag, base_name)) orelse
                @compileError("missing base layout: " ++ name));
        }
        return resolved;
    }

    const AstBounds = struct {
        node_count: usize,
        token_count: usize,
        extra: []const u32,

        fn nodeWord(self: AstBounds, word: u32) errors.ContextError!void {
            if (word == 0 or word >= self.node_count) return error.InvalidAstInvariant;
        }

        fn token(self: AstBounds, index: Ast.TokenIndex) errors.ContextError!void {
            if (index >= self.token_count) return error.InvalidAstInvariant;
        }

        fn extraSlice(
            self: AstBounds,
            extra_index: Ast.ExtraIndex,
            count: usize,
        ) errors.ContextError![]const u32 {
            const start: usize = @backingInt(extra_index);
            if (start > self.extra.len or count > self.extra.len - start)
                return error.InvalidAstInvariant;
            return self.extra[start .. start + count];
        }

        fn subRange(self: AstBounds, range: Ast.Node.SubRange) errors.ContextError!void {
            const start: usize = @backingInt(range.start);
            const end: usize = @backingInt(range.end);
            if (start > end or end > self.extra.len) return error.InvalidAstInvariant;
            for (self.extra[start..end]) |word| try self.nodeWord(word);
        }

        fn validateField(self: AstBounds, value: anytype) errors.ContextError!void {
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

        fn validateExtra(
            self: AstBounds,
            extra_index: Ast.ExtraIndex,
            kind: ExtraKind,
        ) errors.ContextError!void {
            switch (kind) {
                .none => unreachable,
                inline else => |active| {
                    const Extra = @field(Ast.Node, @tagName(active));
                    const field_types = @typeInfo(Extra).@"struct".field_types;
                    const words = try self.extraSlice(extra_index, field_types.len);
                    comptime var offset: usize = 0;
                    inline while (offset < field_types.len) {
                        const FieldType = field_types[offset];
                        if (FieldType == Ast.ExtraIndex) {
                            comptime std.debug.assert(offset + 1 < field_types.len and
                                field_types[offset + 1] == Ast.ExtraIndex);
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

        fn validateNodeData(
            self: AstBounds,
            tag: Ast.Node.Tag,
            data: Ast.Node.Data,
        ) errors.ContextError!void {
            const layout = node_layouts.get(tag);
            switch (layout.kind) {
                .invalid => return error.InvalidAstInvariant,
                .none => {},
                .assign_destructure => {
                    const extra_index, const value_expr = data.extra_and_node;
                    const count_word = (try self.extraSlice(extra_index, 1))[0];
                    if (count_word == 0) return error.InvalidAstInvariant;
                    const start: Ast.ExtraIndex = @fromBackingInt(@backingInt(extra_index) + 1);
                    for (try self.extraSlice(start, count_word)) |word| try self.nodeWord(word);
                    try self.validateField(value_expr);
                },
                .data => |field| switch (field) {
                    .token_and_token => {
                        try self.validateField(data.token_and_token);
                        if (data.token_and_token[0] > data.token_and_token[1])
                            return error.InvalidAstInvariant;
                    },
                    inline .extra_and_opt_node, .extra_and_node => |active| {
                        const extra_index, const node = @field(data, @tagName(active));
                        try self.validateExtra(extra_index, layout.extra);
                        try self.validateField(node);
                    },
                    .node_and_extra => {
                        try self.validateField(data.node_and_extra[0]);
                        try self.validateExtra(data.node_and_extra[1], layout.extra);
                    },
                    .@"for" => {
                        const extra_index, const for_info = data.@"for";
                        if (for_info.inputs == 0) return error.InvalidAstInvariant;
                        const count = @as(usize, for_info.inputs) + 1 +
                            @intFromBool(for_info.has_else);
                        for (try self.extraSlice(extra_index, count)) |word|
                            try self.nodeWord(word);
                    },
                    inline else => |active| try self.validateField(@field(data, @tagName(active))),
                },
            }
        }
    };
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
const ExprSliceRole = enum { argument, element };

fn slotName(
    comptime ParentType: type,
    comptime prefix: []const u8,
    comptime field: []const u8,
) []const u8 {
    if (ParentType == Block and std.mem.eql(u8, field, "label")) return "block.label";
    if (ParentType == ControlFlow.IfExpression) {
        if (std.mem.eql(u8, field, "then_expression")) return "if.then";
        if (std.mem.eql(u8, field, "else_expression")) return "if.else";
    }
    if (ParentType == ControlFlow.While and std.mem.eql(u8, field, "continue_expression"))
        return "while.continue";
    if (ParentType == @FieldType(Expression, "pointer_type") and std.mem.eql(u8, field, "kind"))
        return "pointer_type.sentinel";
    return prefix ++ field;
}

fn formatSegmentsAlloc(allocator: Allocator, segments: []const Segment) Allocator.Error![]u8 {
    if (segments.len == 0) return allocator.dupe(u8, "<root>");
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    for (segments, 0..) |segment, index| {
        if (index != 0) out.writer.writeAll(" -> ") catch return error.OutOfMemory;
        segment.format(&out.writer) catch return error.OutOfMemory;
    }
    return out.toOwnedSlice();
}

const Validator = struct {
    pub const Error = CheckError;

    allocator: Allocator,
    options: Options,
    diagnostic_out: ?*?Diagnostic,
    states: std.AutoHashMapUnmanaged(NodeKey, VisitState) = .empty,
    path: std.ArrayList(Segment) = .empty,
    totals: Report = .{},

    fn deinit(self: *Validator) void {
        self.states.deinit(self.allocator);
        self.path.deinit(self.allocator);
    }

    fn pushPath(self: *Validator, segment: Segment) Allocator.Error!void {
        if (self.diagnostic_out != null) try self.path.append(self.allocator, segment);
    }

    fn popPath(self: *Validator) void {
        if (self.diagnostic_out != null) _ = self.path.pop();
    }

    fn failWithCode(
        self: *Validator,
        segments: []const Segment,
        err: errors.Error,
        opt_code: ?Diagnostics.Code,
    ) CheckError {
        const slot = self.diagnostic_out orelse return err;
        const base_len = self.path.items.len;
        self.path.appendSlice(self.allocator, segments) catch |alloc| return alloc;
        defer self.path.shrinkRetainingCapacity(base_len);
        const path = formatSegmentsAlloc(self.allocator, self.path.items) catch |alloc|
            return alloc;
        const code = opt_code orelse Diagnostics.codeFromError(err);
        const detail = Diagnostics.errorDetail(err);
        slot.* = Diagnostic.initOwned(self.allocator, code, path, detail) catch |alloc| {
            self.allocator.free(path);
            return alloc;
        };
        return err;
    }

    pub fn fail(self: *Validator, segments: []const Segment, err: errors.Error) CheckError {
        return self.failWithCode(segments, err, null);
    }

    fn enterDepth(self: *Validator, depth: usize) CheckError!void {
        if (depth > self.options.max_depth) return self.fail(&.{}, error.DepthLimitExceeded);
        self.totals.max_depth_seen = @max(self.totals.max_depth_seen, depth);
    }

    fn addEmittedNodes(self: *Validator, count: usize) CheckError!void {
        self.totals.estimated_emitted_nodes +|= count;
        if (self.totals.estimated_emitted_nodes > self.options.max_emitted_nodes)
            return self.fail(&.{}, error.NodeBudgetExceeded);
    }

    fn beginNode(self: *Validator, cost: usize) CheckError!SubtreeMetrics {
        self.totals.unique_nodes += 1;
        try self.addEmittedNodes(cost);
        return .{ .emitted_nodes = cost };
    }

    fn beginVisit(self: *Validator, key: NodeKey, depth: usize) CheckError!?SubtreeMetrics {
        const gop = try self.states.getOrPut(self.allocator, key);
        if (gop.found_existing) switch (gop.value_ptr.*) {
            .visiting => return self.fail(&.{}, error.CycleDetected),
            .visited => |cached| {
                try self.enterDepth(depth +| cached.max_depth);
                try self.addEmittedNodes(cached.emitted_nodes);
                self.totals.opaque_nodes_seen +|= cached.opaque_nodes;
                return cached;
            },
        };
        gop.value_ptr.* = .visiting;
        return null;
    }

    fn finishVisit(self: *Validator, key: NodeKey, metrics: SubtreeMetrics) void {
        self.states.getPtr(key).?.* = .{ .visited = metrics };
    }

    fn checkName(
        self: *Validator,
        segments: []const Segment,
        role: NameRole,
        maybe_spelling: ?[]const u8,
    ) CheckError!void {
        const spelling = maybe_spelling orelse return;
        if (!self.options.validate_token_spellings) return;
        descriptor_check.validateNameRole(role, spelling) catch |err| {
            const code: Diagnostics.Code =
                if (role == .capture) .invalid_capture else .invalid_identifier;
            return self.failWithCode(segments, err, code);
        };
    }

    fn checkDocComment(self: *Validator, text: ?[]const u8) CheckError!void {
        if (!self.options.validate_token_spellings) return;
        descriptor_check.docComment(text) catch |err| {
            return self.fail(&.{.{ .slot = "doc_comment" }}, err);
        };
    }

    fn mergeChild(
        self: *Validator,
        metrics: *SubtreeMetrics,
        slot_name: []const u8,
        target: anytype,
        depth: usize,
    ) CheckError!void {
        const TargetType = @TypeOf(target);
        switch (@typeInfo(TargetType)) {
            .void => return,
            .optional => {
                if (target) |inner| try self.mergeChild(metrics, slot_name, inner, depth);
                return;
            },
            else => {},
        }
        if (TargetType == @FieldType(@FieldType(Expression, "pointer_type"), "kind")) {
            return switch (target) {
                inline else => |payload| self.mergeChild(metrics, slot_name, payload, depth),
            };
        }
        try self.pushPath(.{ .slot = slot_name });
        defer self.popPath();
        metrics.merge(try self.visitValue(target, depth + 1), 1);
    }

    fn visitOpaque(self: *Validator, depth: usize) CheckError!SubtreeMetrics {
        if (self.options.opaque_policy == .reject)
            return self.fail(&.{}, error.OpaqueDescriptorUnchecked);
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
        const ParentType = @TypeOf(value);
        inline for (@typeInfo(ParentType).@"struct".field_names) |field_name| {
            if (comptime skip_label and std.mem.eql(u8, field_name, "label")) continue;
            const field_val = @field(value, field_name);
            const FieldType = @TypeOf(field_val);
            const slot = comptime slotName(ParentType, prefix, field_name);
            if (comptime std.mem.eql(u8, field_name, "doc_comment")) {
                try self.checkDocComment(field_val);
            } else if (FieldType == Declaration.Modifier) {
                // Validated in visitDeclaration.
            } else if (FieldType == []const u8 or FieldType == ?[]const u8) {
                const role = comptime descriptor_check.stringFieldRole(ParentType, field_name);
                try self.checkName(&.{.{ .slot = slot }}, role, field_val);
            } else if (FieldType == ControlFlow.Capture or FieldType == ?ControlFlow.Capture) {
                const cap: ?ControlFlow.Capture = field_val;
                const cap_name = if (cap) |item| item.name else null;
                try self.checkName(&.{.{ .slot = slot }}, .capture, cap_name);
            } else if (FieldType == ?ControlFlow.ElseBranch) {
                if (field_val) |branch| {
                    const cap_seg: Segment = .{ .slot = prefix ++ "else_capture" };
                    try self.checkName(&.{cap_seg}, .capture, branch.capture);
                    try self.mergeChild(metrics, prefix ++ "else_body", branch.body, depth);
                }
            } else if (comptime isSlice(FieldType)) {
                const role: ExprSliceRole =
                    if (comptime std.mem.eql(u8, field_name, "arguments")) .argument else .element;
                try self.mergeSlice(metrics, field_val, role, depth);
            } else switch (@typeInfo(FieldType)) {
                .void, .bool, .int, .float, .@"enum" => {},
                else => try self.mergeChild(metrics, slot, field_val, depth),
            }
        }
    }

    fn isSlice(comptime TargetType: type) bool {
        return switch (@typeInfo(TargetType)) {
            .pointer => |info| info.size == .slice,
            .optional => |opt| isSlice(opt.child),
            else => false,
        };
    }

    fn visitNodeStruct(
        self: *Validator,
        comptime prefix: []const u8,
        comptime skip_label: bool,
        value: anytype,
        depth: usize,
    ) CheckError!SubtreeMetrics {
        var metrics = try self.beginNode(1);
        try self.visitStructFields(&metrics, prefix, skip_label, value, depth);
        return metrics;
    }

    fn mergeSlice(
        self: *Validator,
        metrics: *SubtreeMetrics,
        items: anytype,
        comptime expr_role: ExprSliceRole,
        depth: usize,
    ) CheckError!void {
        if (@typeInfo(@TypeOf(items)) == .optional) {
            if (items) |slice| try self.mergeSlice(metrics, slice, expr_role, depth);
            return;
        }
        if (items.len == 0) return;
        const ElemType = @typeInfo(@TypeOf(items)).pointer.child;
        const child_depth = depth + 1;
        const key = NodeKey.of(items);
        if (try self.beginVisit(key, child_depth)) |cached| {
            metrics.merge(cached, 1);
            return;
        }
        var slice_metrics: SubtreeMetrics = .{};
        for (items, 0..) |*item, index| switch (ElemType) {
            ControlFlow.Capture => try self.checkName(
                &.{.{ .indexed = .{ "captures", index } }},
                .capture,
                item.name,
            ),
            Field => slice_metrics.merge(try self.visitField(item.*, index, child_depth), 0),
            Expression.InitializerField => {
                const seg: Segment = .{ .indexed = .{ "fields", index } };
                try self.checkName(&.{seg}, .identifier, item.name);
                const path_seg = descriptor_check.namedOrIndexed(
                    "field",
                    "fields",
                    item.name,
                    index,
                );
                try self.pushPath(path_seg);
                defer self.popPath();
                slice_metrics.merge(try self.visitValue(&item.value, child_depth), 0);
            },
            Container.Member => switch (item.*) {
                .field => |field| {
                    slice_metrics.merge(try self.visitField(field, index, child_depth), 0);
                },
                .@"test" => |test_item| {
                    try self.pushPath(.{ .indexed = .{ "members", index } });
                    defer self.popPath();
                    slice_metrics.merge(try self.visitTest(test_item, child_depth), 0);
                },
                inline .function, .declaration => |entry| {
                    const seg: Segment = .{ .indexed = .{ "members", index } };
                    try self.checkName(&.{seg}, .binding, entry.name);
                    const path_seg = descriptor_check.namedOrIndexed(
                        "member",
                        "members",
                        entry.name,
                        index,
                    );
                    try self.pushPath(path_seg);
                    defer self.popPath();
                    slice_metrics.merge(try self.visitValue(entry.declaration, child_depth), 0);
                },
            },
            else => {
                const kind = switch (ElemType) {
                    Block.Statement => "statements",
                    Expression => if (expr_role == .argument) "arguments" else "elements",
                    ControlFlow.ForInput => "inputs",
                    ControlFlow.SwitchCaseItem => "items",
                    ControlFlow.SwitchProng => "prongs",
                    FunctionDeclaration.Parameter => "parameters",
                    else => @compileError("unsupported slice element: " ++ @typeName(ElemType)),
                };
                try self.pushPath(.{ .indexed = .{ kind, index } });
                defer self.popPath();
                slice_metrics.merge(try self.visitValue(item, child_depth), 0);
            },
        };
        self.finishVisit(key, slice_metrics);
        metrics.merge(slice_metrics, 1);
    }

    fn visitValue(self: *Validator, value: anytype, depth: usize) CheckError!SubtreeMetrics {
        const ValueType = @TypeOf(value);
        switch (@typeInfo(ValueType)) {
            .void, .bool, .int, .float, .@"enum" => return .{},
            .optional => return if (value) |inner| self.visitValue(inner, depth) else .{},
            .pointer => |info| {
                if (info.size != .one)
                    @compileError("visitValue expects single pointer: " ++ @typeName(ValueType));
                const key = NodeKey.of(value);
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
            Declaration.Test => self.visitTest(value, depth),
            Block, Block.Assignment, Block.Jump, ControlFlow.SwitchProng => struct_blk: {
                try self.enterDepth(depth);
                const has_label = @hasField(ValueType, "label");
                if (has_label) {
                    const slot = comptime slotName(ValueType, "", "label");
                    try self.checkName(&.{.{ .slot = slot }}, .binding, value.label);
                }
                const prefix = if (ValueType == Block.Assignment) "assignment." else "";
                break :struct_blk self.visitNodeStruct(prefix, has_label, value, depth);
            },
            Block.Statement => self.visitStatement(value, depth),
            ControlFlow.Body, ControlFlow.ContinueExpression => switch (value) {
                inline else => |payload| self.visitValue(payload, depth),
            },
            ControlFlow.IfExpression => if_expr_blk: {
                var metrics: SubtreeMetrics = .{};
                try self.visitStructFields(&metrics, "if.", false, value, depth);
                break :if_expr_blk metrics;
            },
            ControlFlow.If, ControlFlow.While, ControlFlow.For, ControlFlow.Switch => self
                .visitControlFlow(value, depth),
            ControlFlow.ForInput, ControlFlow.SwitchCaseItem => switch (value) {
                .expression => |expr| self.visitValue(expr, depth),
                .range => |range| range_blk: {
                    try self.enterDepth(depth);
                    break :range_blk self.visitNodeStruct("range.", false, range, depth);
                },
            },
            FunctionDeclaration.Parameter => param_blk: {
                try self.checkName(&.{}, .parameter, value.name);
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

    fn visitDeclaration(
        self: *Validator,
        decl: Declaration,
        allow_local: bool,
        depth: usize,
    ) CheckError!SubtreeMetrics {
        try self.enterDepth(depth);
        try descriptor_check.declaration(decl, allow_local, .private, self);
        if (self.options.validate_token_spellings) {
            descriptor_check.externLibrary(decl.modifier, true) catch |err|
                return self.fail(&.{.{ .slot = "modifier.extern" }}, err);
        }
        return self.visitNodeStruct("", false, decl, depth);
    }

    fn visitTest(
        self: *Validator,
        test_decl: Declaration.Test,
        depth: usize,
    ) CheckError!SubtreeMetrics {
        try self.enterDepth(depth);
        try descriptor_check.testDeclaration(test_decl, self);
        switch (test_decl.name) {
            .none => {},
            .string => |text| if (self.options.validate_token_spellings) {
                Literal.validateStringLiteral(text) catch |err|
                    return self.fail(&.{.{ .slot = "name" }}, err);
            },
            .identifier => |ident| try self.checkName(&.{.{ .slot = "name" }}, .identifier, ident),
        }
        var metrics = try self.beginNode(1);
        try self.mergeChild(&metrics, "body", test_decl.body, depth);
        return metrics;
    }

    fn visitContainer(self: *Validator, desc: Container, depth: usize) CheckError!SubtreeMetrics {
        try self.enterDepth(depth);
        try descriptor_check.container(desc, self);
        try self.checkDocComment(desc.doc_comment);
        const is_non_exhaustive = desc.kind == .@"enum" and desc.kind.@"enum".non_exhaustive;
        var metrics = try self.beginNode(1 + @as(usize, @intFromBool(is_non_exhaustive)));
        switch (desc.kind) {
            inline .@"struct", .@"enum" => |info| {
                try self.mergeChild(&metrics, "backing_type", info.backing_type, depth);
            },
            .@"union" => |tag| switch (tag) {
                inline else => |payload, tag_name| try self.mergeChild(
                    &metrics,
                    "tag_type." ++ @tagName(tag_name),
                    payload,
                    depth,
                ),
            },
        }
        try self.mergeSlice(&metrics, desc.members, .element, depth);
        return metrics;
    }

    fn visitField(
        self: *Validator,
        field: Field,
        index: usize,
        depth: usize,
    ) CheckError!SubtreeMetrics {
        try self.enterDepth(depth);
        try self.checkName(&.{.{ .indexed = .{ "fields", index } }}, .identifier, field.name);
        var metrics = try self.beginNode(1);
        try self.pushPath(descriptor_check.namedOrIndexed("field", "fields", field.name, index));
        defer self.popPath();
        try self.checkDocComment(field.doc_comment);
        try self.mergeChild(&metrics, "type_expression", field.type_expression, depth);
        try self.mergeChild(&metrics, "alignment", field.alignment, depth);
        try self.mergeChild(&metrics, "value", field.value, depth);
        return metrics;
    }

    fn visitFunctionType(
        self: *Validator,
        ptr: *const FunctionDeclaration,
        depth: usize,
    ) CheckError!SubtreeMetrics {
        const key = NodeKey.ofTagged(ptr, .fn_type);
        if (try self.beginVisit(key, depth)) |cached| return cached;
        const metrics = try self.visitFunction(ptr.*, false, depth);
        self.finishVisit(key, metrics);
        return metrics;
    }

    fn visitFunction(
        self: *Validator,
        function: FunctionDeclaration,
        comptime is_named: bool,
        depth: usize,
    ) CheckError!SubtreeMetrics {
        try self.enterDepth(depth);
        try descriptor_check.functionHeader(&function, is_named, self);
        try self.checkDocComment(function.doc_comment);
        if (self.options.validate_token_spellings) {
            descriptor_check.externLibrary(function.modifier, true) catch |err|
                return self.fail(&.{.{ .slot = "modifier.extern" }}, err);
        }
        for (function.parameters, 0..) |param, index| {
            const seg: Segment = .{ .indexed = .{ "parameters", index } };
            try descriptor_check.parameter(param, is_named, descriptor_check.prefixSink(self, seg));
        }
        const cost: usize = if (!is_named or function.modifier == .@"extern") 1 else 2;
        var metrics = try self.beginNode(cost);
        try self.mergeSlice(&metrics, function.parameters, .element, depth);
        inline for (.{
            "alignment",
            "addrspace",
            "linksection",
            "calling_convention",
            "return_type",
        }) |slot| {
            try self.mergeChild(&metrics, slot, @field(function, slot), depth);
        }
        if (is_named and function.modifier != .@"extern")
            try self.mergeChild(&metrics, "body", function.body, depth);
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
                try self.checkName(&.{.{ .slot = "declaration.name" }}, .binding, binding.name);
                return self.visitDeclaration(binding.declaration, true, depth);
            },
            inline .@"comptime", .@"defer", .@"errdefer", .return_value => |payload, tag| {
                const slot = if (tag == .return_value) "return" else @tagName(tag);
                if (tag != .return_value) {
                    const sub = descriptor_check.prefixSink(self, .{ .slot = slot });
                    try descriptor_check.branchStatement(payload, false, sub);
                }
                var metrics = try self.beginNode(1);
                try self.mergeChild(&metrics, slot, payload, depth);
                return metrics;
            },
            inline else => |payload| self.visitValue(payload, depth),
        };
    }

    fn visitControlFlow(self: *Validator, stmt: anytype, depth: usize) CheckError!SubtreeMetrics {
        const StmtType = @TypeOf(stmt);
        try self.enterDepth(depth);
        const prefix = switch (StmtType) {
            ControlFlow.If => "if",
            ControlFlow.While => "while",
            ControlFlow.For => "for",
            ControlFlow.Switch => "switch",
            else => comptime unreachable,
        };
        if (StmtType == ControlFlow.For) {
            try descriptor_check.forHeader(stmt.inputs.len, stmt.captures.len, self);
        }
        if (StmtType != ControlFlow.Switch) {
            const body_slot = if (StmtType == ControlFlow.If) "then_body" else "body";
            const body = if (StmtType == ControlFlow.If) stmt.then_body else stmt.body;
            const else_body = if (StmtType == ControlFlow.For)
                stmt.else_body
            else if (stmt.else_branch) |branch|
                branch.body
            else
                null;
            try descriptor_check.controlBranches(prefix, body_slot, body, else_body, self);
        }
        const has_label = @hasField(StmtType, "label");
        if (has_label) {
            try self.checkName(&.{.{ .slot = prefix ++ ".label" }}, .binding, stmt.label);
        }
        if (StmtType == ControlFlow.Switch) {
            for (stmt.prongs, 0..) |prong, index| {
                const seg: Segment = .{ .indexed = .{ "prongs", index } };
                try descriptor_check.switchProng(prong, descriptor_check.prefixSink(self, seg));
            }
        }
        return self.visitNodeStruct(prefix ++ ".", has_label, stmt, depth);
    }

    fn visitExpr(self: *Validator, expr: Expression, depth: usize) CheckError!SubtreeMetrics {
        if (expr == .type_description) return self.visitOpaque(depth);
        if (expr == .container) return self.visitValue(expr.container, depth);
        if (expr == .function_type) return self.visitFunctionType(expr.function_type, depth);
        try self.enterDepth(depth);
        var metrics = try self.beginNode(1);
        switch (expr) {
            .type_description, .container, .function_type => unreachable,
            inline .integer_literal, .string_literal, .char_literal => |spelling, tag| {
                if (self.options.validate_token_spellings) {
                    const check = switch (tag) {
                        .integer_literal => Literal.validateIntegerLiteral(spelling),
                        .string_literal => Literal.validateStringLiteral(spelling),
                        .char_literal => Literal.validateCharLiteral(spelling),
                        else => comptime unreachable,
                    };
                    check catch |err| return self.fail(&.{}, err);
                }
            },
            .unreachable_literal => {},
            .identifier,
            .enum_literal,
            .error_value,
            => |name| try self.checkName(&.{}, .identifier, name),
            .multiline_string_literal => |lines| if (self.options.validate_token_spellings) {
                if (lines.len == 0) return self.fail(&.{}, error.InvalidLiteral);
                for (lines, 0..) |line, idx| {
                    if (!token_check.validateMultilineLine(line)) {
                        const seg: Segment = .{ .indexed = .{ "multiline_string_literal", idx } };
                        return self.fail(&.{seg}, error.InvalidLiteral);
                    }
                }
            },
            .error_set_type => |names| for (names, 0..) |err_name, index| {
                const seg: Segment = .{ .indexed = .{ "error_set", index } };
                try self.checkName(&.{seg}, .identifier, err_name);
            },
            .pointer_type => |desc| {
                try descriptor_check.pointerType(desc, self);
                try self.visitStructFields(&metrics, "pointer_type.", false, desc, depth);
            },
            .@"if" => |cond_ptr| metrics.merge(try self.visitValue(cond_ptr, depth), 0),
            inline else => |payload, tag| {
                const info = @typeInfo(@TypeOf(payload));
                if (info == .pointer or info == .optional) {
                    try self.mergeChild(&metrics, @tagName(tag), payload, depth);
                } else {
                    const prefix = @tagName(tag) ++ ".";
                    try self.visitStructFields(&metrics, prefix, false, payload, depth);
                }
            },
        }
        return metrics;
    }
};
