//! Unified borrowed container description for `struct`, `union`, and `enum` types.
//!
//! `Container` models Zig's `container_decl*` and `tagged_union*` AST families
//! through a single descriptor with `kind` (struct layout/backing type, union
//! tag form, or enum backing type/exhaustiveness) and an ordered `members` slice
//! of fields, functions, and `const`/`var` declarations.
//!
//! ## Ownership
//!
//! Descriptions borrow their strings, member slices, expressions, and function
//! descriptions until emission finishes. No per-container `deinit` is needed.
//! Value literals such as `const status: Container = .{ .kind = .{ .@"enum" = .{} } };`
//! require no descriptor allocation; arena-backed descriptors can be constructed
//! via `arena.create(Container)` or `Builder`.
//!
//! ## Usage
//!
//! - `emitType` emits an anonymous container type expression without a semicolon
//!   or root registration.
//! - `emit` emits `[pub] const name = <type>;` and registers it at the file root.
//!
//! Nested types use `Expression.fromType(&nested_container)` inside a `.declaration`
//! member or field type. Function bodies reuse `Block`, not `Container.members`.
//!
//! ## Validation and errors
//!
//! `emit` and `emitType` validate the container descriptor via `descriptor_check.container`
//! before writing any tokens, reporting `ContainerError`:
//!
//! - `UnexpectedBackingType`: non-null `backing_type` on a non-`packed` struct.
//! - `MissingBackingType`: inferred enum with `non_exhaustive = true`, explicit
//!   field values, or a `_` field.
//! - `MissingFieldType`: struct or untagged union field with `type_expression == null`.
//! - `NonContiguousFields`: struct field appearing after a non-field member.
//! - `InvalidComptimeDeclaration` and `FunctionError`: invalid member declarations
//!   or method headers/parameters.
//!
//! ## Example
//!
//! Examples assume imports of `AstContext`, `Container`, and `FunctionDeclaration`,
//! an `allocator`, and a fresh `context` whose `.root` node is reserved.
//!
//! ```zig
//! const method: FunctionDeclaration = .{
//!     .return_type = .{ .identifier = "u32" },
//!     .body = .{ .statements = &.{.{ .return_value = .{ .integer_literal = "84" } }} },
//! };
//! const reading: Container = .{
//!     .kind = .{ .@"struct" = .{} },
//!     .members = &.{
//!         .{ .field = .{
//!             .name = "answer",
//!             .type_expression = .{ .identifier = "u32" },
//!             .value = .{ .integer_literal = "65" },
//!         } },
//!         .{ .function = .{
//!             .name = "answerFunc",
//!             .declaration = &method,
//!             .visibility = .public,
//!         } },
//!     },
//! };
//! try reading.emit(allocator, &context, "Reading", .public);
//! ```
//!
//! ## Expected output
//!
//! ```zig
//! pub const Reading = struct {
//!     answer: u32 = 65,
//!     pub fn answerFunc() u32 {
//!         return 84;
//!     }
//! };
//! ```

const std = @import("std");
const descriptor_check = @import("descriptor_check.zig");
const errors = @import("errors.zig");
const AstContext = @import("AstContext.zig");
const ChildNodes = @import("ChildNodes.zig");
const Declaration = @import("Declaration.zig");
const expr_mod = @import("Expression.zig");
const Expression = expr_mod.Expression;
const Field = @import("Field.zig");
const FunctionDeclaration = @import("FunctionDeclaration.zig");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const Visibility = Declaration.Visibility;
const Self = @This();

/// Container descriptor validation error set (`errors.ContainerError`).
pub const Error = errors.ContainerError;

/// Struct header layout. Zig checks whether the selected layout permits each field type.
pub const Layout = enum {
    /// `struct { ... }`, using Zig's automatic layout.
    automatic,
    /// `extern struct { ... }`, using the target's C ABI layout rules.
    @"extern",
    /// `packed struct { ... }` or `packed struct(T) { ... }` when `backing_type` is set.
    @"packed",
};

