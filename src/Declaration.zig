//! A borrowed description of a named `const` or `var` with an initializer.
//!
//! - For a type alias, put a type expression in `value`: `const Bytes = []const u8;`.
//! - For a typed value, put its annotation in `type_expression` and its initializer
//!   in `value`: `var counter: u32 = 0;`.
//!
//! Use `Field` for a container field such as `counter: u32 = 0,`. A declaration
//! always requires an initializer; its name and visibility are supplied at emission,
//! so the same description can be emitted with different names.
//!
//! ## Ownership and errors
//!
//! Descriptions borrow their strings and child descriptions until emission ends.
//! Emission copies spellings into an `AstContext` and allocates its nodes with the
//! supplied allocator. This descriptor owns no allocations and needs no `deinit`.
//!
//! Allocating emitters may leave partial syntax on failure; discard that output.
//! Spellings and semantic validity remain the caller's responsibility.
//!
//! ## Usage
//!
//! Import this struct with `const Declaration = @import("zast").Declaration;`.
//! Its example also uses `const Expression = @import("zast").Expression;`.
//! Examples assume `AstContext = @import("zast").AstContext`, an `allocator`, and
//! `var context: AstContext = .{};` with node zero reserved as `.root`.
//! `AstContext` contains a complete example of finalizing and rendering it.
//!
//! ## Example
//!
//! ```zig
//! const counter: Declaration = .{
//!     .kind = .variable,
//!     .type_expression = .{ .identifier = "u32" },
//!     .value = .{ .integer_literal = "0" },
//! };
//! try context.emitDecl(allocator, counter, "counter", .private);
//!
//! const byte_type: Expression = .{ .identifier = "u8" };
//! const bytes_alias: Declaration = .{
//!     .value = .{ .pointer_type = .{
//!         .kind = .{ .slice = null },
//!         .child_type = &byte_type,
//!         .is_const = true,
//!     } },
//! };
//! try context.emitDecl(allocator, bytes_alias, "Bytes", .public);
//! ```
//!
//! ## Expected output
//!
//! Formatted declarations:
//!
//! ```zig
//! var counter: u32 = 0;
//! pub const Bytes = []const u8;
//! ```

const std = @import("std");
const descriptor_check = @import("descriptor_check.zig");
const errors = @import("errors.zig");
const AstContext = @import("AstContext.zig");
const Block = @import("Block.zig");
const expr_mod = @import("Expression.zig");
const Expression = expr_mod.Expression;
/// Standard AST node and token definitions used by this emitter.
const Ast = std.zig.Ast;
/// This file is the component struct; descriptions own no allocations.
const Self = @This();

/// Declaration descriptor validation error set (`errors.DeclarationError`).
pub const Error = errors.DeclarationError;

/// Visibility of a named declaration. This controls its optional `pub` token.
pub const Visibility = enum {
    /// Omit `pub` on a `const`, `var`, or function declaration.
    private,
    /// Include `pub` on a `const`, `var`, or function declaration.
    public,
};

/// Global linkage modifier for a `const` or `var` declaration (`export` or `extern ["lib"]`).
pub const Modifier = union(enum) {
    /// Ordinary declaration without `export` or `extern`.
    none,
    /// Emit `export` before `const`/`var`; requires an initializer.
    @"export",
    /// Emit `extern` (optionally followed by a quoted library string literal);
    /// requires a non-null `type_expression` and `value == null`.
    @"extern": ?[]const u8,
};

/// A borrowed `test` block declaration (`test { ... }`, `test "name" { ... }`, or `test T { ... }`)
pub const Test = struct {
    /// Optional name following the `test` keyword.
    pub const Name = union(enum) {
        /// Unnamed `test { ... }`.
        none,
        /// String-named `test "description" { ... }` (complete quoted Zig string literal).
        string: []const u8,
        /// Identifier-named `test DeclName { ... }` (complete Zig identifier spelling).
        identifier: []const u8,
    };

    /// Optional test name (defaulting to `.none` for `test { ... }`).
    name: Name = .none,
    /// Borrowed statement block; must be unlabeled (`body.label == null`).
    body: Block = .{},

    /// Emit `test [name] { ... }` and return its `.test_decl` node without root registration.
    pub fn emitNode(self: Test, out: AstContext.Emitter) errors.EmitError!Ast.Node.Index {
        try descriptor_check.testDeclaration(self, descriptor_check.fast_sink);
        const test_tok = try out.token(.keyword_test, null);
        const name_tok: Ast.OptionalTokenIndex = switch (self.name) {
            .none => .none,
            .string => |text| .fromToken(try out.token(.string_literal, text)),
            .identifier => |ident| .fromToken(try out.token(.identifier, ident)),
        };
        const body_node = try self.body.emit(out);
        return out.addNode(.test_decl, test_tok, .{
            .opt_token_and_node = .{ name_tok, body_node },
        });
    }

    /// Emit `test [name] { ... }` and register its `.test_decl` node at file root.
    pub fn emitRoot(self: Test, out: AstContext.Emitter) errors.EmitError!void {
        try out.addDeclaration(try self.emitNode(out));
    }
};

