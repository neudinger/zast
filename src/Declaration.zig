//! A borrowed description of a named `const`/`var` declaration, local binding,
//! or `test` block.
//!
//! - For a type alias, put a type expression in `value`: `const Bytes = []const u8;`.
//! - For a typed value, put its annotation in `type_expression` and its initializer
//!   in `value`: `var counter: u32 = 0;`.
//! - For a global declaration with qualifiers, attach `[/// doc]` (`doc_comment`),
//!   `export` or `extern ["lib"]` (`modifier`), `threadlocal` (`is_threadlocal`),
//!   and `align(...)` / `addrspace(...)` / `linksection(...)` clauses.
//! - For a local binding inside a `Block` (`[comptime] const|var name[: T] [align(expr)] = val;`),
//!   use `Declaration.Local`, which omits global-only qualifiers at compile time.
//! - For a `test` block (`test { ... }`, `test "name" { ... }`, or `test Decl { ... }`),
//!   use `Declaration.Test`.
//!
//! Use `Field` for a container field such as `counter: u32 = 0,`. A global
//! declaration requires an initializer `value` unless `modifier == .@"extern"`
//! (which omits `= value` and requires `type_expression`). Its `Target` (`name`
//! and `visibility`) is supplied at emission, so the same description can be reused.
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
//! a context initialized with `AstContext.init(allocator)`.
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
//! try context.emitChecked(allocator, counter, "counter", .private);
//!
//! const byte_type: Expression = .{ .identifier = "u8" };
//! const byte_slice: Expression.PointerType = .{
//!     .kind = .{ .slice = null },
//!     .child_type = &byte_type,
//!     .is_const = true,
//! };
//! const bytes_alias: Declaration = .{ .value = .{ .pointer_type = &byte_slice } };
//! try context.emitChecked(allocator, bytes_alias, "Bytes", .public);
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
const Ast = std.zig.Ast;
const Emitter = AstContext.Emitter;
const NodeIndex = Ast.Node.Index;
const OptNode = Ast.Node.OptionalIndex;
const TokenTag = std.zig.Token.Tag;
const Self = @This();

/// Declaration descriptor validation error set (`errors.DescriptorError`).
pub const Error = errors.DescriptorError;

/// Declaration mutability shared by global `Declaration` and local `Declaration.Local`.
pub const Kind = enum {
    /// An immutable `const` binding, including a type alias.
    constant,
    /// A reassignable `var` binding.
    variable,
};

/// Visibility of a named declaration. This controls its optional `pub` token.
pub const Visibility = enum {
    /// Omit `pub` on a `const`, `var`, or function declaration.
    private,
    /// Include `pub` on a `const`, `var`, or function declaration.
    public,
};

/// Emission target binding a global `Declaration` or `FunctionDeclaration` to a
/// name and visibility.
pub const Target = struct {
    /// Complete Zig identifier spelling; copied without escaping.
    name: []const u8,
    /// Whether to emit `pub`, defaulting to `.private`.
    visibility: Visibility = .private,
};

