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
    fn writeField(self: *CanonicalWriter, val: anytype) WriteError!void {
        const FieldType = @TypeOf(val);
        if (FieldType == bool) {
            try self.writer.writeAll(if (val) " true" else " false");
        } else if (FieldType == Ast.Node.Index) {
            try self.writeNodeSpaced(val);
        } else if (FieldType == Ast.Node.OptionalIndex) {
            if (val.unwrap()) |child|
                try self.writeNodeSpaced(child)
            else
                try self.writer.writeAll(" null");
        } else if (FieldType == []const Ast.Node.Index) {
            try self.writer.writeAll(" [");
            for (val) |child| try self.writeNodeSpaced(child);
            try self.writer.writeByte(']');
        } else if (FieldType == ?Ast.TokenIndex) {
            try self.writeCaptures(val);
        } else if (FieldType == []const u8 or FieldType == ?[]const u8) {
            try self.writeText(val);
        } else @compileError("unsupported canonical AST field type: " ++ @typeName(FieldType));
    }
    fn writeFields(self: *CanonicalWriter, fields: anytype) WriteError!void {
        inline for (fields) |val| try self.writeField(val);
    }
    fn writeRecord(self: *CanonicalWriter, name: []const u8, fields: anytype) WriteError!void {
        try self.writer.print("({s}", .{name});
        try self.writeFields(fields);
        try self.writer.writeByte(')');
    }
    fn writeTokenList(
        self: *CanonicalWriter,
        name: []const u8,
        start: Ast.TokenIndex,
        end: Ast.TokenIndex,
        only_ident: bool,
    ) std.Io.Writer.Error!void {
        try self.writer.print("({s} [", .{name});
        for (start..end) |tok_idx| {
            const idx: Ast.TokenIndex = @intCast(tok_idx);
            if (!only_ident or self.tree.tokenTag(idx) == .identifier)
                try self.writeText(self.tree.tokenSlice(idx));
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
        const data = tree.nodeData(node);
        switch (tag) {
            // Checked before full* accessors because some shared accessors cover rejected tags.
            .assign_destructure, .ptr_type_bit_range => return error.UnsupportedNodeTag,
            .anyframe_type, .anyframe_literal, .@"suspend" => return error.UnsupportedNodeTag,
            .@"resume", .@"nosuspend", .asm_simple => return error.UnsupportedNodeTag,
            .@"asm", .asm_output, .asm_input => return error.UnsupportedNodeTag,

            // Handled before fullContainerDecl and fullFnProto, which also accept them.
            .root => return self.writeRecord("root", .{tree.rootDecls()}),
            .fn_decl => return self.writeRecord("fn_decl", data.node_and_node),
            .for_range => return self.writeRecord("for_range", data.node_and_opt_node),
            .@"return" => return self.writeRecord("return", .{data.opt_node}),
            .unreachable_literal => return self.writer.writeAll("(unreachable)"),
            .test_decl => {
                const name_tok, const body = data.opt_token_and_node;
                const tok = name_tok.unwrap();
                return self.writeRecord("test_decl", .{
                    self.tokTag(tok), self.tokText(tok), body,
                });
            },
            .@"catch" => {
                const lhs, const rhs = data.node_and_node;
                const tok = tree.nodeMainToken(node);
                const cap: ?Ast.TokenIndex = if (tree.tokenTag(tok + 1) == .pipe) tok + 2 else null;
                return self.writeRecord("catch", .{ lhs, cap, rhs });
            },
            .field_access => {
                const base, const tok = data.node_and_token;
                return self.writeRecord("field_access", .{ base, tree.tokenSlice(tok) });
            },
            .unwrap_optional, .grouped_expression => {
                return self.writeRecord(@tagName(tag), .{data.node_and_token[0]});
            },
            .@"continue", .@"break" => {
                const tok, const val = data.opt_token_and_opt_node;
                return self.writeRecord(@tagName(tag), .{ self.tokText(tok.unwrap()), val });
            },
            .error_value => return self.writeRecord("error_value", .{
                tree.tokenSlice(tree.nodeMainToken(node) + 2),
            }),
            .error_set_decl => {
                const open_tok, const close_tok = data.token_and_token;
                return self.writeTokenList("error_set_decl", open_tok + 1, close_tok, true);
            },
            .multiline_string_literal => {
                const beg, const end = data.token_and_token;
                return self.writeTokenList("multiline_string_literal", beg, end + 1, false);
            },
            .char_literal, .number_literal, .identifier, .enum_literal, .string_literal => {
                const slice = tree.tokenSlice(tree.nodeMainToken(node));
                return self.writeRecord(@tagName(tag), .{slice});
            },
            .bool_not, .negation, .bit_not, .negation_wrap, .address_of, .@"try" => {
                return self.writeRecord(@tagName(tag), .{data.node});
            },
            .optional_type, .deref, .@"comptime", .@"defer", .@"errdefer" => {
                return self.writeRecord(@tagName(tag), .{data.node});
            },
            else => {},
        }

        var node_buf: [2]Ast.Node.Index = undefined;
        if (tree.fullVarDecl(node)) |decl| return self.writeRecord("var_decl", .{
            decl.visib_token != null,                decl.threadlocal_token != null,
            decl.comptime_token != null,             self.tokTag(decl.extern_export_token),
            self.tokText(decl.lib_name),             self.tokTag(decl.ast.mut_token),
            tree.tokenSlice(decl.ast.mut_token + 1), decl.ast.type_node,
            decl.ast.align_node,                     decl.ast.addrspace_node,
            decl.ast.section_node,                   decl.ast.init_node,
        });
        if (tree.fullArrayType(node)) |arr| return self.writeRecord("array_type", .{
            arr.ast.elem_count, arr.ast.sentinel, arr.ast.elem_type,
        });
        if (tree.fullPtrType(node)) |ptr| {
            try self.writer.print("(ptr_type {s}", .{@tagName(ptr.size)});
            try self.writePointerQualifiers(ptr);
            try self.writeFields(.{
                ptr.ast.sentinel, ptr.ast.align_node, ptr.ast.addrspace_node, ptr.ast.child_type,
            });
            return self.writer.writeByte(')');
        }
        if (tree.fullSlice(node)) |slc| return self.writeRecord("slice", .{
            slc.ast.sliced, slc.ast.start, slc.ast.end, slc.ast.sentinel,
        });
        if (tree.fullArrayInit(&node_buf, node)) |arr|
            return self.writeRecord("array_init", .{ arr.ast.type_expr, arr.ast.elements });
        if (tree.fullStructInit(&node_buf, node)) |struct_init| {
            try self.writer.writeAll("(struct_init");
            try self.writeField(struct_init.ast.type_expr);
            try self.writer.writeAll(" [");
            for (struct_init.ast.fields) |fld_node| {
                try self.writer.writeByte(' ');
                try self.writeRecord("field", .{
                    tree.tokenSlice(tree.firstToken(fld_node) - 2), fld_node,
                });
            }
            return self.writer.writeAll("])");
        }
        if (tree.fullCall(node_buf[0..1], node)) |call_info|
            return self.writeRecord("call", .{ call_info.ast.fn_expr, call_info.ast.params });
        if (tree.builtinCallParams(&node_buf, node)) |params| return self.writeRecord(
            "builtin_call",
            .{ tree.tokenSlice(tree.nodeMainToken(node)), params },
        );
        if (tree.fullSwitch(node)) |sw_info| return self.writeRecord("switch", .{
            self.tokText(sw_info.label_token), sw_info.ast.condition, sw_info.ast.cases,
        });
        if (tree.fullSwitchCase(node)) |case_info| return self.writeRecord("switch_case", .{
            case_info.inline_token != null, case_info.payload_token,
            case_info.ast.values,           case_info.ast.target_expr,
        });
        if (tree.fullWhile(node)) |whl| return self.writeRecord("while", .{
            whl.inline_token != null, self.tokText(whl.label_token),
            whl.payload_token,        self.tokText(whl.error_token),
            whl.ast.cond_expr,        whl.ast.cont_expr,
            whl.ast.then_expr,        whl.ast.else_expr,
        });
        if (tree.fullFor(node)) |for_info| return self.writeRecord("for", .{
            for_info.inline_token != null, self.tokText(for_info.label_token),
            for_info.ast.inputs,           @as(?Ast.TokenIndex, for_info.payload_token),
            for_info.ast.then_expr,        for_info.ast.else_expr,
        });
        if (tree.fullIf(node)) |if_info| return self.writeRecord("if", .{
            if_info.payload_token, self.tokText(if_info.error_token),
            if_info.ast.cond_expr, if_info.ast.then_expr,
            if_info.ast.else_expr,
        });
        if (tree.fullFnProto(node_buf[0..1], node)) |proto| {
            try self.writer.writeAll("(fn_proto");
            try self.writeFields(.{
                proto.visib_token != null,    self.tokTag(proto.extern_export_inline_token),
                self.tokText(proto.lib_name), self.tokText(proto.name_token),
            });
            try self.writer.writeAll(" [");
            var iter = proto.iterate(tree);
            while (iter.next()) |param_info| {
                try self.writer.writeByte(' ');
                try self.writeRecord("param", .{
                    self.tokTag(param_info.comptime_noalias),
                    self.tokText(param_info.name_token),
                    self.tokTag(param_info.anytype_ellipsis3),
                    Ast.Node.OptionalIndex.fromOptional(param_info.type_expr),
                });
            }
            try self.writer.writeByte(']');
            const ret_tok = if (proto.ast.return_type.unwrap()) |ret| tree.firstToken(ret) else 0;
            try self.writeFields(.{
                ret_tok > 0 and tree.tokenTag(ret_tok - 1) == .bang, proto.ast.align_expr,
                proto.ast.addrspace_expr,                            proto.ast.section_expr,
                proto.ast.callconv_expr,                             proto.ast.return_type,
            });
            return self.writer.writeByte(')');
        }
        if (tree.fullContainerDecl(&node_buf, node)) |box| {
            return self.writeRecord("container_decl", .{
                self.tokTag(box.ast.main_token), self.tokTag(box.layout_token),
                box.ast.enum_token != null,      box.ast.arg,
                box.ast.members,
            });
        }
        if (tree.fullContainerField(node)) |fld| return self.writeRecord("container_field", .{
            fld.comptime_token != null,
            fld.ast.tuple_like,
            if (fld.ast.tuple_like) @as(?[]const u8, null) else tree.tokenSlice(fld.ast.main_token),
            fld.ast.type_expr,
            fld.ast.align_expr,
            fld.ast.value_expr,
        });
        if (tree.blockStatements(&node_buf, node)) |stmts| {
            const lbrace = tree.nodeMainToken(node);
            const has_label = tree.isTokenPrecededByTags(lbrace, &.{ .identifier, .colon });
            const label: ?[]const u8 = if (has_label) tree.tokenSlice(lbrace - 2) else null;
            return self.writeRecord("block", .{
                label, tag == .block_semicolon or tag == .block_two_semicolon, stmts,
            });
        }

        // Every remaining Zig 0.17.0 Ast.Node.Tag is a binary `.node_and_node` node.
        return self.writeRecord(@tagName(tag), data.node_and_node);
    }
};
