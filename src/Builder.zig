//! Optional arena-backed owning convenience facade that constructs ordinary `zast` descriptors.
//!
//! `Builder` does not introduce a second AST or emitter system: every method returns standard
//! `zast` descriptors (`*const Expression`, `*const FunctionDeclaration`, `Block.Statement`,
//! `*const Container`, etc.) that emit directly through `AstContext.emitChecked` or `emitRoot`.
//!
//! ## Ownership and lifetimes
//!
//! `Builder` is a single-owner, non-copyable-by-convention wrapper around a
//! `std.heap.ArenaAllocator` and an arena-backed `Identifier.NameScope`.
//!
//! - Every owning constructor deeply copies strings, slices, nested expressions, statements,
//!   blocks, parameters, fields, members, and declarations into the arena so mutating or popping
//!   caller stack buffers afterward never alters built descriptors.
//! - Every descriptor and slice allocated by `Builder` is tracked in an internal ownership set,
//!   keeping pointers address-stable and reusing already-owned subtrees, shared slices, and DAG
//!   expressions in `O(1)` without exponential re-cloning. Shared pointers and slices inside
//!   externally supplied DAGs are memoized within each call.
//! - Opaque `Expression.type_description` payloads (from `Expression.fromType`) retain their
//!   descriptor pointer; pass descriptors allocated by this `Builder` or keep custom descriptors
//!   alive until emission completes.
//! - `boolean`, `nullExpr`, and `undefExpr` return static, address-stable `*const Expression`
//!   pointers with zero allocation and cannot fail.
//! - `deinit` and `reset` invalidate every arena-backed pointer, slice, and fresh name
//!   previously returned by the builder (and `reset` clears the embedded `NameScope`).
//!
//! ## Concrete universal constructors and explicit escaping
//!
//! - `expr`, `stmt`, `create`, and `make` accept concrete `zast` descriptor and variant payload
//!   types directly (`@FieldType(Expression, @tagName(tag))`, `@FieldType(Block.Statement, ...)`,
//!   and `Target`), providing full ZLS/IDE field completion and native Zig compile-time checking.
//! - Universal constructors pre-check flat leaf spellings (`doc_comment`, identifier/builtin/
//!   capture/binding fields, `extern` library literals, `Postfix.Operation.field`, and
//!   `Declaration.Test.Name`) before allocating child slices or boxing pointers, rejecting
//!   invalid flat calls with zero arena allocations. Nested fields are validated while cloning
//!   in one pass and never auto-escaped or double-escaped; on a nested validation or allocation
//!   failure, the failing descriptor is never registered in `owned_ptrs` and no memory leaks,
//!   though valid sibling subtrees already cloned in the same call remain in the arena until
//!   `reset` or `deinit` (avoid looping over invalid external inputs on one `Builder` without
//!   calling `reset`). Use `escape` / `escapeCapture` for raw names, or
//!   `(try builder.string(raw)).string_literal` for `extern` library names.
//! - Leaf shorthands (`ident`, `enumLit`) escape raw names explicitly; `identRaw` validates
//!   pre-formatted spellings verbatim.
//!
//! ## Example
//!
//! Inside a function with `std`, `allocator`, and `const zast = @import("zast");`:
//!
//! ```zig
//! var builder = zast.Builder.init(allocator);
//! defer builder.deinit();
//!
//! const field_ty = try builder.ident("Field");
//! const state = try builder.ident("state");
//! const next_val = try builder.ident("next_value");
//! const mul = try builder.expr(.postfix, .{
//!     .base = field_ty,
//!     .operation = .{ .field = "mul" },
//! });
//! const sub = try builder.expr(.postfix, .{
//!     .base = field_ty,
//!     .operation = .{ .field = "sub" },
//! });
//! const square = try builder.expr(.call, .{
//!     .callee = mul,
//!     .arguments = &.{ state.*, state.* },
//! });
//! const residual = try builder.expr(.call, .{
//!     .callee = sub,
//!     .arguments = &.{ next_val.*, square.* },
//! });
//! // residual describes: Field.sub(next_value, Field.mul(state, state))
//! ```

