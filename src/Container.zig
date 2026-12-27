//! Unified borrowed container description for `struct`, `union`, and `enum` types.
//!
//! `Container` models Zig's `container_decl*` and `tagged_union*` AST families
//! through a single descriptor with `kind` (struct layout/backing type, union
//! tag form, or enum backing type/exhaustiveness) and an ordered `members` slice
//! of fields, functions, `const`/`var` declarations, and `test` blocks (`.@"test"`).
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
//! - `AstContext.emitChecked` / `AstContext.emitRoot(.decl, ...)` emit
//!   `[pub] const name = <type>;` and register it at the file root.
//! - `AstContext.emitChild(.type_expr, ...)` emits an anonymous container type
//!   expression without a semicolon or root registration.
//!
//! Nested types use `Expression{ .container = &nested_container }` or
//! `Expression.fromType(&nested_container)` inside a `.declaration` member or
//! field type. Function bodies reuse `Block`, not `Container.members`.
//!
//! ## Validation and errors
//!
//! Emission validates the container descriptor via `descriptor_check.container`
//! before writing any tokens, reporting `DescriptorError`:
//!
//! - `UnexpectedBackingType`: non-null `backing_type` on a non-`packed` struct.
//! - `MissingBackingType`: inferred enum with `non_exhaustive = true`, explicit
//!   field values, or a `_` field.
//! - `MissingFieldType`: struct or untagged union field with `type_expression == null`.
//! - `InvalidFieldQualifier`: `is_comptime` outside an automatic `struct` or without
//!   a default `value`, `alignment` on an `enum`, `packed struct`, or untyped field,
//!   a value on an enum `_` wildcard, or a field value on a union other than
//!   `union(enum(T))`.
//! - `NonContiguousFields`: field appearing after a non-field member in any
//!   `struct`, `union`, or `enum` container (including `non_exhaustive = true` enums
//!   with non-field members after fields).
//! - `InvalidDeclaration`, `InvalidFunctionModifier`, `UnexpectedFunctionBody`,
//!   `MissingParameterName`: invalid member declarations, misplaced or duplicate enum
//!   `_` wildcards, nested `test` blocks, or method headers/parameters.
//!
//! ## Example
//!
//! Examples assume imports of `AstContext`, `Container`, `Expression`, and
//! `FunctionDeclaration`, an `allocator`, and a fresh context initialized via
//! `AstContext.init(allocator)`.
//!
//! ```zig
//! const answer_val: Expression = .{ .integer_literal = "84" };
//! const method: FunctionDeclaration = .{
//!     .return_type = .{ .identifier = "u32" },
//!     .body = .{ .statements = &.{.{ .expression = .{ .@"return" = &answer_val } }} },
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
//! try context.emitChecked(allocator, reading, "Reading", .public);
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
const Field = @import("Field.zig");
const FunctionDeclaration = @import("FunctionDeclaration.zig");
const Ast = std.zig.Ast;
const Expression = expr_mod.Expression;
const Emitter = AstContext.Emitter;
const TokenTag = std.zig.Token.Tag;

/// Container descriptor validation error set (`errors.DescriptorError`).
pub const Error = errors.DescriptorError;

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
        visibility: Declaration.Visibility = .private,
    };
}

/// One borrowed member of a container namespace, emitted in source order.
pub const Member = union(enum) {
    /// A container field (struct field, union payload field, or enum tag).
    field: Field,
    /// A function in this namespace; an explicit self parameter makes a method.
    function: Named(*const FunctionDeclaration),
    /// A borrowed namespace `const`/`var` declaration, including nested type aliases.
    declaration: Named(*const Declaration),
    /// A nested `test` block inside this container.
    @"test": Declaration.Test,

    comptime {
        if (@sizeOf(usize) == 8) std.debug.assert(@sizeOf(Member) <= 160);
    }

    /// Public namespace declaration member borrowing `decl` (`pub const` by default, or any
    /// public `Declaration` such as `pub var` / `pub export`).
    pub fn pubConst(name: []const u8, decl: *const Declaration) Member {
        return .{ .declaration = .{
            .name = name,
            .declaration = decl,
            .visibility = .public,
        } };
    }

    /// Emit a member and return its node without root registration.
    pub fn emit(member: Member, out: Emitter) errors.EmitError!Ast.Node.Index {
        return switch (member) {
            .field => |field| field.emit(out),
            .@"test" => |item| item.emit(out),
            inline .function, .declaration => |bind| bind.declaration.emit(out, .{
                .name = bind.name,
                .visibility = bind.visibility,
            }),
        };
    }
};

