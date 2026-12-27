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
const Allocator = std.mem.Allocator;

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
pub const CompareError = Allocator.Error || error{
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
pub fn compareNormalizedAst(alloc: Allocator, exp: *const Ast, act: *const Ast) CompareError!void {
    var exp_buf: [stack_buffer_size]u8 = undefined;
    const exp_res = try serializeTree(alloc, exp, &exp_buf);
    defer if (exp_res.owned) |buf| alloc.free(buf);
    var act_buf: [stack_buffer_size]u8 = undefined;
    const act_res = try serializeTree(alloc, act, &act_buf);
    defer if (act_res.owned) |buf| alloc.free(buf);
    if (!std.mem.eql(u8, exp_res.bytes, act_res.bytes)) return error.AstMismatch;
}

const max_depth: usize = 512;
const stack_buffer_size: usize = 4096;
const Serialized = struct { bytes: []const u8, owned: ?[]u8 = null };

fn mapWriteError(failure: WriteError) CompareError {
    return switch (failure) {
        error.WriteFailed => unreachable,
        error.UnsupportedNodeTag => error.UnsupportedNodeTag,
        error.DepthLimitExceeded => error.DepthLimitExceeded,
        error.InvalidNodeIndex => error.AstMismatch,
    };
}

fn serializeTree(
    alloc: Allocator,
    tree: *const Ast,
    buf: *[stack_buffer_size]u8,
) CompareError!Serialized {
    var fixed = std.Io.Writer.fixed(buf);
    if (writeCanonicalAst(tree, &fixed)) return .{ .bytes = fixed.buffered() } else |failure| {
        if (failure != error.WriteFailed) return mapWriteError(failure);
    }
    var scratch: [256]u8 = undefined;
    var counter: std.Io.Writer.Discarding = .init(&scratch);
    writeCanonicalAst(tree, &counter.writer) catch |failure| return mapWriteError(failure);
    const exact_len = std.math.cast(usize, counter.fullCount()) orelse return error.OutOfMemory;
    const heap_buf = try alloc.alloc(u8, exact_len);
    errdefer alloc.free(heap_buf);
    var exact = std.Io.Writer.fixed(heap_buf);
    writeCanonicalAst(tree, &exact) catch |failure| return mapWriteError(failure);
    return .{ .bytes = exact.buffered(), .owned = heap_buf };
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

    fn tokTag(self: *const CanonicalWriter, opt_tok: ?Ast.TokenIndex) ?[]const u8 {
        return if (opt_tok) |idx| @tagName(self.tree.tokenTag(idx)) else null;
    }
    fn tokText(self: *const CanonicalWriter, opt_tok: ?Ast.TokenIndex) ?[]const u8 {
        return if (opt_tok) |idx| self.tree.tokenSlice(idx) else null;
    }
    fn writeText(self: *CanonicalWriter, text: ?[]const u8) std.Io.Writer.Error!void {
        if (text) |val|
            try self.writer.print(" \"{f}\"", .{std.zig.fmtString(val)})
        else
            try self.writer.writeAll(" null");
    }
    fn writeCaptures(self: *CanonicalWriter, opt_tok: ?Ast.TokenIndex) std.Io.Writer.Error!void {
        const tree = self.tree;
        var cursor = opt_tok orelse return self.writer.writeAll(" null");
        try self.writer.writeAll(" [");
        while (tree.tokenTag(cursor) != .pipe) {
            if (tree.tokenTag(cursor) == .asterisk) {
                cursor += 1;
                try self.writer.writeAll(" *");
            }
            try self.writeText(tree.tokenSlice(cursor));
            cursor += 1;
            if (tree.tokenTag(cursor) == .comma) cursor += 1;
        }
        try self.writer.writeByte(']');
    }
    fn writePointerQualifiers(self: *CanonicalWriter, ptr: Ast.full.PtrType) !void {
        const tree = self.tree;
        // Count allowzero, const, volatile so duplicates remain distinguishable.
        var counts = [_]usize{ 0, 0, 0 };
        const offset: Ast.TokenIndex = switch (ptr.size) {
            .one => 0,
            .slice => 1,
            .many => 2,
            .c => 3,
        };
        var tok_idx = (if (ptr.ast.sentinel.unwrap()) |sent|
            tree.lastToken(sent) + 1
        else
            ptr.ast.main_token + offset) + 1;
        const end_tok = tree.firstToken(ptr.ast.child_type);
        while (tok_idx < end_tok) : (tok_idx += 1) switch (tree.tokenTag(tok_idx)) {
            .keyword_allowzero => counts[0] += 1,
            .keyword_const => counts[1] += 1,
            .keyword_volatile => counts[2] += 1,
            .keyword_align => tok_idx = tree.lastToken(ptr.ast.align_node.unwrap().?) + 1,
            .keyword_addrspace => tok_idx = tree.lastToken(ptr.ast.addrspace_node.unwrap().?) + 1,
            else => {},
        };
        try self.writer.print(" {d}:{d}:{d}", .{ counts[0], counts[1], counts[2] });
    }
    fn writeNodeSpaced(self: *CanonicalWriter, child: Ast.Node.Index) WriteError!void {
        try self.writer.writeByte(' ');
        try self.writeNode(child);
    }
    fn writeItems(self: *CanonicalWriter, items: []const Item) WriteError!void {
        for (items) |item| switch (item) {
            .flag => |val| try self.writer.writeAll(if (val) " true" else " false"),
            .node => |child| try self.writeNodeSpaced(child),
            .optional => |opt_node| if (opt_node.unwrap()) |child|
                try self.writeNodeSpaced(child)
            else
                try self.writer.writeAll(" null"),
            .nodes => |nodes| {
                try self.writer.writeAll(" [");
                for (nodes) |child| try self.writeNodeSpaced(child);
                try self.writer.writeByte(']');
            },
            .capture => |opt_tok| try self.writeCaptures(opt_tok),
            .text => |val| try self.writeText(val),
        };
    }
    fn writeRecord(self: *CanonicalWriter, name: []const u8, items: []const Item) WriteError!void {
        try self.writer.print("({s}", .{name});
        try self.writeItems(items);
        try self.writer.writeByte(')');
    }
    fn writeUnary(self: *CanonicalWriter, tag: Ast.Node.Tag, node: Ast.Node.Index) WriteError!void {
        return self.writeRecord(@tagName(tag), &.{.{ .node = self.tree.nodeData(node).node }});
    }
    fn writeTokenList(
        self: *CanonicalWriter,
        name: []const u8,
        start: Ast.TokenIndex,
        end: Ast.TokenIndex,
        only_ident: bool,
    ) std.Io.Writer.Error!void {
        const tree = self.tree;
        try self.writer.print("({s} [", .{name});
        for (start..end) |tok_idx| {
            const idx: Ast.TokenIndex = @intCast(tok_idx);
            if (!only_ident or tree.tokenTag(idx) == .identifier)
                try self.writeText(tree.tokenSlice(idx));
        }
        try self.writer.writeAll("])");
    }

    fn writeNode(self: *CanonicalWriter, node: Ast.Node.Index) WriteError!void {
        // Pin to Zig 0.17.0's Ast.Node.Tag table so upgrades catch unreviewed tags.
        comptime std.debug.assert(std.meta.tags(Ast.Node.Tag).len == 163);
        const tree = self.tree;
        if (self.depth >= max_depth) return error.DepthLimitExceeded;
        if (@backingInt(node) >= tree.nodes.len) return error.InvalidNodeIndex;
        self.depth += 1;
        defer self.depth -= 1;

        const tag = tree.nodeTag(node);
        switch (tag) {
            // Checked before full* accessors because some shared accessors cover rejected tags.
            .assign_destructure, .ptr_type_bit_range => return error.UnsupportedNodeTag,
            .anyframe_type, .anyframe_literal, .@"suspend" => return error.UnsupportedNodeTag,
            .@"resume", .@"nosuspend", .asm_simple => return error.UnsupportedNodeTag,
            .@"asm", .asm_output, .asm_input => return error.UnsupportedNodeTag,

            // Handled before fullContainerDecl and fullFnProto, which also accept them.
            .root => return self.writeRecord("root", &.{.{ .nodes = tree.rootDecls() }}),
            .fn_decl => {
                const proto, const body = tree.nodeData(node).node_and_node;
                return self.writeRecord("fn_decl", &.{ .{ .node = proto }, .{ .node = body } });
            },
            .test_decl => {
                const name_tok, const body = tree.nodeData(node).opt_token_and_node;
                return self.writeRecord("test_decl", &.{
                    .{ .text = self.tokTag(name_tok.unwrap()) },
                    .{ .text = self.tokText(name_tok.unwrap()) },
                    .{ .node = body },
                });
            },
            .@"catch" => {
                const lhs, const rhs = tree.nodeData(node).node_and_node;
                const tok = tree.nodeMainToken(node);
                const cap: ?Ast.TokenIndex = if (tree.tokenTag(tok + 1) == .pipe) tok + 2 else null;
                return self.writeRecord("catch", &.{
                    .{ .node = lhs }, .{ .capture = cap }, .{ .node = rhs },
                });
            },
            .field_access => {
                const base, const tok = tree.nodeData(node).node_and_token;
                return self.writeRecord("field_access", &.{
                    .{ .node = base }, .{ .text = tree.tokenSlice(tok) },
                });
            },
            .unwrap_optional, .grouped_expression => {
                const child, _ = tree.nodeData(node).node_and_token;
                return self.writeRecord(@tagName(tag), &.{.{ .node = child }});
            },
            .for_range => {
                const beg, const end = tree.nodeData(node).node_and_opt_node;
                return self.writeRecord("for_range", &.{ .{ .node = beg }, .{ .optional = end } });
            },
            .@"continue", .@"break" => {
                const tok, const val = tree.nodeData(node).opt_token_and_opt_node;
                return self.writeRecord(@tagName(tag), &.{
                    .{ .text = self.tokText(tok.unwrap()) }, .{ .optional = val },
                });
            },
            .@"return" => return self.writeRecord("return", &.{
                .{ .optional = tree.nodeData(node).opt_node },
            }),
            .unreachable_literal => return self.writer.writeAll("(unreachable)"),
            .error_value => return self.writeRecord("error_value", &.{
                .{ .text = tree.tokenSlice(tree.nodeMainToken(node) + 2) },
            }),
            .error_set_decl => {
                const open_tok, const close_tok = tree.nodeData(node).token_and_token;
                return self.writeTokenList("error_set_decl", open_tok + 1, close_tok, true);
            },
            .multiline_string_literal => {
                const beg, const end = tree.nodeData(node).token_and_token;
                return self.writeTokenList("multiline_string_literal", beg, end + 1, false);
            },
            .char_literal, .number_literal, .identifier, .enum_literal, .string_literal => {
                return self.writeRecord(@tagName(tag), &.{
                    .{ .text = tree.tokenSlice(tree.nodeMainToken(node)) },
                });
            },
            .bool_not, .negation, .bit_not, .negation_wrap => return self.writeUnary(tag, node),
            .address_of, .@"try", .optional_type, .deref => return self.writeUnary(tag, node),
            .@"comptime", .@"defer", .@"errdefer" => return self.writeUnary(tag, node),
            else => {},
        }

        var node_buf: [2]Ast.Node.Index = undefined;
        if (tree.fullVarDecl(node)) |decl| {
            const name = tree.tokenSlice(decl.ast.mut_token + 1);
            const has_tl = decl.threadlocal_token != null;
            const ext_tag = self.tokTag(decl.extern_export_token);
            const lib_txt = self.tokText(decl.lib_name);
            const mut_tag = self.tokTag(decl.ast.mut_token);
            return self.writeRecord("var_decl", &.{
                .{ .flag = decl.visib_token != null },    .{ .flag = has_tl },
                .{ .flag = decl.comptime_token != null }, .{ .text = ext_tag },
                .{ .text = lib_txt },                     .{ .text = mut_tag },
                .{ .text = name },                        .{ .optional = decl.ast.type_node },
                .{ .optional = decl.ast.align_node },     .{ .optional = decl.ast.addrspace_node },
                .{ .optional = decl.ast.section_node },   .{ .optional = decl.ast.init_node },
            });
        }
        if (tree.fullArrayType(node)) |arr| return self.writeRecord("array_type", &.{
            .{ .node = arr.ast.elem_count }, .{ .optional = arr.ast.sentinel },
            .{ .node = arr.ast.elem_type },
        });
        if (tree.fullPtrType(node)) |ptr| {
            try self.writer.print("(ptr_type {s}", .{@tagName(ptr.size)});
            try self.writePointerQualifiers(ptr);
            try self.writeItems(&.{
                .{ .optional = ptr.ast.sentinel },       .{ .optional = ptr.ast.align_node },
                .{ .optional = ptr.ast.addrspace_node }, .{ .node = ptr.ast.child_type },
            });
            return self.writer.writeByte(')');
        }
        if (tree.fullSlice(node)) |slc| return self.writeRecord("slice", &.{
            .{ .node = slc.ast.sliced },  .{ .node = slc.ast.start },
            .{ .optional = slc.ast.end }, .{ .optional = slc.ast.sentinel },
        });
        if (tree.fullArrayInit(&node_buf, node)) |arr| return self.writeRecord("array_init", &.{
            .{ .optional = arr.ast.type_expr }, .{ .nodes = arr.ast.elements },
        });
        if (tree.fullStructInit(&node_buf, node)) |struct_init| {
            try self.writer.writeAll("(struct_init");
            try self.writeItems(&.{.{ .optional = struct_init.ast.type_expr }});
            try self.writer.writeAll(" [");
            for (struct_init.ast.fields) |field_node| {
                try self.writer.writeByte(' ');
                try self.writeRecord("field", &.{
                    .{ .text = tree.tokenSlice(tree.firstToken(field_node) - 2) },
                    .{ .node = field_node },
                });
            }
            return self.writer.writeAll("])");
        }
        if (tree.fullCall(node_buf[0..1], node)) |call_info| return self.writeRecord("call", &.{
            .{ .node = call_info.ast.fn_expr }, .{ .nodes = call_info.ast.params },
        });
        if (tree.builtinCallParams(&node_buf, node)) |params| {
            return self.writeRecord("builtin_call", &.{
                .{ .text = tree.tokenSlice(tree.nodeMainToken(node)) }, .{ .nodes = params },
            });
        }
        if (tree.fullSwitch(node)) |sw_info| return self.writeRecord("switch", &.{
            .{ .text = self.tokText(sw_info.label_token) }, .{ .node = sw_info.ast.condition },
            .{ .nodes = sw_info.ast.cases },
        });
        if (tree.fullSwitchCase(node)) |case_info| return self.writeRecord("switch_case", &.{
            .{ .flag = case_info.inline_token != null }, .{ .capture = case_info.payload_token },
            .{ .nodes = case_info.ast.values },          .{ .node = case_info.ast.target_expr },
        });
        if (tree.fullWhile(node)) |whl| return self.writeRecord("while", &.{
            .{ .flag = whl.inline_token != null }, .{ .text = self.tokText(whl.label_token) },
            .{ .capture = whl.payload_token },     .{ .text = self.tokText(whl.error_token) },
            .{ .node = whl.ast.cond_expr },        .{ .optional = whl.ast.cont_expr },
            .{ .node = whl.ast.then_expr },        .{ .optional = whl.ast.else_expr },
        });
        if (tree.fullFor(node)) |for_info| {
            const lbl = self.tokText(for_info.label_token);
            return self.writeRecord("for", &.{
                .{ .flag = for_info.inline_token != null }, .{ .text = lbl },
                .{ .nodes = for_info.ast.inputs },          .{ .capture = for_info.payload_token },
                .{ .node = for_info.ast.then_expr },        .{ .optional = for_info.ast.else_expr },
            });
        }
        if (tree.fullIf(node)) |if_info| return self.writeRecord("if", &.{
            .{ .capture = if_info.payload_token },  .{ .text = self.tokText(if_info.error_token) },
            .{ .node = if_info.ast.cond_expr },     .{ .node = if_info.ast.then_expr },
            .{ .optional = if_info.ast.else_expr },
        });
        if (tree.fullFnProto(node_buf[0..1], node)) |proto| {
            try self.writer.writeAll("(fn_proto");
            try self.writeItems(&.{
                .{ .flag = proto.visib_token != null },
                .{ .text = self.tokTag(proto.extern_export_inline_token) },
                .{ .text = self.tokText(proto.lib_name) },
                .{ .text = self.tokText(proto.name_token) },
            });
            try self.writer.writeAll(" [");
            var iter = proto.iterate(tree);
            while (iter.next()) |param_info| {
                try self.writer.writeByte(' ');
                try self.writeRecord("param", &.{
                    .{ .text = self.tokTag(param_info.comptime_noalias) },
                    .{ .text = self.tokText(param_info.name_token) },
                    .{ .text = self.tokTag(param_info.anytype_ellipsis3) },
                    .{ .optional = Ast.Node.OptionalIndex.fromOptional(param_info.type_expr) },
                });
            }
            try self.writer.writeByte(']');
            const ret_tok = if (proto.ast.return_type.unwrap()) |ret| tree.firstToken(ret) else 0;
            try self.writeItems(&.{
                .{ .flag = ret_tok > 0 and tree.tokenTag(ret_tok - 1) == .bang },
                .{ .optional = proto.ast.align_expr },
                .{ .optional = proto.ast.addrspace_expr },
                .{ .optional = proto.ast.section_expr },
                .{ .optional = proto.ast.callconv_expr },
                .{ .optional = proto.ast.return_type },
            });
            return self.writer.writeByte(')');
        }
        if (tree.fullContainerDecl(&node_buf, node)) |box| {
            const main_tag = self.tokTag(box.ast.main_token);
            const lay_tag = self.tokTag(box.layout_token);
            return self.writeRecord("container_decl", &.{
                .{ .text = main_tag },                   .{ .text = lay_tag },
                .{ .flag = box.ast.enum_token != null }, .{ .optional = box.ast.arg },
                .{ .nodes = box.ast.members },
            });
        }
        if (tree.fullContainerField(node)) |fld| {
            const name = if (fld.ast.tuple_like) null else tree.tokenSlice(fld.ast.main_token);
            return self.writeRecord("container_field", &.{
                .{ .flag = fld.comptime_token != null }, .{ .flag = fld.ast.tuple_like },
                .{ .text = name },                       .{ .optional = fld.ast.type_expr },
                .{ .optional = fld.ast.align_expr },     .{ .optional = fld.ast.value_expr },
            });
        }
        if (tree.blockStatements(&node_buf, node)) |stmts| {
            const lbrace = tree.nodeMainToken(node);
            const label = if (tree.isTokenPrecededByTags(lbrace, &.{ .identifier, .colon }))
                tree.tokenSlice(lbrace - 2)
            else
                null;
            return self.writeRecord("block", &.{
                .{ .text = label },
                .{ .flag = tag == .block_semicolon or tag == .block_two_semicolon },
                .{ .nodes = stmts },
            });
        }

        // Every remaining Zig 0.17.0 Ast.Node.Tag is a binary `.node_and_node` node.
        const left, const right = tree.nodeData(node).node_and_node;
        return self.writeRecord(@tagName(tag), &.{ .{ .node = left }, .{ .node = right } });
    }
};