const std = @import("std");
const check = @import("descriptor_check.zig");
const errors = @import("errors.zig");
const Block = @import("Block.zig");
const Declaration = @import("Declaration.zig");
const Expression = @import("Expression.zig").Expression;
const FunctionDeclaration = @import("FunctionDeclaration.zig");
const Identifier = @import("Identifier.zig");
const Literal = @import("Literal.zig");
const Allocator = std.mem.Allocator;

const Self = @This();

/// Combined error set for descriptor construction and validation.
pub const BuildError = Allocator.Error || errors.IdentifierError || errors.LiteralError;

const AllocError = Allocator.Error;
const IdentError = AllocError || errors.IdentifierError;
const LitError = AllocError || errors.LiteralError;
const FreshError = IdentError || errors.IndexError;
const NodeKey = check.NodeKey;
const CloneMemo = NodeKey.Map(usize);
const true_expr: Expression = Literal.boolean(true);
const false_expr: Expression = Literal.boolean(false);

/// Backing arena owning every string, slice, and descriptor allocated by this builder.
arena: std.heap.ArenaAllocator,
/// Arena-backed deterministic fresh-name scope cleared automatically by `reset` and `deinit`.
scope: Identifier.NameScope = .empty,
/// Immutable arena-owned descriptors and slices already validated and owned by `arena`.
owned_ptrs: NodeKey.Map(void) = .empty,
/// Reusable arena-backed per-call memoization table for shared external pointers and slices.
clone_memo: CloneMemo = .empty,

/// Create a new owning builder backed by `backing_allocator`.
pub fn init(backing_allocator: Allocator) Self {
    return .{ .arena = std.heap.ArenaAllocator.init(backing_allocator) };
}

/// Release every allocation owned by this builder, including its embedded `NameScope`.
///
/// Invalidates all arena-backed pointers, slices, and names previously returned by this builder.
pub fn deinit(self: *Self) void {
    self.scope = .empty;
    self.owned_ptrs = .empty;
    self.clone_memo = .empty;
    self.arena.deinit();
}

/// Reset the arena according to `mode` and clear the embedded `NameScope` and ownership set.
///
/// Invalidates all arena-backed pointers, slices, and names previously returned by this builder.
/// Returns `true` on success or `false` if shrinking memory failed (see `ArenaAllocator.reset`).
pub fn reset(self: *Self, mode: std.heap.ArenaAllocator.ResetMode) bool {
    self.scope = .empty;
    self.owned_ptrs = .empty;
    self.clone_memo = .empty;
    return self.arena.reset(mode);
}

/// Return the builder's arena allocator for advanced callers constructing custom descriptors.
pub fn allocator(self: *Self) Allocator {
    return self.arena.allocator();
}

/// Escape `raw_name` and reserve it in the builder's deterministic `NameScope`.
///
/// Returns an already-escaped spelling; pass it to `identRaw`, `expr`, `stmt`, `create`, or
/// `make` without double-escaping.
pub fn reserveName(self: *Self, raw_name: []const u8) IdentError![]const u8 {
    return self.track(try self.scope.reserve(self.allocator(), raw_name));
}

/// Generate the next deterministic unused identifier `{raw_prefix}_{counter}` in this builder.
///
/// Returns an already-escaped spelling (for example `"tmp_0"` or `@"a-b_0"`); pass it to
/// `identRaw` or universal constructors without double-escaping.
pub fn freshName(self: *Self, raw_prefix: []const u8) FreshError![]const u8 {
    return self.track(try self.scope.fresh(self.allocator(), raw_prefix));
}

/// Escape `raw_name` via `Identifier.escape` into the builder arena and register ownership.
pub fn escape(self: *Self, raw_name: []const u8) IdentError![]const u8 {
    return self.track(try Identifier.escape(self.allocator(), raw_name, .{}));
}

/// Escape `raw_name` via `Identifier.escape` (preserving `"_"`) into the builder arena.
pub fn escapeCapture(self: *Self, raw_name: []const u8) IdentError![]const u8 {
    const flags: std.zig.FormatId.Flags = .{ .allow_underscore = true };
    return self.track(try Identifier.escape(self.allocator(), raw_name, flags));
}