/// Header syntax for a `union` container.
pub const UnionTag = union(enum) {
    /// `union { ... }`, without a generated tag enum; every field requires `type_expression`.
    untagged,
    /// `union(enum) { ... }`, generating an enum tag with an inferred backing integer.
    inferred,
    /// `union(enum(T)) { ... }`, generating an enum tag with explicit integer backing `T`.
    backing_type: Expression,
    /// `union(Tag) { ... }`, using an existing enum type expression.
    enum_type: Expression,
};

/// Container kind and header configuration.
pub const Kind = union(enum) {
    /// `[extern|packed] struct[(T)] { ... }`.
    @"struct": struct {
        /// Struct memory layout, defaulting to `.automatic`.
        layout: Layout = .automatic,
        /// Optional backing integer type expression for `packed struct(T)`.
        backing_type: ?Expression = null,
    },
    /// `union`, `union(enum)`, `union(enum(T))`, or `union(Tag)`.
    @"union": UnionTag,
    /// `enum[(T)] { ... }`, with optional non-exhaustive `_,` catch-all.
    @"enum": struct {
        /// Optional explicit integer backing type expression (`enum(T)`).
        backing_type: ?Expression = null,
        /// Append a final `_,` catch-all; requires a non-null `backing_type`.
        non_exhaustive: bool = false,
    },
};

/// Named container member binding a declaration descriptor with its own visibility.
pub fn Named(comptime Decl: type) type {
    return struct {
        /// Complete identifier spelling; not escaped by the emitter.
        name: []const u8,
        /// Borrowed declaration description.
        declaration: Decl,
        /// Whether to prefix this member with `pub`, independently of the container.
        visibility: Visibility = .private,
    };
}

/// One borrowed member of a container namespace, emitted in source order.
pub const Member = union(enum) {
    /// A container field (struct field, union payload field, or enum tag).
    field: Field,
    /// A function in this namespace; an explicit self parameter makes a method.
    function: Named(*const FunctionDeclaration),
    /// A namespace `const`/`var` declaration, including nested type aliases.
    declaration: Named(Declaration),

    /// Emit a member and return its node without root registration.
    pub fn emit(
        member: Member,
        allocator: Allocator,
        context: *AstContext,
    ) errors.EmitError!Ast.Node.Index {
        return switch (member) {
            .field => |field| field.emit(allocator, context),
            inline .function, .declaration => |bind| bind.declaration.emitNode(
                allocator,
                context,
                bind.name,
                bind.visibility,
            ),
        };
    }
};

/// Container kind (`struct`, `union`, or `enum`) and header options.
kind: Kind,
/// Borrowed ordered members. For structs, all `.field` members must be contiguous.
members: []const Member = &.{},