/// Optional `//!` container doc-comment text (without leading `//!`), emitted inside `{`.
doc_comment: ?[]const u8 = null,
/// Container kind (`struct`, `union`, or `enum`) and header options.
kind: Kind,
/// Borrowed ordered members. Across `struct`, `union`, and `enum` containers,
/// all `.field` members must form one contiguous group.
members: []const Member = &.{},

/// Emit the anonymous container type expression and return its node index.
///
/// Prefer `AstContext.emitChild` with `.type_expr`. Validates the container
/// descriptor via `descriptor_check.container` before writing any tokens. No
/// `const Name =`, semicolon, or root registration is emitted. Allocation or
/// child emission errors may leave partial output.
pub fn emitType(self: *const @This(), out: Emitter) errors.EmitError!Ast.Node.Index {
    try descriptor_check.container(self.*, false, null);
    const is_tagged_union = self.kind == .@"union" and
        (self.kind.@"union" == .inferred or self.kind.@"union" == .backing_type);
    const non_exhaustive = self.kind == .@"enum" and self.kind.@"enum".non_exhaustive;
    var argument_node: ?Ast.Node.Index = null;

    const main_token = switch (self.kind) {
        inline .@"struct", .@"enum" => |info, tag| header_blk: {
            if (tag == .@"struct" and info.layout != .automatic) try out.syntax(
                if (info.layout == .@"extern") .keyword_extern else .keyword_packed,
            );
            const keyword = try out.token(@field(TokenTag, "keyword_" ++ @tagName(tag)), null);
            argument_node = (try expr_mod.emitOpt(out, info.backing_type, .{
                .prefix = &.{.l_paren},
                .suffix = &.{.r_paren},
            })).unwrap();
            break :header_blk keyword;
        },
        .@"union" => |tag| union_blk: {
            const keyword = try out.token(.keyword_union, null);
            switch (tag) {
                .untagged => {},
                .inferred => try out.syntaxList(&.{ .l_paren, .keyword_enum, .r_paren }),
                .backing_type => |type_expr| {
                    try out.syntaxList(&.{ .l_paren, .keyword_enum, .l_paren });
                    argument_node = try expr_mod.emit(type_expr, out);
                    try out.syntaxList(&.{ .r_paren, .r_paren });
                },
                .enum_type => |type_expr| {
                    const grouped = type_expr == .type_description or
                        type_expr == .container or type_expr == .function_type;
                    try out.syntax(.l_paren);
                    argument_node = try expr_mod.emitGroupedIf(type_expr, out, grouped);
                    try out.syntax(.r_paren);
                },
            }
            break :union_blk keyword;
        },
    };

    const member_count = self.members.len + @intFromBool(non_exhaustive);
    var children = try ChildNodes.init(out, member_count, 0);

    try out.syntax(.l_brace);
    try out.docComment(.container_doc_comment, self.doc_comment);
    for (self.members) |member| children.appendAssumeCapacity(out, try member.emit(out));
    if (non_exhaustive) children.appendAssumeCapacity(out, try (Field{ .name = "_" }).emit(out));
    const last = out.lastTokenTag();
    const trailing: usize = @intFromBool(last == .comma or last == .semicolon);
    try out.syntax(.r_brace);

    const family: [5]Ast.Node.Tag = if (is_tagged_union) .{
        .tagged_union,                   .tagged_union_trailing, .tagged_union_enum_tag,
        .tagged_union_enum_tag_trailing, .tagged_union_two,
    } else .{
        .container_decl,              .container_decl_trailing, .container_decl_arg,
        .container_decl_arg_trailing, .container_decl_two,
    };

    if (argument_node) |arg| return out.addNode(family[2 + trailing], main_token, .{
        .node_and_extra = .{ arg, try children.appendRange(out) },
    });
    return children.finish(out, main_token, family[4], family[trailing], .direct);
}