/// Allocate an escaped identifier expression from `raw_name` (`"const"` → `@"const"`).
///
/// Use `identRaw` instead for already-escaped spellings (from `freshName`/`reserveName`),
/// Zig primitives (`"u32"`, `"type"`, `"usize"`), or the discard `"_"`.
pub fn ident(self: *Self, raw_name: []const u8) IdentError!*const Expression {
    return self.box(Expression{ .identifier = try self.escape(raw_name) });
}

/// Validate an already-formatted identifier `spelling` and allocate its `Expression`.
///
/// Preserves primitives (`"u32"`, `"type"`, `"bool"`, `"void"`, `"usize"`), discard `"_"`,
/// and pre-escaped `@"..."` spellings while rejecting keywords and multi-token input.
pub fn identRaw(self: *Self, spelling: []const u8) IdentError!*const Expression {
    try Identifier.validate(.identifier, spelling);
    return self.box(Expression{ .identifier = try self.dupeOwned(spelling) });
}

/// Allocate an enum literal `.name` expression, escaping `raw_name` into the arena.
pub fn enumLit(self: *Self, raw_name: []const u8) IdentError!*const Expression {
    return self.box(Expression{ .enum_literal = try self.escape(raw_name) });
}

/// Allocate a decimal nonnegative integer literal expression via `Literal.uint`.
pub fn uint(self: *Self, value: anytype) AllocError!*const Expression {
    return self.boxLiteral(try Literal.uint(self.allocator(), .decimal, value));
}

/// Allocate a `0x`-prefixed hexadecimal integer literal expression via `Literal.uint`.
pub fn uintHex(self: *Self, value: anytype) AllocError!*const Expression {
    return self.boxLiteral(try Literal.uint(self.allocator(), .hex, value));
}

/// Allocate a signed or unsigned integer literal expression via `Literal.int`.
pub fn int(self: *Self, value: anytype) AllocError!*const Expression {
    return self.boxLiteral(try Literal.int(self.allocator(), value));
}

/// Allocate a finite floating-point literal expression via `Literal.float`.
pub fn float(self: *Self, value: anytype) LitError!*const Expression {
    return self.boxLiteral(try Literal.float(self.allocator(), value));
}

/// Validate and allocate an arbitrary-width decimal unsigned literal via `Literal.bigUint`.
pub fn bigUintDecimal(self: *Self, digits: []const u8) LitError!*const Expression {
    return self.boxLiteral(try Literal.bigUint(self.allocator(), .decimal, digits));
}

/// Validate and allocate an arbitrary-width hex unsigned literal via `Literal.bigUint`.
pub fn bigUintHex(self: *Self, hex_digits: []const u8) LitError!*const Expression {
    return self.boxLiteral(try Literal.bigUint(self.allocator(), .hex, hex_digits));
}

/// Allocate a quoted, escaped Zig string literal expression via `Literal.string`.
pub fn string(self: *Self, raw_bytes: []const u8) AllocError!*const Expression {
    return self.boxLiteral(try Literal.string(self.allocator(), raw_bytes));
}

/// Allocate a quoted, escaped Zig character literal expression via `Literal.char`.
pub fn char(self: *Self, codepoint: u21) LitError!*const Expression {
    return self.boxLiteral(try Literal.char(self.allocator(), codepoint));
}

/// Return a static, zero-allocation `true` or `false` expression pointer.
pub fn boolean(value: bool) *const Expression {
    return if (value) &true_expr else &false_expr;
}

/// Return a static, zero-allocation `null` expression pointer.
pub fn nullExpr() *const Expression {
    return &Literal.null_value;
}

/// Return a static, zero-allocation `undefined` expression pointer.
pub fn undefExpr() *const Expression {
    return &Literal.undefined_value;
}

