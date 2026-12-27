//! A borrowed `Container` field for `struct`, `union`, and `enum` types.
//!
//! - An enum tag uses `.name = "ok", .value = .{ .integer_literal = "1" }`.
//! - A union payload uses `.name = "count", .type_expression = .{ .identifier = "u32" }`.
//! - A struct field can combine `doc_comment`, `is_comptime`, `type_expression`,
//!   `alignment`, and a default `value`.
//!
//! `null` omits an optional part: omitting both `type_expression` and `value`
//! emits `name,`, a type emits `name: T,`, `alignment` adds `align(expr)` after
//! `: T`, `is_comptime` prefixes `comptime`, `doc_comment` emits a `///` comment
//! before the field, and `value` adds `= expression` before the comma.
//! `Container` validates which combinations are valid for `struct`, `union`, and
//! `enum` kinds; this struct does not validate container-specific rules itself.
//!
//! Use `Declaration` for a `const`/`var` binding: a field has no binding keyword
//! or visibility and ends in a comma. On a `union`, `value` is valid only for
//! `union(enum(T))` explicit integer tag values; for all other unions, leave
//! `value` null and use `Expression.initializer` (with `.fields`) to construct
//! a payload value.
//!
//! ## Ownership and errors
//!
//! Descriptions borrow their strings and child descriptions until emission ends.
//! Emission copies spellings into an `AstContext` and allocates its nodes with the
//! supplied allocator. No description here needs its own `deinit`.
//!
//! Allocating emitters may leave partial syntax on failure; discard that output.
//! Spellings and semantic validity remain the caller's responsibility.
//!
//! ## Usage
//!
//! Import this struct with `const Field = @import("zast").Field;`.
//! The example also uses `Container` from `@import("zast")`.
//! Examples assume `AstContext = @import("zast").AstContext`, an `allocator`, and
//! a context initialized with `AstContext.init(allocator)`.
//! `AstContext` contains a complete example of finalizing and rendering it.
//!
//! ## Example
//!
//! ```zig
//! const status: Container = .{
//!     .kind = .{ .@"enum" = .{ .backing_type = .{ .identifier = "u8" } } },
//!     .members = &.{
//!         .{ .field = .{ .name = "pending" } },
//!         .{ .field = .{ .name = "ok", .value = .{ .integer_literal = "1" } } },
//!     },
//! };
//! try context.emitChecked(allocator, status, "Status", .public);
//!
//! const payload: Container = .{
//!     .kind = .{ .@"union" = .inferred },
//!     .members = &.{
//!         .{ .field = .{ .name = "none" } },
//!         .{ .field = .{ .name = "count", .type_expression = .{ .identifier = "u32" } } },
//!     },
//! };
//! try context.emitChecked(allocator, payload, "Payload", .public);
//!
//! const four: Expression = .{ .integer_literal = "4" };
//! const count: Field = .{
//!     .doc_comment = "Total observed count.",
//!     .name = "count",
//!     .type_expression = .{ .identifier = "u32" },
//!     .alignment = &four,
//!     .value = .{ .integer_literal = "0" },
//! };
//! const counter: Container = .{
//!     .kind = .{ .@"struct" = .{} },
//!     .members = &.{.{ .field = count }},
//! };
//! try context.emitChecked(allocator, counter, "Counter", .public);
//! ```
//!
//! ## Expected output
//!
//! Formatted declarations containing bare fields, an explicit enum tag value,
//! a union payload type, and a documented, aligned struct field with a default:
//!
//! ```zig
//! pub const Status = enum(u8) {
//!     pending,
//!     ok = 1,
//! };
//! pub const Payload = union(enum) {
//!     none,
//!     count: u32,
//! };
//! pub const Counter = struct {
//!     /// Total observed count.
//!     count: u32 align(4) = 0,
//! };
//! ```

const std = @import("std");
const errors = @import("errors.zig");
const AstContext = @import("AstContext.zig");
const expr_mod = @import("Expression.zig");
const Expression = expr_mod.Expression;
const Ast = std.zig.Ast;

/// Optional `///` doc-comment text (without leading `///`), emitted before the field.
doc_comment: ?[]const u8 = null,
/// When `true`, emit `comptime` before the field name (valid only on automatic `struct`
/// fields that also specify a default `value`).
is_comptime: bool = false,
/// Complete Zig identifier spelling, borrowed until emission finishes.
name: []const u8,
/// Optional `: T`; enum fields should leave this `null`.
type_expression: ?Expression = null,
/// Optional borrowed `align(expr)` qualifier emitted after `: T` (valid on typed non-packed
/// struct and union fields).
alignment: ?*const Expression = null,
/// Optional `= expression`; enum tag value, `union(enum(T))` tag value, or a struct
/// field's default value.
value: ?Expression = null,

comptime {
    if (@sizeOf(usize) == 8) std.debug.assert(@sizeOf(@This()) <= 144);
}

/// Append a field's tokens and node, including its trailing comma.
///
/// The caller has already emitted the container header and opening `{`.
/// Returns a node for that container's member list; no root registration.
///
/// ### Errors
///
/// Uses the context's allocator; allocation and child type errors propagate
/// and may leave partial output on failure.
pub fn emit(field: @This(), out: AstContext.Emitter) errors.EmitError!Ast.Node.Index {
    try out.docComment(.doc_comment, field.doc_comment);
    if (field.is_comptime) try out.syntax(.keyword_comptime);
    const field_token = try out.token(.identifier, field.name);
    const type_node = (try expr_mod.emitOpt(out, field.type_expression, .{
        .prefix = &.{.colon},
        .min_prec = .type_prefix,
    })).unwrap() orelse try out.addNode(.identifier, field_token, undefined);
    const align_node = try expr_mod.emitClause(out, field.alignment, .keyword_align);
    const val = try expr_mod.emitOpt(out, field.value, .{ .prefix = &.{.equal} });
    try out.syntax(.comma);
    if (align_node == .none) return out.addNode(.container_field_init, field_token, .{
        .node_and_opt_node = .{ type_node, val },
    });
    const align_idx = align_node.unwrap().?;
    const val_idx = val.unwrap() orelse return out.addNode(.container_field_align, field_token, .{
        .node_and_node = .{ type_node, align_idx },
    });
    const spec: Ast.Node.ContainerField = .{ .align_expr = align_idx, .value_expr = val_idx };
    const extra = try out.addExtraStruct(spec);
    return out.addNode(.container_field, field_token, .{ .node_and_extra = .{ type_node, extra } });
}