/// Optional `///` doc-comment text (without leading `///`), emitted before root/container decls.
doc_comment: ?[]const u8 = null,
/// `.constant` writes `const`; `.variable` writes `var` for a mutable binding.
kind: enum {
    /// An immutable `const` binding, including a type alias.
    constant,
    /// A reassignable `var` binding.
    variable,
} = .constant,
/// Optional global linkage modifier (`export` or `extern ["lib"]`); rejected on local bindings.
modifier: Modifier = .none,
/// When `true`, emit `threadlocal` before `var` (global `.variable` bindings only).
is_threadlocal: bool = false,
/// When `true`, emit `comptime var` (only valid on private local `.variable`
/// bindings inside a `Block`; rejected on `.constant`, `.public`, or root/container
/// declarations with `error.InvalidComptimeDeclaration`).
is_comptime: bool = false,
/// Optional `: T` annotation. Required for `.@"extern"`; null lets Zig infer the type.
type_expression: ?Expression = null,
/// Optional `align(expr)` clause emitted after `: T`.
alignment: ?Expression = null,
/// Optional `addrspace(expr)` clause (global declarations only).
@"addrspace": ?Expression = null,
/// Optional `linksection(expr)` clause (global declarations only).
@"linksection": ?Expression = null,
/// Initializer after `=`; required unless `modifier == .@"extern"` (which requires `null`).
value: ?Expression = null,

/// Emit `[pub] [modifier] [threadlocal] const/var name[: T] [clauses] [= value];` at root.
///
/// Prefer `AstContext.emitChecked` or `AstContext.emitDecl`. `name` must
/// already be a valid identifier spelling; it is not escaped. Reserve the
/// context's root first and finalize its declaration range before rendering.
pub fn emitRoot(
    declaration: Self,
    out: AstContext.Emitter,
    name: []const u8,
    visibility: Visibility,
) errors.EmitError!void {
    const node = try declaration.emitNode(out, name, visibility);
    try out.addDeclaration(node);
}

/// Emit a container/global declaration and return its node without registering it at root.
///
/// Prefer `AstContext.emitMember`. Validates global declaration rules before writing tokens.
pub fn emitNode(
    declaration: Self,
    out: AstContext.Emitter,
    name: []const u8,
    visibility: Visibility,
) errors.EmitError!Ast.Node.Index {
    try descriptor_check.declaration(declaration, false, visibility, descriptor_check.fast_sink);
    return emitBinding(out, name, visibility, declaration, declaration.value);
}

/// Emit a local block declaration and return its node without registering it at root.
///
/// Used by `Block.Statement.declaration`; validates local declaration rules before writing tokens.
pub fn emitLocal(
    declaration: Self,
    out: AstContext.Emitter,
    name: []const u8,
    visibility: Visibility,
) errors.EmitError!Ast.Node.Index {
    try descriptor_check.declaration(declaration, true, visibility, descriptor_check.fast_sink);
    return emitBinding(out, name, visibility, declaration, declaration.value);
}

/// Package-internal helper used by `AstContext.emitDecl` to emit
/// `[pub] const name = type;` and register it at root.
pub fn emitRootType(
    out: AstContext.Emitter,
    type_description: anytype,
    name: []const u8,
    visibility: Visibility,
) !void {
    const default_header: Self = .{};
    const node = try emitBinding(out, name, visibility, default_header, type_description);
    try out.addDeclaration(node);
}

fn emitBinding(
    out: AstContext.Emitter,
    name: []const u8,
    visibility: Visibility,
    header: Self,
    value_emitter: anytype,
) !Ast.Node.Index {
    try out.docComment(.doc_comment, header.doc_comment);
    if (visibility == .public) try out.syntax(.keyword_pub);
    switch (header.modifier) {
        .none => {},
        .@"export" => try out.syntax(.keyword_export),
        .@"extern" => |maybe_lib| {
            try out.syntax(.keyword_extern);
            if (maybe_lib) |lib| _ = try out.token(.string_literal, lib);
        },
    }
    if (header.is_threadlocal) try out.syntax(.keyword_threadlocal);
    if (header.is_comptime) try out.syntax(.keyword_comptime);
    const keyword: std.zig.Token.Tag = if (header.kind == .variable)
        .keyword_var
    else
        .keyword_const;
    const decl_token = try out.token(keyword, null);
    _ = try out.token(.identifier, name);
    const type_node = try expr_mod.emitOpt(out, header.type_expression, .{
        .prefix = &.{.colon},
        .min_prec = .type_prefix,
    });
    const align_node = try expr_mod.emitClause(out, header.alignment, .keyword_align);
    const addrspace_node = try expr_mod.emitClause(out, header.@"addrspace", .keyword_addrspace);
    const section_node = try expr_mod.emitClause(out, header.@"linksection", .keyword_linksection);
    const init_node: Ast.Node.OptionalIndex = if (@TypeOf(value_emitter) == ?Expression)
        try expr_mod.emitOpt(out, value_emitter, .{ .prefix = &.{.equal} })
    else type_val_blk: {
        try out.syntax(.equal);
        break :type_val_blk (try value_emitter.emitType(out)).toOptional();
    };
    try out.syntax(.semicolon);
    if (addrspace_node != .none or section_node != .none) {
        const extra = try out.addExtraStruct(Ast.Node.GlobalVarDecl{
            .type_node = type_node,
            .align_node = align_node,
            .addrspace_node = addrspace_node,
            .section_node = section_node,
        });
        return out.addNode(.global_var_decl, decl_token, .{
            .extra_and_opt_node = .{ extra, init_node },
        });
    }
    if (align_node == .none) {
        return out.addNode(.simple_var_decl, decl_token, .{
            .opt_node_and_opt_node = .{ type_node, init_node },
        });
    }
    if (type_node == .none) {
        return out.addNode(.aligned_var_decl, decl_token, .{
            .node_and_opt_node = .{ align_node.unwrap().?, init_node },
        });
    }
    const extra = try out.addExtraStruct(Ast.Node.LocalVarDecl{
        .type_node = type_node.unwrap().?,
        .align_node = align_node.unwrap().?,
    });
    return out.addNode(.local_var_decl, decl_token, .{
        .extra_and_opt_node = .{ extra, init_node },
    });
}