/// Allocate any `Expression` variant by `tag`, validating and cloning concrete `payload` into
/// the builder arena.
///
/// `payload` has the exact concrete type `@FieldType(Expression, @tagName(tag))` so ZLS and
/// the compiler provide full field completion and type checking. Invalid leaf payloads fail
/// before any arena allocation.
pub fn expr(
    self: *Self,
    comptime tag: std.meta.Tag(Expression),
    payload: @FieldType(Expression, @tagName(tag)),
) BuildError!*const Expression {
    const Payload = @FieldType(Expression, @tagName(tag));
    if (comptime @typeInfo(Payload) == .pointer and @typeInfo(Payload).pointer.size == .slice)
        try check.exprLeaf(@unionInit(Expression, @tagName(tag), payload), check.fast_sink);
    const cloned = try self.cloneAs(Payload, payload);
    return self.box(@unionInit(Expression, @tagName(tag), cloned));
}

/// Construct any `Block.Statement` variant by `tag`, validating and cloning concrete `payload`
/// into the builder arena.
///
/// `payload` has the exact concrete type `@FieldType(Block.Statement, @tagName(tag))` for full
/// ZLS/IDE completion. Invalid leaf payloads fail before any arena allocation.
pub fn stmt(
    self: *Self,
    comptime tag: std.meta.Tag(Block.Statement),
    payload: @FieldType(Block.Statement, @tagName(tag)),
) BuildError!Block.Statement {
    const cloned = try self.cloneAs(@FieldType(Block.Statement, @tagName(tag)), payload);
    return @unionInit(Block.Statement, @tagName(tag), cloned);
}

/// Validate, deep-clone, and arena-box any concrete descriptor `Target` (`Container`,
/// `Declaration`, `FunctionDeclaration`, `Expression`, etc.).
///
/// Shared arena-owned pointers and slices are reused in `O(1)`; shared external DAG pointers
/// and slices are memoized per call.
pub fn create(self: *Self, comptime Target: type, desc: Target) BuildError!*const Target {
    return self.box(try self.cloneAs(Target, desc));
}

/// Validate and deep-clone any concrete value descriptor `Target` (`Block`, `Field`,
/// `Declaration.Test`, `ControlFlow.SwitchProng`, etc.) into the builder arena.
pub fn make(self: *Self, comptime Target: type, desc: Target) BuildError!Target {
    return self.cloneAs(Target, desc);
}

fn track(self: *Self, ptr_or_slice: anytype) AllocError!@TypeOf(ptr_or_slice) {
    const info = @typeInfo(@TypeOf(ptr_or_slice)).pointer;
    if (info.size != .slice or ptr_or_slice.len != 0)
        try self.owned_ptrs.put(self.allocator(), NodeKey.fromPtr(ptr_or_slice), {});
    return ptr_or_slice;
}

fn dupeOwned(self: *Self, bytes: []const u8) AllocError![]const u8 {
    if (bytes.len == 0) return "";
    if (self.owned_ptrs.contains(NodeKey.fromPtr(bytes))) return bytes;
    return self.track(try self.allocator().dupe(u8, bytes));
}

fn box(self: *Self, value: anytype) AllocError!*const @TypeOf(value) {
    comptime std.debug.assert(@sizeOf(@TypeOf(value)) > 0);
    const ptr = try self.allocator().create(@TypeOf(value));
    ptr.* = value;
    return self.track(@as(*const @TypeOf(value), ptr));
}

fn boxLiteral(self: *Self, literal: Expression) AllocError!*const Expression {
    switch (literal) {
        .integer_literal, .float_literal, .string_literal, .char_literal => |text| {
            _ = try self.track(text);
        },
        .unary => |unr| {
            const text = switch (unr.operand.*) {
                .integer_literal, .float_literal => |spelling| spelling,
                else => unreachable,
            };
            _ = try self.track(text);
            _ = try self.track(unr.operand);
        },
        else => {},
    }
    return self.box(literal);
}

fn cloneAs(self: *Self, comptime Target: type, value: Target) BuildError!Target {
    defer if (self.clone_memo.count() != 0) self.clone_memo.clearRetainingCapacity();
    return self.cloneVal(Target, value);
}

