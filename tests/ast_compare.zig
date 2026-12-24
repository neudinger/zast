//! Canonical structural serializer and comparator for valid Zig `0.17.0` `std.zig.Ast` trees.
//!
//! Imported by `helpers.zig` to back parser-differential verification and to dump
//! normalized AST structures when inspecting Zig `0.17.0` syntax. Serializes a
//! valid `.zig`-mode tree into an injective canonical S-expression while ignoring
//! raw node indices, token byte offsets, `extra_data` offsets, comments, trailing
//! commas, pointer qualifier order, and inline vs. out-of-line storage layouts.
//!
//! Preserves explicit `.grouped_expression` nodes, operator tags, operand and
//! child order, literal/identifier/builtin spellings, modifiers, duplicate
//! pointer qualifier counts, and captures. Uses Zig `0.17.0`'s standard
//! `std.zig.Ast` accessors directly; callers must pass valid parsed trees
//! (`errors.len == 0`) or structurally valid `zast`-constructed trees.

const std = @import("std");
const Ast = std.zig.Ast;

/// Errors returned while serializing a `std.zig.Ast` into canonical structural form.
pub const WriteError = std.Io.Writer.Error || error{
    /// The tree uses `.zon` mode or a Zig node tag outside the supported subset.
    UnsupportedNodeTag,
    /// Structural serialization exceeded the maximum recursion depth.
    DepthLimitExceeded,
    /// A constructed tree referenced an out-of-bounds node index.
    InvalidNodeIndex,
};

/// Errors returned by normalized structural AST comparison.
pub const CompareError = std.mem.Allocator.Error || error{
    /// Trees differ in structure, operators, spellings, modifiers, captures, or grouping.
    AstMismatch,
    /// A tree uses `.zon` mode or a Zig node tag outside the supported subset.
    UnsupportedNodeTag,
    /// Structural traversal exceeded the maximum recursion depth.
    DepthLimitExceeded,
};

/// Serialize a valid `.zig`-mode `std.zig.Ast` into a canonical structural S-expression.
///
/// Rejects `.zon` trees and unsupported node tags with `error.UnsupportedNodeTag`,
/// cyclic or overly deep trees with `error.DepthLimitExceeded`, and out-of-bounds node
/// references with `error.InvalidNodeIndex`.
pub fn writeCanonicalAst(tree: *const Ast, writer: *std.Io.Writer) WriteError!void {
    if (tree.mode != .zig) return error.UnsupportedNodeTag;
    var canonical: CanonicalWriter = .{ .tree = tree, .writer = writer };
    try canonical.writeNode(.root);
}

/// Compare two valid `.zig`-mode `std.zig.Ast` trees structurally.
///
/// Serializes both trees via `writeCanonicalAst`, using a 4 KiB stack buffer first
/// and falling back to one exact-size allocation per oversized tree without resizing.
/// Returns `error.AstMismatch` when serialized structures differ or a constructed tree
/// contains an invalid node index.
pub fn compareNormalizedAst(
    allocator: std.mem.Allocator,
    expected: *const Ast,
    actual: *const Ast,
) CompareError!void {
    var expected_storage: [stack_buffer_size]u8 = undefined;
    const expected_canonical = try serializeTree(allocator, expected, &expected_storage);
    defer expected_canonical.deinit(allocator);

    var actual_storage: [stack_buffer_size]u8 = undefined;
    const actual_canonical = try serializeTree(allocator, actual, &actual_storage);
    defer actual_canonical.deinit(allocator);

    if (!std.mem.eql(u8, expected_canonical.bytes, actual_canonical.bytes)) {
        return error.AstMismatch;
    }
}

const max_depth: usize = 512;
const stack_buffer_size: usize = 4096;

const Serialized = struct {
    bytes: []const u8,
    owned: ?[]u8 = null,

    fn deinit(self: Serialized, allocator: std.mem.Allocator) void {
        if (self.owned) |buffer| allocator.free(buffer);
    }
};