/// A compact borrowed local `const`/`var` declaration inside a `Block`.
///
/// Represents only legal local-binding fields (`name`, `kind`, `is_comptime`,
/// `type_expression`, `alignment`, and `value`) so global-only qualifiers
/// (`pub`, `export`, `extern`, `threadlocal`, `addrspace`, `linksection`, and
/// `doc_comment`) are unrepresentable at compile time and `Block.Statement`
/// stays compact (`@sizeOf(Declaration.Local) <= 48` bytes on 64-bit).
pub const Local = struct {
    /// Complete Zig identifier spelling for the local binding; copied without escaping.
    name: []const u8,
    /// `.constant` writes `const`; `.variable` writes `var` for a mutable binding.
    kind: Kind = .constant,
    /// When `true`, emit `comptime var` (valid only when `kind == .variable`;
    /// rejected on `.constant` with `error.InvalidComptimeDeclaration`).
    is_comptime: bool = false,
    /// Optional borrowed `: T` annotation; `null` lets Zig infer the type.
    type_expression: ?*const Expression = null,
    /// Optional borrowed `align(expr)` clause emitted after `: T`.
    alignment: ?*const Expression = null,
    /// Borrowed initializer after `=`; required for every local binding (`null`
    /// returns `error.InvalidDeclaration`).
    value: ?*const Expression = null,

    /// Emit `[comptime] const|var name[: T] [align(expr)] = val;` and return its node.
    ///
    /// Prefer `Block.Statement.declaration` or `AstContext.emitChild(.node, ...)`.
    /// Validates `is_comptime` and required initializer before writing any tokens;
    /// `name` must already be a complete Zig identifier spelling and is not escaped.
    ///
    /// ### Errors
    ///
    /// Returns `InvalidComptimeDeclaration` when `is_comptime` is set on a `.constant`,
    /// or `InvalidDeclaration` when `value == null`, before writing tokens. Allocation,
    /// context, and child emission errors propagate and may leave partial output.
    pub fn emit(local: Local, out: Emitter) errors.EmitError!NodeIndex {
        try descriptor_check.localDeclaration(local, null);
        if (local.is_comptime) try out.syntax(.keyword_comptime);
        return emitVarDecl(out, local.name, local);
    }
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

/// A borrowed `test` block declaration (`test { ... }`, `test "name" { ... }`, or `test T { ... }`).
pub const Test = struct {
    /// Optional name following the `test` keyword.
    pub const Name = union(enum) {
        /// Unnamed `test { ... }`.
        none,
        /// String-named `test "description" { ... }` (complete non-empty, NUL-free quoted
        /// Zig string literal).
        string: []const u8,
        /// Identifier-named `test DeclName { ... }` (complete Zig binding identifier;
        /// unescaped `_` and primitives such as `u32` are rejected).
        identifier: []const u8,
    };

    /// Optional test name (defaulting to `.none` for `test { ... }`).
    name: Name = .none,
    /// Borrowed statement block; must be unlabeled (`body.label == null`).
    body: Block = .{},

    /// Emit `test [name] { ... }` and return its `.test_decl` node without root registration.
    ///
    /// Prefer `AstContext.emitRoot(.@"test", ...)` for root tests or
    /// `AstContext.emitChild(.node, ...)` / `Container.Member.@"test"` for members.
    /// Rejects labeled `body` with `error.InvalidDeclaration` before writing tokens.
    pub fn emit(self: Test, out: Emitter) errors.EmitError!NodeIndex {
        try descriptor_check.testDeclaration(self, null);
        const test_tok = try out.token(.keyword_test, null);
        const name_tok: Ast.OptionalTokenIndex = switch (self.name) {
            .none => .none,
            .string => |text| .fromToken(try out.token(.string_literal, text)),
            .identifier => |ident| .fromToken(try out.token(.identifier, ident)),
        };
        const block = try self.body.emit(out);
        return out.addNode(.test_decl, test_tok, .{ .opt_token_and_node = .{ name_tok, block } });
    }
};

/// Optional `///` doc-comment text (without leading `///`), emitted before global declarations.
doc_comment: ?[]const u8 = null,
/// `.constant` writes `const`; `.variable` writes `var` for a mutable binding.
kind: Kind = .constant,
/// Optional global linkage modifier (`export` or `extern ["lib"]`).
modifier: Modifier = .none,
/// When `true`, emit `threadlocal` before `var` (global `.variable` bindings only).
is_threadlocal: bool = false,
/// Optional `: T` annotation. Required for `.@"extern"`; null lets Zig infer the type.
type_expression: ?Expression = null,
/// Optional borrowed `align(expr)` clause emitted after `: T`.
alignment: ?*const Expression = null,
/// Optional borrowed `addrspace(expr)` clause emitted after `align(...)`.
@"addrspace": ?*const Expression = null,
/// Optional borrowed `linksection(expr)` clause emitted after `addrspace(...)`.
@"linksection": ?*const Expression = null,
/// Initializer after `=`; required unless `modifier == .@"extern"` (which requires `null`).
value: ?Expression = null,

comptime {
    if (@sizeOf(usize) == 8) std.debug.assert(@sizeOf(Self) <= 168 and @sizeOf(Local) <= 48);
}

/// Emit shared `[/// doc] [pub] [modifier]` prefix tokens for `Declaration` and
/// `FunctionDeclaration`.
pub fn emitPrefix(
    out: Emitter,
    doc_comment: ?[]const u8,
    visibility: Visibility,
    modifier: anytype,
) errors.EmitError!void {
    try out.docComment(.doc_comment, doc_comment);
    if (visibility == .public) try out.syntax(.keyword_pub);
    switch (modifier) {
        .none => {},
        .@"extern" => |maybe_lib| {
            try out.syntax(.keyword_extern);
            if (maybe_lib) |lib| _ = try out.token(.string_literal, lib);
        },
        inline else => |_, tag| try out.syntax(@field(TokenTag, "keyword_" ++ @tagName(tag))),
    }
}

fn emitVarDecl(out: Emitter, name: []const u8, decl: anytype) errors.EmitError!NodeIndex {
    const is_decl = @TypeOf(decl) == Self;
    const keyword: TokenTag = if (decl.kind == .variable) .keyword_var else .keyword_const;
    const decl_token = try out.token(keyword, null);
    _ = try out.token(.identifier, name);
    const addr: ?*const Expression = if (is_decl) decl.@"addrspace" else null;
    const sect: ?*const Expression = if (is_decl) decl.@"linksection" else null;
    const clauses = [4]OptNode{
        try expr_mod.emitOpt(out, decl.type_expression, .{
            .prefix = &.{.colon},
            .min_prec = .type_prefix,
        }),
        try expr_mod.emitClause(out, decl.alignment, .keyword_align),
        try expr_mod.emitClause(out, addr, .keyword_addrspace),
        try expr_mod.emitClause(out, sect, .keyword_linksection),
    };
    const init_node = try expr_mod.emitOpt(out, decl.value, .{ .prefix = &.{.equal} });
    try out.syntax(.semicolon);

    const is_global = clauses[2] != .none or clauses[3] != .none;
    if (!is_global and clauses[1] == .none) return out.addNode(.simple_var_decl, decl_token, .{
        .opt_node_and_opt_node = .{ clauses[0], init_node },
    });
    if (!is_global and clauses[0] == .none) return out.addNode(.aligned_var_decl, decl_token, .{
        .node_and_opt_node = .{ clauses[1].unwrap().?, init_node },
    });
    const words: [4]u32 = @bitCast(clauses);
    const extra = try out.addExtra(words[0..if (is_global) 4 else 2]);
    const tag: Ast.Node.Tag = if (is_global) .global_var_decl else .local_var_decl;
    return out.addNode(tag, decl_token, .{ .extra_and_opt_node = .{ extra, init_node } });
}

/// Emit `[/// doc] [pub] [modifier] [threadlocal] const/var name[: T] [clauses] [= val];`
/// and return its declaration node without root registration.
///
/// Prefer `AstContext.emitChecked` / `AstContext.emitRoot(.decl, ...)` for root
/// declarations and `AstContext.emitChild(.member, ...)` for container members;
/// use `Declaration.Local` inside `Block.Statement.declaration` for local bindings.
/// Validates global declaration rules before writing any tokens; `target.name`
/// must already be a complete Zig identifier spelling and is not escaped.
///
/// ### Errors
///
/// Returns `InvalidDeclaration` before writing tokens when qualifiers, clauses,
/// or initializer presence violate global declaration rules. Allocation,
/// context, and child emission errors propagate and may leave partial output.
pub fn emit(header: Self, out: Emitter, target: Target) errors.EmitError!NodeIndex {
    try descriptor_check.declaration(header, null);
    try emitPrefix(out, header.doc_comment, target.visibility, header.modifier);
    if (header.is_threadlocal) try out.syntax(.keyword_threadlocal);
    return emitVarDecl(out, target.name, header);
}