fn validateUnionLeaf(comptime Target: type, value: Target) BuildError!void {
    if (Target == FunctionDeclaration.Modifier or Target == Declaration.Modifier)
        return check.externLibrary(value);
    if (Target == Expression.Postfix.Operation and value == .field)
        return Identifier.validate(.identifier, value.field);
    if (Target == Declaration.Test.Name) return check.testName(value, check.fast_sink);
}

fn validateStructLeaves(comptime Target: type, value: Target) BuildError!void {
    const info = @typeInfo(Target).@"struct";
    inline for (info.field_names, info.field_types) |name, FieldType| {
        const field_val = @field(value, name);
        if (FieldType == []const u8 or FieldType == ?[]const u8) {
            if (@as(?[]const u8, field_val)) |spelling| {
                if (comptime std.mem.eql(u8, name, "doc_comment"))
                    try check.docComment(spelling)
                else
                    try check.validateNameRole(
                        comptime check.stringFieldRole(Target, name),
                        spelling,
                    );
            }
        } else if (@typeInfo(FieldType) == .@"union") try validateUnionLeaf(FieldType, field_val);
    }
}

fn cloneVal(self: *Self, comptime Target: type, value: Target) BuildError!Target {
    if (Target == Expression.TypeDescription) return value;
    return switch (@typeInfo(Target)) {
        .void, .bool, .int, .float, .@"enum" => value,
        .optional => |info| if (value) |inner| try self.cloneVal(info.child, inner) else null,
        .pointer => |info| switch (info.size) {
            .one => ptr_blk: {
                if (comptime !info.attrs.@"const")
                    @compileError("Builder expects const pointer, found " ++ @typeName(Target));
                if (info.child == Expression and (value == &true_expr or value == &false_expr or
                    value == &Literal.null_value or value == &Literal.undefined_value))
                    break :ptr_blk value;
                const key = NodeKey.fromPtr(value);
                if (self.owned_ptrs.contains(key)) break :ptr_blk value;
                if (self.clone_memo.get(key)) |cached| break :ptr_blk @ptrFromInt(cached);
                const boxed = try self.box(try self.cloneVal(info.child, value.*));
                try self.clone_memo.put(self.allocator(), key, @intFromPtr(boxed));
                break :ptr_blk boxed;
            },
            .slice => slice_blk: {
                if (comptime info.sentinel_ptr != null)
                    @compileError("Builder unsupported sentinel slice: " ++ @typeName(Target));
                if (info.child == u8) break :slice_blk try self.dupeOwned(value);
                if (value.len == 0) break :slice_blk &.{};
                const key = NodeKey.fromPtr(value);
                if (self.owned_ptrs.contains(key)) break :slice_blk value;
                if (self.clone_memo.get(key)) |cached|
                    break :slice_blk @as([*]const info.child, @ptrFromInt(cached))[0..value.len];
                const items = try self.allocator().alloc(info.child, value.len);
                for (value, items) |item, *slot| slot.* = try self.cloneVal(info.child, item);
                _ = try self.track(items);
                try self.clone_memo.put(self.allocator(), key, @intFromPtr(items.ptr));
                break :slice_blk items;
            },
            else => @compileError("Builder unsupported pointer: " ++ @typeName(Target)),
        },
        .@"struct" => |info| struct_blk: {
            try validateStructLeaves(Target, value);
            var copied: Target = undefined;
            inline for (info.field_names, info.field_types) |name, FieldType|
                @field(copied, name) = try self.cloneVal(FieldType, @field(value, name));
            break :struct_blk copied;
        },
        .@"union" => |info| if (comptime info.tag_type == null)
            @compileError("Builder requires tagged union, found " ++ @typeName(Target))
        else union_blk: {
            if (Target == Expression) try check.exprLeaf(value, check.fast_sink);
            try validateUnionLeaf(Target, value);
            break :union_blk switch (value) {
                inline else => |payload, tag| @unionInit(
                    Target,
                    @tagName(tag),
                    try self.cloneVal(@TypeOf(payload), payload),
                ),
            };
        },
        else => @compileError("Builder unsupported type: " ++ @typeName(Target)),
    };
}