fn mapWriteError(failure: WriteError) CompareError {
    return switch (failure) {
        error.WriteFailed => unreachable,
        error.UnsupportedNodeTag => error.UnsupportedNodeTag,
        error.DepthLimitExceeded => error.DepthLimitExceeded,
        error.InvalidNodeIndex => error.AstMismatch,
    };
}

fn serializeTree(
    allocator: std.mem.Allocator,
    tree: *const Ast,
    stack_buffer: *[stack_buffer_size]u8,
) CompareError!Serialized {
    var fixed = std.Io.Writer.fixed(stack_buffer);
    if (writeCanonicalAst(tree, &fixed)) {
        return .{ .bytes = fixed.buffered() };
    } else |failure| switch (failure) {
        error.WriteFailed => {},
        else => return mapWriteError(failure),
    }

    var scratch: [256]u8 = undefined;
    var counter: std.Io.Writer.Discarding = .init(&scratch);
    writeCanonicalAst(tree, &counter.writer) catch |failure| return mapWriteError(failure);
    const exact_len = std.math.cast(usize, counter.fullCount()) orelse return error.OutOfMemory;
    const heap_buffer = try allocator.alloc(u8, exact_len);
    errdefer allocator.free(heap_buffer);

    var exact_writer = std.Io.Writer.fixed(heap_buffer);
    writeCanonicalAst(tree, &exact_writer) catch |failure| return mapWriteError(failure);
    return .{ .bytes = exact_writer.buffered(), .owned = heap_buffer };
}

const Item = union(enum) {
    flag: bool,
    node: Ast.Node.Index,
    optional: Ast.Node.OptionalIndex,
    nodes: []const Ast.Node.Index,
    capture: ?Ast.TokenIndex,
    text: ?[]const u8,
};