/// Emit the anonymous container type expression and return its node index.
///
/// Validates the container descriptor via `descriptor_check.container` before
/// writing any tokens. No `const Name =`, semicolon, or root registration is emitted.
/// Allocation or child emission errors may leave partial output.
pub fn emitType(
    self: *const Self,
    allocator: Allocator,
    context: *AstContext,
) errors.EmitError!Ast.Node.Index {
    try descriptor_check.container(self.*, descriptor_check.fast_sink);
    const emit_ctx = context.emitter(allocator);
    var argument_node: ?Ast.Node.Index = null;
    var is_tagged_union = false;
    var non_exhaustive = false;

    const main_token = switch (self.kind) {
        .@"struct" => |info| struct_blk: {
            if (info.layout == .@"extern") try emit_ctx.syntax(.keyword_extern);
            if (info.layout == .@"packed") try emit_ctx.syntax(.keyword_packed);
            const struct_token = try emit_ctx.token(.keyword_struct, null);
            argument_node = (try expr_mod.emitOpt(emit_ctx, info.backing_type, .{
                .prefix = &.{.l_paren},
                .suffix = &.{.r_paren},
                .min_prec = .type_prefix,
            })).unwrap();
            break :struct_blk struct_token;
        },
        .@"union" => |tag| union_blk: {
            const union_token = try emit_ctx.token(.keyword_union, null);
            switch (tag) {
                .untagged => {},
                .inferred => {
                    try emit_ctx.syntaxList(&.{ .l_paren, .keyword_enum, .r_paren });
                    is_tagged_union = true;
                },
                .backing_type => |type_expr| {
                    try emit_ctx.syntaxList(&.{ .l_paren, .keyword_enum, .l_paren });
                    argument_node = try type_expr.emit(allocator, context);
                    try emit_ctx.syntaxList(&.{ .r_paren, .r_paren });
                    is_tagged_union = true;
                },
                .enum_type => |type_expr| {
                    try emit_ctx.syntax(.l_paren);
                    const needs_parens = type_expr == .type_description or
                        type_expr == .container or
                        type_expr == .function_type;
                    const arg = if (needs_parens)
                        Expression{ .grouped = &type_expr }
                    else
                        type_expr;
                    argument_node = try arg.emit(allocator, context);
                    try emit_ctx.syntax(.r_paren);
                },
            }
            break :union_blk union_token;
        },
        .@"enum" => |info| enum_blk: {
            const enum_token = try emit_ctx.token(.keyword_enum, null);
            argument_node = (try expr_mod.emitOpt(emit_ctx, info.backing_type, .{
                .prefix = &.{.l_paren},
                .suffix = &.{.r_paren},
                .min_prec = .type_prefix,
            })).unwrap();
            non_exhaustive = info.non_exhaustive;
            break :enum_blk enum_token;
        },
    };

    const member_count = self.members.len + @intFromBool(non_exhaustive);
    const trailing_separator = non_exhaustive or (self.members.len != 0 and
        switch (self.members[self.members.len - 1]) {
            .field, .declaration => true,
            .function => |func| func.declaration.modifier == .@"extern",
        });
    const trailing_offset: usize = @intFromBool(trailing_separator);
    var children = try ChildNodes.init(allocator, context, member_count, 0);

    try emit_ctx.syntax(.l_brace);
    for (self.members) |member| {
        children.appendAssumeCapacity(context, try member.emit(allocator, context));
    }
    if (non_exhaustive) {
        children.appendAssumeCapacity(context, try (Field{ .name = "_" }).emit(allocator, context));
    }
    try emit_ctx.syntax(.r_brace);

    const family: [5]Ast.Node.Tag = if (is_tagged_union) .{
        .tagged_union,                   .tagged_union_trailing, .tagged_union_enum_tag,
        .tagged_union_enum_tag_trailing, .tagged_union_two,
    } else .{
        .container_decl,              .container_decl_trailing, .container_decl_arg,
        .container_decl_arg_trailing, .container_decl_two,
    };

    if (argument_node == null and member_count == 0) {
        return emit_ctx.addNode(family[4], main_token, .{
            .opt_node_and_opt_node = .{ .none, .none },
        });
    }
    if (argument_node) |arg| {
        const range_index = try children.appendRange(allocator, context);
        return emit_ctx.addNode(family[2 + trailing_offset], main_token, .{
            .node_and_extra = .{ arg, range_index },
        });
    }
    return emit_ctx.addNode(family[trailing_offset], main_token, .{
        .extra_range = children.range,
    });
}

/// Emit `[pub] const name = <container>;` and register its root declaration.
///
/// Validates the container descriptor before writing the declaration prefix.
/// `name` must be a complete Zig identifier spelling; reserve `.root` before use.
pub fn emit(
    self: *const Self,
    allocator: Allocator,
    context: *AstContext,
    name: []const u8,
    visibility: Visibility,
) errors.EmitError!void {
    try descriptor_check.container(self.*, descriptor_check.fast_sink);
    return Declaration.emitRootType(allocator, context, self, name, visibility);
}