const CanonicalWriter = struct {
    tree: *const Ast,
    writer: *std.Io.Writer,
    depth: usize = 0,

    fn tokenTag(self: *const CanonicalWriter, optional_token: ?Ast.TokenIndex) ?[]const u8 {
        return if (optional_token) |index| @tagName(self.tree.tokenTag(index)) else null;
    }

    fn tokenText(self: *const CanonicalWriter, optional_token: ?Ast.TokenIndex) ?[]const u8 {
        return if (optional_token) |index| self.tree.tokenSlice(index) else null;
    }

    fn writeText(self: *CanonicalWriter, text: ?[]const u8) std.Io.Writer.Error!void {
        if (text) |value| {
            try self.writer.print(" \"{f}\"", .{std.zig.fmtString(value)});
        } else {
            try self.writer.writeAll(" null");
        }
    }

    fn writeCaptures(
        self: *CanonicalWriter,
        optional_token: ?Ast.TokenIndex,
    ) std.Io.Writer.Error!void {
        var cursor = optional_token orelse return self.writer.writeAll(" null");
        try self.writer.writeAll(" [");
        while (self.tree.tokenTag(cursor) != .pipe) {
            if (self.tree.tokenTag(cursor) == .asterisk) {
                cursor += 1;
                try self.writer.writeAll(" *");
            }
            try self.writeText(self.tree.tokenSlice(cursor));
            cursor += 1;
            if (self.tree.tokenTag(cursor) == .comma) cursor += 1;
        }
        try self.writer.writeByte(']');
    }

    fn writePointerQualifiers(
        self: *CanonicalWriter,
        pointer: Ast.full.PtrType,
    ) std.Io.Writer.Error!void {
        // Count allowzero, const, volatile so duplicates remain distinguishable.
        var counts = [_]usize{ 0, 0, 0 };
        var token_index = (if (pointer.ast.sentinel.unwrap()) |sentinel|
            self.tree.lastToken(sentinel) + 1
        else switch (pointer.size) {
            .one => pointer.ast.main_token,
            .slice => pointer.ast.main_token + 1,
            .many => pointer.ast.main_token + 2,
            .c => pointer.ast.main_token + 3,
        }) + 1;
        const end_token = self.tree.firstToken(pointer.ast.child_type);
        while (token_index < end_token) : (token_index += 1) {
            switch (self.tree.tokenTag(token_index)) {
                .keyword_allowzero => counts[0] += 1,
                .keyword_const => counts[1] += 1,
                .keyword_volatile => counts[2] += 1,
                .keyword_align => token_index =
                    self.tree.lastToken(pointer.ast.align_node.unwrap().?) + 1,
                .keyword_addrspace => token_index =
                    self.tree.lastToken(pointer.ast.addrspace_node.unwrap().?) + 1,
                else => {},
            }
        }
        try self.writer.print(" {d}:{d}:{d}", .{ counts[0], counts[1], counts[2] });
    }

    fn writeItems(self: *CanonicalWriter, items: []const Item) WriteError!void {
        for (items) |item| switch (item) {
            .flag => |value| try self.writer.writeAll(if (value) " true" else " false"),
            .node => |child| {
                try self.writer.writeByte(' ');
                try self.writeNode(child);
            },
            .optional => |optional_node| if (optional_node.unwrap()) |child| {
                try self.writer.writeByte(' ');
                try self.writeNode(child);
            } else try self.writer.writeAll(" null"),
            .nodes => |nodes| {
                try self.writer.writeAll(" [");
                for (nodes) |child| {
                    try self.writer.writeByte(' ');
                    try self.writeNode(child);
                }
                try self.writer.writeByte(']');
            },
            .capture => |optional_token| try self.writeCaptures(optional_token),
            .text => |value| try self.writeText(value),
        };
    }

    fn writeRecord(
        self: *CanonicalWriter,
        record_name: []const u8,
        items: []const Item,
    ) WriteError!void {
        try self.writer.print("({s}", .{record_name});
        try self.writeItems(items);
        try self.writer.writeByte(')');
    }

    fn writeNode(self: *CanonicalWriter, node: Ast.Node.Index) WriteError!void {
        // Pin to Zig 0.17.0's Ast.Node.Tag table so upgrades catch unreviewed tags.
        comptime std.debug.assert(std.meta.tags(Ast.Node.Tag).len == 163);
        if (self.depth >= max_depth) return error.DepthLimitExceeded;
        if (@backingInt(node) >= self.tree.nodes.len) return error.InvalidNodeIndex;
        self.depth += 1;
        defer self.depth -= 1;

        const tag = self.tree.nodeTag(node);
        switch (tag) {
            // Checked before full* accessors because some shared accessors cover rejected tags.
            .assign_destructure,
            .ptr_type_bit_range,
            .anyframe_type,
            .anyframe_literal,
            .@"suspend",
            .@"resume",
            .@"nosuspend",
            .asm_simple,
            .@"asm",
            .asm_output,
            .asm_input,
            => return error.UnsupportedNodeTag,

            // Handled before fullContainerDecl and fullFnProto, which also accept them.
            .root => return self.writeRecord("root", &.{.{ .nodes = self.tree.rootDecls() }}),
            .fn_decl => {
                const proto, const body = self.tree.nodeData(node).node_and_node;
                return self.writeRecord("fn_decl", &.{ .{ .node = proto }, .{ .node = body } });
            },

            .test_decl => {
                const name_token, const body_node = self.tree.nodeData(node).opt_token_and_node;
                return self.writeRecord("test_decl", &.{
                    .{ .text = self.tokenTag(name_token.unwrap()) },
                    .{ .text = self.tokenText(name_token.unwrap()) },
                    .{ .node = body_node },
                });
            },
            .@"catch" => {
                const left_node, const right_node = self.tree.nodeData(node).node_and_node;
                const main_token = self.tree.nodeMainToken(node);
                const capture_token: ?Ast.TokenIndex =
                    if (self.tree.tokenTag(main_token + 1) == .pipe) main_token + 2 else null;
                return self.writeRecord("catch", &.{
                    .{ .node = left_node },
                    .{ .capture = capture_token },
                    .{ .node = right_node },
                });
            },
            .field_access => {
                const base_node, const field_token = self.tree.nodeData(node).node_and_token;
                return self.writeRecord("field_access", &.{
                    .{ .node = base_node },
                    .{ .text = self.tree.tokenSlice(field_token) },
                });
            },
            .unwrap_optional, .grouped_expression => {
                const child_node, _ = self.tree.nodeData(node).node_and_token;
                return self.writeRecord(@tagName(tag), &.{.{ .node = child_node }});
            },
            .for_range => {
                const beg, const end = self.tree.nodeData(node).node_and_opt_node;
                return self.writeRecord("for_range", &.{ .{ .node = beg }, .{ .optional = end } });
            },
            .@"continue", .@"break" => {
                const label_token, const value_node =
                    self.tree.nodeData(node).opt_token_and_opt_node;
                return self.writeRecord(@tagName(tag), &.{
                    .{ .text = self.tokenText(label_token.unwrap()) },
                    .{ .optional = value_node },
                });
            },
            .@"return" => return self.writeRecord(
                "return",
                &.{.{ .optional = self.tree.nodeData(node).opt_node }},
            ),
            .unreachable_literal => return self.writer.writeAll("(unreachable)"),
            .error_value => return self.writeRecord("error_value", &.{
                .{ .text = self.tree.tokenSlice(self.tree.nodeMainToken(node) + 2) },
            }),
            .error_set_decl => {
                const left_brace, const right_brace = self.tree.nodeData(node).token_and_token;
                try self.writer.writeAll("(error_set_decl [");
                var token_index = left_brace + 1;
                while (token_index < right_brace) : (token_index += 1) {
                    if (self.tree.tokenTag(token_index) == .identifier) {
                        try self.writeText(self.tree.tokenSlice(token_index));
                    }
                }
                return self.writer.writeAll("])");
            },
            .char_literal, .number_literal, .identifier, .enum_literal, .string_literal => {
                return self.writeRecord(@tagName(tag), &.{
                    .{ .text = self.tree.tokenSlice(self.tree.nodeMainToken(node)) },
                });
            },
            .multiline_string_literal => {
                const first_tok, const last_tok = self.tree.nodeData(node).token_and_token;
                try self.writer.writeAll("(multiline_string_literal [");
                for (first_tok..last_tok + 1) |tok_idx| {
                    try self.writeText(self.tree.tokenSlice(@intCast(tok_idx)));
                }
                return self.writer.writeAll("])");
            },
            .bool_not,
            .negation,
            .bit_not,
            .negation_wrap,
            .address_of,
            .@"try",
            .optional_type,
            .deref,
            .@"comptime",
            .@"defer",
            .@"errdefer",
            => return self.writeRecord(@tagName(tag), &.{
                .{ .node = self.tree.nodeData(node).node },
            }),
            else => {},
        }

        var node_buffer: [2]Ast.Node.Index = undefined;
        if (self.tree.fullVarDecl(node)) |decl| return self.writeRecord("var_decl", &.{
            .{ .flag = decl.visib_token != null },
            .{ .flag = decl.threadlocal_token != null },
            .{ .flag = decl.comptime_token != null },
            .{ .text = self.tokenTag(decl.extern_export_token) },
            .{ .text = self.tokenText(decl.lib_name) },
            .{ .text = self.tokenTag(decl.ast.mut_token) },
            .{ .text = self.tree.tokenSlice(decl.ast.mut_token + 1) },
            .{ .optional = decl.ast.type_node },
            .{ .optional = decl.ast.align_node },
            .{ .optional = decl.ast.addrspace_node },
            .{ .optional = decl.ast.section_node },
            .{ .optional = decl.ast.init_node },
        });
        if (self.tree.fullArrayType(node)) |array_type| return self.writeRecord("array_type", &.{
            .{ .node = array_type.ast.elem_count },
            .{ .optional = array_type.ast.sentinel },
            .{ .node = array_type.ast.elem_type },
        });
        if (self.tree.fullPtrType(node)) |pointer| {
            try self.writer.print("(ptr_type {s}", .{@tagName(pointer.size)});
            try self.writePointerQualifiers(pointer);
            try self.writeItems(&.{
                .{ .optional = pointer.ast.sentinel },
                .{ .optional = pointer.ast.align_node },
                .{ .optional = pointer.ast.addrspace_node },
                .{ .node = pointer.ast.child_type },
            });
            return self.writer.writeByte(')');
        }
        if (self.tree.fullSlice(node)) |slice_info| return self.writeRecord("slice", &.{
            .{ .node = slice_info.ast.sliced },
            .{ .node = slice_info.ast.start },
            .{ .optional = slice_info.ast.end },
            .{ .optional = slice_info.ast.sentinel },
        });
        if (self.tree.fullArrayInit(&node_buffer, node)) |array_init| {
            return self.writeRecord("array_init", &.{
                .{ .optional = array_init.ast.type_expr },
                .{ .nodes = array_init.ast.elements },
            });
        }
        if (self.tree.fullStructInit(&node_buffer, node)) |struct_init| {
            try self.writer.writeAll("(struct_init");
            try self.writeItems(&.{.{ .optional = struct_init.ast.type_expr }});
            try self.writer.writeAll(" [");
            for (struct_init.ast.fields) |field_node| {
                try self.writer.writeByte(' ');
                try self.writeRecord("field", &.{
                    .{ .text = self.tree.tokenSlice(self.tree.firstToken(field_node) - 2) },
                    .{ .node = field_node },
                });
            }
            return self.writer.writeAll("])");
        }
        if (self.tree.fullCall(node_buffer[0..1], node)) |call_info| {
            return self.writeRecord("call", &.{
                .{ .node = call_info.ast.fn_expr },
                .{ .nodes = call_info.ast.params },
            });
        }
        if (self.tree.builtinCallParams(&node_buffer, node)) |params| {
            return self.writeRecord("builtin_call", &.{
                .{ .text = self.tree.tokenSlice(self.tree.nodeMainToken(node)) },
                .{ .nodes = params },
            });
        }
        if (self.tree.fullSwitch(node)) |switch_info| return self.writeRecord("switch", &.{
            .{ .text = self.tokenText(switch_info.label_token) },
            .{ .node = switch_info.ast.condition },
            .{ .nodes = switch_info.ast.cases },
        });
        if (self.tree.fullSwitchCase(node)) |case_info| return self.writeRecord("switch_case", &.{
            .{ .flag = case_info.inline_token != null },
            .{ .capture = case_info.payload_token },
            .{ .nodes = case_info.ast.values },
            .{ .node = case_info.ast.target_expr },
        });
        if (self.tree.fullWhile(node)) |while_info| return self.writeRecord("while", &.{
            .{ .flag = while_info.inline_token != null },
            .{ .text = self.tokenText(while_info.label_token) },
            .{ .capture = while_info.payload_token },
            .{ .text = self.tokenText(while_info.error_token) },
            .{ .node = while_info.ast.cond_expr },
            .{ .optional = while_info.ast.cont_expr },
            .{ .node = while_info.ast.then_expr },
            .{ .optional = while_info.ast.else_expr },
        });
        if (self.tree.fullFor(node)) |for_info| return self.writeRecord("for", &.{
            .{ .flag = for_info.inline_token != null },
            .{ .text = self.tokenText(for_info.label_token) },
            .{ .nodes = for_info.ast.inputs },
            .{ .capture = for_info.payload_token },
            .{ .node = for_info.ast.then_expr },
            .{ .optional = for_info.ast.else_expr },
        });
        if (self.tree.fullIf(node)) |if_info| return self.writeRecord("if", &.{
            .{ .capture = if_info.payload_token },
            .{ .text = self.tokenText(if_info.error_token) },
            .{ .node = if_info.ast.cond_expr },
            .{ .node = if_info.ast.then_expr },
            .{ .optional = if_info.ast.else_expr },
        });
        if (self.tree.fullFnProto(node_buffer[0..1], node)) |fn_proto| {
            try self.writer.writeAll("(fn_proto");
            try self.writeItems(&.{
                .{ .flag = fn_proto.visib_token != null },
                .{ .text = self.tokenTag(fn_proto.extern_export_inline_token) },
                .{ .text = self.tokenText(fn_proto.lib_name) },
                .{ .text = self.tokenText(fn_proto.name_token) },
            });
            try self.writer.writeAll(" [");
            var param_iter = fn_proto.iterate(self.tree);
            while (param_iter.next()) |param_info| {
                try self.writer.writeByte(' ');
                try self.writeRecord("param", &.{
                    .{ .text = self.tokenTag(param_info.comptime_noalias) },
                    .{ .text = self.tokenText(param_info.name_token) },
                    .{ .text = self.tokenTag(param_info.anytype_ellipsis3) },
                    .{ .optional = Ast.Node.OptionalIndex.fromOptional(param_info.type_expr) },
                });
            }
            try self.writer.writeByte(']');
            const ret_token = if (fn_proto.ast.return_type.unwrap()) |ret_node|
                self.tree.firstToken(ret_node)
            else
                0;
            try self.writeItems(&.{
                .{ .flag = ret_token > 0 and self.tree.tokenTag(ret_token - 1) == .bang },
                .{ .optional = fn_proto.ast.align_expr },
                .{ .optional = fn_proto.ast.addrspace_expr },
                .{ .optional = fn_proto.ast.section_expr },
                .{ .optional = fn_proto.ast.callconv_expr },
                .{ .optional = fn_proto.ast.return_type },
            });
            return self.writer.writeByte(')');
        }
        if (self.tree.fullContainerDecl(&node_buffer, node)) |container| {
            return self.writeRecord("container_decl", &.{
                .{ .text = self.tokenTag(container.ast.main_token) },
                .{ .text = self.tokenTag(container.layout_token) },
                .{ .flag = container.ast.enum_token != null },
                .{ .optional = container.ast.arg },
                .{ .nodes = container.ast.members },
            });
        }
        if (self.tree.fullContainerField(node)) |field_info| {
            const field_name: ?[]const u8 = if (field_info.ast.tuple_like)
                null
            else
                self.tree.tokenSlice(field_info.ast.main_token);
            return self.writeRecord("container_field", &.{
                .{ .flag = field_info.comptime_token != null },
                .{ .flag = field_info.ast.tuple_like },
                .{ .text = field_name },
                .{ .optional = field_info.ast.type_expr },
                .{ .optional = field_info.ast.align_expr },
                .{ .optional = field_info.ast.value_expr },
            });
        }
        if (self.tree.blockStatements(&node_buffer, node)) |statements| {
            const lbrace_token = self.tree.nodeMainToken(node);
            const block_label = if (self.tree.isTokenPrecededByTags(
                lbrace_token,
                &.{ .identifier, .colon },
            )) self.tree.tokenSlice(lbrace_token - 2) else null;
            return self.writeRecord("block", &.{
                .{ .text = block_label },
                .{ .flag = tag == .block_semicolon or tag == .block_two_semicolon },
                .{ .nodes = statements },
            });
        }

        // Every remaining Zig 0.17.0 Ast.Node.Tag is a binary `.node_and_node` node.
        const left, const right = self.tree.nodeData(node).node_and_node;
        return self.writeRecord(@tagName(tag), &.{ .{ .node = left }, .{ .node = right } });
    }
};
