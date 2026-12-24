//! Optional arena-backed owning convenience facade that constructs ordinary `zast` descriptors.
//!
//! `Builder` does not introduce a second AST or emitter system: every method returns standard
//! `zast` descriptors (`*const Expression`, `*const FunctionDeclaration`, `Block.Statement`,
//! `*const Container`, etc.) that emit directly through `AstContext.emitChecked` or `emit`.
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
//! - Opaque `Expression.type_description` payloads (from `fromType` or `Expression.fromType`)
//!   retain their descriptor pointer; pass descriptors allocated by this `Builder` or keep
//!   custom descriptors alive until emission completes.
//! - `boolean`, `nullExpr`, and `undefExpr` return static, address-stable `*const Expression`
//!   pointers with zero allocation and cannot fail.
//! - `deinit` and `reset` invalidate every arena-backed pointer, slice, and fresh name
//!   previously returned by the builder (and `reset` clears the embedded `NameScope`).
//!
//! ## Universal constructors and explicit escaping
//!
//! - `expr`, `stmt`, `create`, and `make` construct any `zast` descriptor via comptime
//!   reflection: they auto-box `T` → `*const T`, auto-deref `*const T` → `T`, coerce tuples and
//!   pointer-to-array literals (`&.{ ... }`) into slices, coerce enum literals and 1-field
//!   anonymous structs into tagged unions, and reject unknown or missing required fields at
//!   compile time.
//! - Universal constructors validate all identifier, builtin, literal, and `extern` library
//!   spellings before mutating the arena and never auto-escape or double-escape strings. Use
//!   `escape` / `escapeCapture` for raw names, or `(try builder.string(raw)).string_literal`
//!   for `extern` library names.
//! - Ergonomic shorthands (`ident`, `enumLit`, `field`, `stmtDecl`, `param`) escape raw names
//!   explicitly; `identRaw` and `stmtDeclRaw` validate pre-formatted spellings verbatim.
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
//! const mul = try builder.field(field_ty, "mul");
//! const sub = try builder.field(field_ty, "sub");
//! const square = try builder.call(mul, &.{ state, state });
//! const residual = try builder.call(sub, &.{ next_val, square });
//! // residual describes: Field.sub(next_value, Field.mul(state, state))
//! ```

const std = @import("std");
const descriptor_check = @import("descriptor_check.zig");
const errors = @import("errors.zig");
const Block = @import("Block.zig");
const ControlFlow = @import("ControlFlow.zig");
const Declaration = @import("Declaration.zig");
const Expression = @import("Expression.zig").Expression;
const FunctionDeclaration = @import("FunctionDeclaration.zig");
const Identifier = @import("Identifier.zig");
const Literal = @import("Literal.zig");
const Allocator = std.mem.Allocator;

const Self = @This();

/// Allocation failure returned by arena-backed builder operations.
pub const AllocError = Allocator.Error;
/// Allocation or identifier validation failure.
pub const IdentError = AllocError || errors.IdentifierError;
/// Literal validation failure.
pub const LiteralError = errors.LiteralError;
/// Combined error set for descriptor construction and validation.
pub const BuildError = IdentError || LiteralError;
/// Binding kind selector (`constant` or `variable`) reused from `Declaration`.
pub const BindingKind = @FieldType(Declaration, "kind");

const LitError = AllocError || LiteralError;
const FreshError = IdentError || errors.IndexError;
const NodeKey = descriptor_check.NodeKey;
const VisitedMap = std.AutoHashMapUnmanaged(NodeKey, void);
const CloneMemo = std.AutoHashMapUnmanaged(NodeKey, usize);

const true_expr: Expression = Literal.boolean(true);
const false_expr: Expression = Literal.boolean(false);
const void_expr: Expression = .{ .identifier = "void" };

/// Optional qualifier for `param`.
pub const ParamOptions = struct {
    /// Optional `comptime` or `noalias` prefix qualifier, defaulting to `.none`.
    qualifier: FunctionDeclaration.Qualifier = .none,
};

/// Optional modifier, error-set, alignment, and calling-convention settings for `func`.
pub const FuncOptions = struct {
    /// Function-level modifier (`inline`, `noinline`, `export`, or `extern`).
    ///
    /// A non-null `.@"extern"` payload must already be a quoted Zig string literal (for example
    /// `"\"c\""` or `(try builder.string("c")).string_literal`).
    modifier: FunctionDeclaration.Modifier = .none,
    /// Prefix the return type with `!` to emit an inferred error set (`!ReturnType`).
    inferred_error_set: bool = false,
    /// Optional `align(...)` expression, deep-copied into the builder arena when non-null.
    alignment: ?*const Expression = null,
    /// Optional `callconv(...)` expression, deep-copied into the builder arena when non-null.
    calling_convention: ?*const Expression = null,
};

/// Backing arena owning every string, slice, and descriptor allocated by this builder.
arena: std.heap.ArenaAllocator,
/// Arena-backed deterministic fresh-name scope cleared automatically by `reset` and `deinit`.
scope: Identifier.NameScope = .empty,
/// Immutable arena-owned descriptors and slices already validated and owned by `arena`.
owned_ptrs: VisitedMap = .empty,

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
    self.arena.deinit();
}

/// Reset the arena according to `mode` and clear the embedded `NameScope` and ownership set.
///
/// Invalidates all arena-backed pointers, slices, and names previously returned by this builder.
/// Returns `true` on success or `false` if shrinking memory failed (see `ArenaAllocator.reset`).
pub fn reset(self: *Self, mode: std.heap.ArenaAllocator.ResetMode) bool {
    self.scope = .empty;
    self.owned_ptrs = .empty;
    return self.arena.reset(mode);
}

/// Return the builder's arena allocator for advanced callers constructing custom descriptors.
pub fn allocator(self: *Self) Allocator {
    return self.arena.allocator();
}

/// Escape `raw_name` and reserve it in the builder's deterministic `NameScope`.
///
/// Returns an already-escaped spelling; pass it to `stmtDeclRaw`, `identRaw`, or `expr`/`stmt`.
pub fn reserveName(self: *Self, raw_name: []const u8) IdentError![]const u8 {
    const reserved = try self.scope.reserve(self.allocator(), raw_name);
    try self.markOwnedSlice(reserved);
    return reserved;
}

/// Generate the next deterministic unused identifier `{raw_prefix}_{counter}` in this builder.
///
/// Returns an already-escaped spelling (for example `"tmp_0"` or `@"a-b_0"`); pass it to
/// `stmtDeclRaw`, `identRaw`, or universal constructors without double-escaping.
pub fn freshName(self: *Self, raw_prefix: []const u8) FreshError![]const u8 {
    const fresh = try self.scope.fresh(self.allocator(), raw_prefix);
    try self.markOwnedSlice(fresh);
    return fresh;
}

/// Escape `raw_name` via `Identifier.escape` into the builder arena and register ownership.
pub fn escape(self: *Self, raw_name: []const u8) IdentError![]const u8 {
    const escaped = try Identifier.escape(self.allocator(), raw_name);
    try self.markOwnedSlice(escaped);
    return escaped;
}

/// Escape `raw_name` via `Identifier.escapeCapture` (preserving `"_"`) into the builder arena.
pub fn escapeCapture(self: *Self, raw_name: []const u8) IdentError![]const u8 {
    const escaped = try Identifier.escapeCapture(self.allocator(), raw_name);
    try self.markOwnedSlice(escaped);
    return escaped;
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
    try Identifier.validate(spelling);
    return self.box(Expression{ .identifier = try self.dupeOwned(spelling) });
}

/// Allocate an enum literal `.name` expression, escaping `raw_name` into the arena.
pub fn enumLit(self: *Self, raw_name: []const u8) IdentError!*const Expression {
    return self.box(Expression{ .enum_literal = try self.escape(raw_name) });
}

/// Allocate a decimal nonnegative integer literal expression via `Literal.uint`.
pub fn uint(self: *Self, value: anytype) AllocError!*const Expression {
    return self.box(try Literal.uint(self.allocator(), value));
}

/// Allocate a `0x`-prefixed hexadecimal integer literal expression via `Literal.uintHex`.
pub fn uintHex(self: *Self, value: anytype) AllocError!*const Expression {
    return self.box(try Literal.uintHex(self.allocator(), value));
}

/// Allocate a signed or unsigned integer literal expression via `Literal.int`.
pub fn int(self: *Self, value: anytype) AllocError!*const Expression {
    const value_expr = try Literal.int(self.allocator(), value);
    if (value_expr == .unary) {
        try self.owned_ptrs.put(self.allocator(), NodeKey.of(value_expr.unary.operand), {});
    }
    return self.box(value_expr);
}

/// Validate and allocate an arbitrary-width decimal unsigned literal via `Literal.bigUintDecimal`.
pub fn bigUintDecimal(self: *Self, digits: []const u8) LitError!*const Expression {
    return self.box(try Literal.bigUintDecimal(self.allocator(), digits));
}

/// Validate and allocate an arbitrary-width hex unsigned literal via `Literal.bigUintHex`.
pub fn bigUintHex(self: *Self, hex_digits: []const u8) LitError!*const Expression {
    return self.box(try Literal.bigUintHex(self.allocator(), hex_digits));
}

/// Allocate a quoted, escaped Zig string literal expression via `Literal.string`.
pub fn string(self: *Self, raw_bytes: []const u8) AllocError!*const Expression {
    const literal = try Literal.string(self.allocator(), raw_bytes);
    try self.markOwnedSlice(literal.string_literal);
    return self.box(literal);
}

/// Allocate a quoted, escaped Zig character literal expression via `Literal.char`.
pub fn char(self: *Self, codepoint: u21) LitError!*const Expression {
    return self.box(try Literal.char(self.allocator(), codepoint));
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

/// Wrap an arena-backed descriptor pointer (`*const Container`, etc.) as a type expression.
///
/// The wrapped descriptor pointer is opaque and is retained rather than deep-copied; pass a
/// descriptor built by this `Builder` or keep it alive until emission completes.
pub fn fromType(self: *Self, descriptor_ptr: anytype) AllocError!*const Expression {
    return self.box(Expression.fromType(descriptor_ptr));
}

/// Allocate any `Expression` variant by `tag`, validating and cloning `payload` into the arena.
pub fn expr(
    self: *Self,
    comptime tag: std.meta.Tag(Expression),
    payload: anytype,
) BuildError!*const Expression {
    switch (tag) {
        .integer_literal => try Literal.validateIntegerLiteral(payload),
        .string_literal => try Literal.validateStringLiteral(payload),
        .char_literal => try Literal.validateCharLiteral(payload),
        .identifier, .enum_literal => try Identifier.validate(payload),
        .error_set_type => try self.validateStringList(payload),
        else => {},
    }
    const imported = try self.importAs(@FieldType(Expression, @tagName(tag)), payload);
    return self.box(@unionInit(Expression, @tagName(tag), imported));
}

/// Construct any `Block.Statement` variant by `tag`, validating and cloning `payload` into arena.
pub fn stmt(
    self: *Self,
    comptime tag: std.meta.Tag(Block.Statement),
    payload: anytype,
) BuildError!Block.Statement {
    const imported = try self.importAs(@FieldType(Block.Statement, @tagName(tag)), payload);
    return @unionInit(Block.Statement, @tagName(tag), imported);
}

/// Validate, deep-clone, and arena-box any descriptor `Target` (`Container`, `Declaration`, etc.).
pub fn create(self: *Self, comptime Target: type, desc: anytype) BuildError!*const Target {
    return self.box(try self.importAs(Target, desc));
}

/// Validate and deep-clone any value descriptor `Target` (`Block`, `Field`, `SwitchProng`, etc.).
pub fn make(self: *Self, comptime Target: type, desc: anytype) BuildError!Target {
    return self.importAs(Target, desc);
}

/// Allocate a binary expression `left op right`.
pub fn binary(
    self: *Self,
    operator: Expression.BinaryOperator,
    left: *const Expression,
    right: *const Expression,
) BuildError!*const Expression {
    return self.expr(.binary, .{ .operator = operator, .left = left, .right = right });
}

/// Allocate a prefix unary expression `op operand` (including `.address_of` and `.@"try"`).
pub fn unary(
    self: *Self,
    operator: Expression.UnaryOperator,
    operand: *const Expression,
) BuildError!*const Expression {
    return self.expr(.unary, .{ .operator = operator, .operand = operand });
}

/// Allocate a field access `base.name`, escaping `raw_name` into the arena.
pub fn field(
    self: *Self,
    base: *const Expression,
    raw_name: []const u8,
) BuildError!*const Expression {
    try descriptor_check.validateRawName(raw_name);
    return self.expr(.field_access, .{ .base = base, .name = try self.escape(raw_name) });
}

/// Allocate an array or slice index expression `base[index_expr]`.
pub fn index(
    self: *Self,
    base: *const Expression,
    index_expr: *const Expression,
) BuildError!*const Expression {
    return self.expr(.array_access, .{ .base = base, .index = index_expr });
}

/// Allocate a pointer dereference `operand.*`.
pub fn deref(self: *Self, operand: *const Expression) BuildError!*const Expression {
    return self.expr(.deref, operand);
}

/// Allocate a function or method call `callee(arguments...)`, deep-copying `arguments`.
pub fn call(
    self: *Self,
    callee: *const Expression,
    arguments: []const *const Expression,
) BuildError!*const Expression {
    return self.expr(.call, .{ .callee = callee, .arguments = arguments });
}

/// Validate `builtin_name` via `Identifier.validateBuiltin` and allocate `@builtin(args...)`.
pub fn builtinCall(
    self: *Self,
    builtin_name: []const u8,
    arguments: []const *const Expression,
) BuildError!*const Expression {
    return self.expr(.builtin_call, .{ .name = builtin_name, .arguments = arguments });
}

/// Build a local `const`/`var` statement (`const|var name[: type] = value;`), escaping `raw_name`.
///
/// Use `stmtDeclRaw` when passing an already-escaped spelling from `freshName` or `reserveName`.
pub fn stmtDecl(
    self: *Self,
    kind: BindingKind,
    raw_name: []const u8,
    type_expression: ?*const Expression,
    value: *const Expression,
) BuildError!Block.Statement {
    try descriptor_check.validateRawName(raw_name);
    return self.stmtDeclRaw(kind, try self.escape(raw_name), type_expression, value);
}

/// Build a local `const`/`var` statement from a pre-formatted spelling (for example `freshName`).
///
/// Validates `name_spelling` as a legal binding identifier (rejecting keywords, bare `_`, and
/// bare primitives) and copies it verbatim without double-escaping.
pub fn stmtDeclRaw(
    self: *Self,
    kind: BindingKind,
    name_spelling: []const u8,
    type_expression: ?*const Expression,
    value: *const Expression,
) BuildError!Block.Statement {
    return self.stmt(.declaration, .{
        .name = name_spelling,
        .declaration = .{ .kind = kind, .type_expression = type_expression, .value = value },
    });
}

/// Build an assignment statement (`target = value;`), deep-copying into the arena.
pub fn stmtAssign(
    self: *Self,
    target: *const Expression,
    value: *const Expression,
) BuildError!Block.Statement {
    return self.stmt(.assignment, .{ .target = target, .value = value });
}

/// Build a `return;` (`value == null`) or `return value;` statement, deep-copying into the arena.
pub fn stmtReturn(self: *Self, value: ?*const Expression) BuildError!Block.Statement {
    return self.stmt(.return_value, value);
}

/// Deep-copy `statements` into an arena-backed `ControlFlow.Body.block`.
pub fn bodyBlock(self: *Self, statements: []const Block.Statement) BuildError!ControlFlow.Body {
    return .{ .block = try self.make(Block, .{ .statements = statements }) };
}

/// Validate and deep-copy a single `statement` in the arena as `ControlFlow.Body.statement`.
pub fn bodyStmt(self: *Self, statement: Block.Statement) BuildError!ControlFlow.Body {
    return .{ .statement = try self.create(Block.Statement, statement) };
}

/// Wrap an expression as a `ControlFlow.Body.statement` (handy for `switch` prong targets).
pub fn bodyExpr(self: *Self, expression: *const Expression) BuildError!ControlFlow.Body {
    return self.bodyStmt(try self.stmt(.expression, expression));
}

/// Build a `FunctionDeclaration.Parameter`, escaping non-null `raw_name` via `escapeCapture`.
///
/// Preserves `"_"` for unused parameters and `null` for unnamed function-type parameters.
/// Pass `type_expression = null` for `anytype`, and `options.qualifier` for `comptime`/`noalias`.
pub fn param(
    self: *Self,
    raw_name: ?[]const u8,
    type_expression: ?*const Expression,
    options: ParamOptions,
) BuildError!FunctionDeclaration.Parameter {
    const ParamType = union(enum) { explicit: *const Expression, @"anytype" };
    const escaped = if (raw_name) |name| name_blk: {
        try descriptor_check.validateRawName(name);
        break :name_blk try self.escapeCapture(name);
    } else null;
    return self.make(FunctionDeclaration.Parameter, .{
        .qualifier = options.qualifier,
        .name = escaped,
        .type_spec = if (type_expression) |expr_ptr|
            ParamType{ .explicit = expr_ptr }
        else
            ParamType.@"anytype",
    });
}

/// Allocate a `FunctionDeclaration`, validating header rules and spellings before cloning.
///
/// Defaults `return_type` to `void` when `null`. Non-null parameter names must already be valid
/// Zig parameter spellings (such as those returned by `param`). A non-null `.@"extern"` library
/// on `options.modifier` must already be a quoted Zig string literal (for example `"\"c\""` or
/// `(try builder.string("c")).string_literal`).
pub fn func(
    self: *Self,
    parameters: []const FunctionDeclaration.Parameter,
    return_type: ?*const Expression,
    body_statements: []const Block.Statement,
    options: FuncOptions,
) (BuildError || errors.FunctionError)!*const FunctionDeclaration {
    try descriptor_check.functionHeader(&.{
        .modifier = options.modifier,
        .calling_convention = if (options.calling_convention != null) true_expr else null,
        .inferred_error_set = options.inferred_error_set,
        .body = .{ .statements = body_statements },
    }, true, descriptor_check.FastSink{});
    return self.create(FunctionDeclaration, .{
        .modifier = options.modifier,
        .parameters = parameters,
        .inferred_error_set = options.inferred_error_set,
        .return_type = return_type orelse &void_expr,
        .alignment = options.alignment,
        .calling_convention = options.calling_convention,
        .body = .{ .statements = body_statements },
    });
}

fn markOwnedSlice(self: *Self, slice_val: anytype) AllocError!void {
    if (slice_val.len == 0) return;
    try self.owned_ptrs.put(self.allocator(), NodeKey.of(slice_val), {});
}

fn dupeOwned(self: *Self, bytes: []const u8) AllocError![]const u8 {
    if (bytes.len == 0) return "";
    if (self.owned_ptrs.contains(NodeKey.of(bytes))) return bytes;
    const copied = try self.allocator().dupe(u8, bytes);
    try self.markOwnedSlice(copied);
    return copied;
}

fn box(self: *Self, value: anytype) AllocError!*const @TypeOf(value) {
    comptime std.debug.assert(@sizeOf(@TypeOf(value)) > 0);
    const ptr = try self.allocator().create(@TypeOf(value));
    ptr.* = value;
    try self.owned_ptrs.put(self.allocator(), NodeKey.of(@as(*const @TypeOf(value), ptr)), {});
    return ptr;
}

fn isStaticExpr(ptr: anytype) bool {
    if (@TypeOf(ptr) != *const Expression) return false;
    return ptr == &true_expr or ptr == &false_expr or ptr == &Literal.null_value or
        ptr == &Literal.undefined_value or ptr == &void_expr;
}

fn isStringLike(comptime Candidate: type) bool {
    if (Candidate == []const u8 or Candidate == []u8) return true;
    const info = @typeInfo(Candidate);
    if (info == .pointer and info.pointer.size == .one) {
        const child_info = @typeInfo(info.pointer.child);
        return child_info == .array and child_info.array.child == u8;
    }
    return false;
}

fn isTupleValue(comptime Candidate: type) bool {
    const Base = if (@typeInfo(Candidate) == .pointer and @typeInfo(Candidate).pointer.size == .one)
        @typeInfo(Candidate).pointer.child
    else
        Candidate;
    return @typeInfo(Base) == .@"struct" and @typeInfo(Base).@"struct".is_tuple;
}

fn isArrayPtr(comptime Candidate: type) bool {
    const info = @typeInfo(Candidate);
    return info == .pointer and info.pointer.size == .one and
        @typeInfo(info.pointer.child) == .array;
}

fn validateStringList(self: *const Self, value: anytype) IdentError!void {
    const ValueType = @TypeOf(value);
    if (comptime isTupleValue(ValueType)) {
        const tup = if (@typeInfo(ValueType) == .pointer) value.* else value;
        inline for (@typeInfo(@TypeOf(tup)).@"struct".field_names) |fname| {
            try Identifier.validate(@field(tup, fname));
        }
        return;
    }
    const items: []const []const u8 = value;
    if (items.len == 0 or self.owned_ptrs.contains(NodeKey.of(items))) return;
    for (items) |name| try Identifier.validate(name);
}

fn importAs(self: *Self, comptime Target: type, value: anytype) BuildError!Target {
    var seen: VisitedMap = .empty;
    defer seen.deinit(self.arena.child_allocator);
    try self.validateAs(Target, value, &seen);
    var memo: CloneMemo = .empty;
    defer memo.deinit(self.arena.child_allocator);
    return self.cloneAs(Target, value, &memo);
}

fn validateField(
    self: *const Self,
    comptime ParentType: type,
    comptime field_name: []const u8,
    comptime FieldType: type,
    field_value: anytype,
    seen: *VisitedMap,
) BuildError!void {
    const ValueType = @TypeOf(field_value);
    if (FieldType == []const u8) {
        if (comptime !isStringLike(ValueType)) {
            @compileError("expected string for field '" ++ field_name ++ "' on " ++
                @typeName(ParentType));
        }
        const role = comptime descriptor_check.stringFieldRole(ParentType, field_name);
        return descriptor_check.validateNameRole(role, field_value);
    }
    if (FieldType == ?[]const u8) {
        if (ValueType == @TypeOf(null)) return;
        const role = comptime descriptor_check.stringFieldRole(ParentType, field_name);
        if (comptime @typeInfo(ValueType) == .optional) {
            if (field_value) |spelling| return descriptor_check.validateNameRole(role, spelling);
            return;
        }
        if (comptime !isStringLike(ValueType)) {
            @compileError("expected ?string for field '" ++ field_name ++ "' on " ++
                @typeName(ParentType));
        }
        return descriptor_check.validateNameRole(role, field_value);
    }
    return self.validateAs(FieldType, field_value, seen);
}

fn validateAs(
    self: *const Self,
    comptime Target: type,
    value: anytype,
    seen: *VisitedMap,
) BuildError!void {
    const ValueType = @TypeOf(value);
    if (Target == @FieldType(Expression, "type_description")) return;
    if (comptime @typeInfo(Target) == .pointer and @typeInfo(Target).pointer.size == .one) {
        const Child = @typeInfo(Target).pointer.child;
        if (comptime @typeInfo(ValueType) == .pointer and
            @typeInfo(ValueType).pointer.size == .one and
            @typeInfo(ValueType).pointer.child == Child)
        {
            if (isStaticExpr(value)) return;
            const key = NodeKey.of(value);
            if (self.owned_ptrs.contains(key) or seen.contains(key)) return;
            try self.validateAs(Child, value.*, seen);
            try seen.put(self.arena.child_allocator, key, {});
            return;
        }
        return self.validateAs(Child, value, seen);
    }
    if (comptime @typeInfo(ValueType) == .pointer and @typeInfo(ValueType).pointer.size == .one and
        @typeInfo(Target) != .pointer and !isStringLike(ValueType))
    {
        if (isStaticExpr(value)) return;
        const key = NodeKey.of(value);
        if (self.owned_ptrs.contains(key) or seen.contains(key)) return;
        try self.validateAs(Target, value.*, seen);
        try seen.put(self.arena.child_allocator, key, {});
        return;
    }
    if (Target == Expression) return self.validateExpr(value, seen);
    if (Target == FunctionDeclaration.Modifier) return validateModifier(value);
    switch (@typeInfo(Target)) {
        .void, .bool, .int, .float, .@"enum" => {},
        .optional => |info| if (ValueType == @TypeOf(null))
            return
        else if (comptime @typeInfo(ValueType) == .optional) {
            if (value) |inner| try self.validateAs(info.child, inner, seen);
        } else try self.validateAs(info.child, value, seen),
        .pointer => |info| switch (info.size) {
            .slice => {
                if (info.child == u8) {
                    if (comptime !isStringLike(ValueType)) {
                        @compileError("Builder expected string, found " ++ @typeName(ValueType));
                    }
                    return;
                }
                if (comptime isTupleValue(ValueType)) {
                    const tup = if (@typeInfo(ValueType) == .pointer) value.* else value;
                    inline for (@typeInfo(@TypeOf(tup)).@"struct".field_names) |fname| {
                        try self.validateAs(info.child, @field(tup, fname), seen);
                    }
                    return;
                }
                const items = if (comptime isArrayPtr(ValueType)) value[0..] else value;
                if (items.len == 0) return;
                if (comptime @typeInfo(@TypeOf(items)).pointer.child == info.child) {
                    const key = NodeKey.of(items);
                    if (self.owned_ptrs.contains(key) or seen.contains(key)) return;
                    for (items) |item| try self.validateAs(info.child, item, seen);
                    try seen.put(self.arena.child_allocator, key, {});
                } else {
                    for (items) |item| try self.validateAs(info.child, item, seen);
                }
            },
            else => @compileError("Builder.validateAs unsupported pointer: " ++ @typeName(Target)),
        },
        .@"struct" => |info| {
            comptime checkStructFields(Target, ValueType);
            inline for (info.field_names, info.field_types) |name, FieldType| {
                if (@hasField(ValueType, name)) {
                    try self.validateField(Target, name, FieldType, @field(value, name), seen);
                }
            }
        },
        .@"union" => {
            if (comptime @typeInfo(ValueType) == .enum_literal) return;
            if (comptime @typeInfo(ValueType) == .@"struct") {
                const tag_name = comptime singleUnionField(Target, ValueType);
                return self.validateAs(@FieldType(Target, tag_name), @field(value, tag_name), seen);
            }
            switch (value) {
                inline else => |payload, tag| try self.validateAs(
                    @FieldType(Target, @tagName(tag)),
                    payload,
                    seen,
                ),
            }
        },
        else => @compileError("Builder.validateAs unsupported type: " ++ @typeName(Target)),
    }
}

fn validateModifier(value: anytype) LiteralError!void {
    const ValueType = @TypeOf(value);
    if (comptime @typeInfo(ValueType) == .enum_literal) return;
    if (comptime @typeInfo(ValueType) == .@"struct") {
        const tag_name = comptime singleUnionField(FunctionDeclaration.Modifier, ValueType);
        if (comptime std.mem.eql(u8, tag_name, "extern")) {
            const lib = @field(value, "extern");
            const LibType = @TypeOf(lib);
            const maybe_str: ?[]const u8 = if (LibType == @TypeOf(null))
                null
            else if (comptime @typeInfo(LibType) == .optional)
                if (lib) |inner| inner else null
            else
                lib;
            return descriptor_check.externLibrary(.{ .@"extern" = maybe_str }, true);
        }
        return;
    }
    return descriptor_check.externLibrary(value, true);
}

fn validateExpr(self: *const Self, value: anytype, seen: *VisitedMap) BuildError!void {
    const ValueType = @TypeOf(value);
    if (comptime @typeInfo(ValueType) == .@"struct") {
        const tag_name = comptime singleUnionField(Expression, ValueType);
        const tag = comptime @field(std.meta.Tag(Expression), tag_name);
        return self.validateExprVariant(tag, @field(value, tag_name), seen);
    }
    return switch (value) {
        inline else => |payload, tag| self.validateExprVariant(tag, payload, seen),
    };
}

fn validateExprVariant(
    self: *const Self,
    comptime tag: std.meta.Tag(Expression),
    payload: anytype,
    seen: *VisitedMap,
) BuildError!void {
    return switch (tag) {
        .integer_literal => Literal.validateIntegerLiteral(payload),
        .string_literal => Literal.validateStringLiteral(payload),
        .char_literal => Literal.validateCharLiteral(payload),
        .identifier, .enum_literal => Identifier.validate(payload),
        .error_set_type => self.validateStringList(payload),
        else => self.validateAs(@FieldType(Expression, @tagName(tag)), payload, seen),
    };
}

fn checkStructFields(comptime Target: type, comptime ValueType: type) void {
    if (@typeInfo(ValueType) != .@"struct") {
        @compileError("Builder expected struct for " ++ @typeName(Target) ++
            ", found " ++ @typeName(ValueType));
    }
    for (@typeInfo(ValueType).@"struct".field_names) |src_name| {
        if (!@hasField(Target, src_name)) {
            @compileError("unknown field '" ++ src_name ++ "' for " ++ @typeName(Target));
        }
    }
}

fn singleUnionField(comptime Target: type, comptime ValueType: type) []const u8 {
    const val_info = @typeInfo(ValueType).@"struct";
    if (val_info.is_tuple or val_info.field_names.len != 1) {
        @compileError("expected 1-field struct for union " ++ @typeName(Target) ++
            ", found " ++ @typeName(ValueType));
    }
    const tag_name = val_info.field_names[0];
    if (!@hasField(Target, tag_name)) {
        @compileError("unknown union variant '" ++ tag_name ++ "' for " ++ @typeName(Target));
    }
    return tag_name;
}

fn cloneAs(
    self: *Self,
    comptime Target: type,
    value: anytype,
    memo: *CloneMemo,
) BuildError!Target {
    const ValueType = @TypeOf(value);
    if (Target == @FieldType(Expression, "type_description")) return value;
    if (comptime @typeInfo(Target) == .pointer and @typeInfo(Target).pointer.size == .one) {
        const info = @typeInfo(Target).pointer;
        if (comptime !info.attrs.@"const") {
            @compileError("Builder.cloneAs expects const pointer, found " ++ @typeName(Target));
        }
        if (comptime @typeInfo(ValueType) == .pointer and
            @typeInfo(ValueType).pointer.size == .one and
            @typeInfo(ValueType).pointer.child == info.child)
        {
            if (isStaticExpr(value)) return value;
            const key = NodeKey.of(value);
            if (self.owned_ptrs.contains(key)) return value;
            if (memo.get(key)) |cached_addr| return @ptrFromInt(cached_addr);
            const boxed = try self.box(try self.cloneAs(info.child, value.*, memo));
            try memo.put(self.arena.child_allocator, key, @intFromPtr(boxed));
            return boxed;
        }
        return self.box(try self.cloneAs(info.child, value, memo));
    }
    if (comptime @typeInfo(ValueType) == .pointer and @typeInfo(ValueType).pointer.size == .one and
        @typeInfo(Target) != .pointer and !isStringLike(ValueType))
    {
        if (comptime @typeInfo(ValueType).pointer.child == Target) {
            if (isStaticExpr(value) or self.owned_ptrs.contains(NodeKey.of(value))) return value.*;
        }
        return self.cloneAs(Target, value.*, memo);
    }
    return switch (@typeInfo(Target)) {
        .void, .bool, .int, .float, .@"enum" => value,
        .optional => |info| if (ValueType == @TypeOf(null))
            null
        else if (comptime @typeInfo(ValueType) == .optional)
            (if (value) |inner| try self.cloneAs(info.child, inner, memo) else null)
        else
            try self.cloneAs(info.child, value, memo),
        .pointer => |info| switch (info.size) {
            .slice => slice_blk: {
                if (comptime info.sentinel_ptr != null) {
                    @compileError("Builder.cloneAs unsupported sentinel slice: " ++
                        @typeName(Target));
                }
                if (info.child == u8) break :slice_blk try self.dupeOwned(value);
                if (comptime isTupleValue(ValueType)) {
                    const tup = if (@typeInfo(ValueType) == .pointer) value.* else value;
                    const tup_info = @typeInfo(@TypeOf(tup)).@"struct";
                    if (tup_info.field_types.len == 0) break :slice_blk &.{};
                    const items = try self.allocator().alloc(info.child, tup_info.field_types.len);
                    inline for (tup_info.field_names, 0..) |fname, idx| {
                        items[idx] = try self.cloneAs(info.child, @field(tup, fname), memo);
                    }
                    try self.markOwnedSlice(items);
                    break :slice_blk items;
                }
                const src = if (comptime isArrayPtr(ValueType)) value[0..] else value;
                if (src.len == 0) break :slice_blk &.{};
                if (comptime @typeInfo(@TypeOf(src)).pointer.child == info.child) {
                    const key = NodeKey.of(src);
                    if (self.owned_ptrs.contains(key)) break :slice_blk src;
                    if (memo.get(key)) |cached_addr| {
                        const ptr: [*]const info.child = @ptrFromInt(cached_addr);
                        break :slice_blk ptr[0..src.len];
                    }
                    const items = try self.allocator().alloc(info.child, src.len);
                    for (src, items) |item, *slot| {
                        slot.* = try self.cloneAs(info.child, item, memo);
                    }
                    try self.markOwnedSlice(items);
                    try memo.put(self.arena.child_allocator, key, @intFromPtr(items.ptr));
                    break :slice_blk items;
                }
                const items = try self.allocator().alloc(info.child, src.len);
                for (src, items) |item, *slot| {
                    slot.* = try self.cloneAs(info.child, item, memo);
                }
                try self.markOwnedSlice(items);
                break :slice_blk items;
            },
            else => @compileError("Builder.cloneAs unsupported pointer: " ++ @typeName(Target)),
        },
        .@"struct" => |info| struct_blk: {
            var copied: Target = undefined;
            inline for (
                info.field_names,
                info.field_types,
                info.field_attrs,
            ) |field_name, FieldType, attrs| {
                @field(copied, field_name) = if (@hasField(ValueType, field_name))
                    try self.cloneAs(FieldType, @field(value, field_name), memo)
                else if (comptime attrs.defaultValue(FieldType)) |default_val|
                    default_val
                else
                    @compileError("missing required field '" ++ field_name ++ "' for " ++
                        @typeName(Target));
            }
            break :struct_blk copied;
        },
        .@"union" => |info| union_blk: {
            if (info.tag_type == null) {
                @compileError("Builder.cloneAs requires tagged union, found " ++ @typeName(Target));
            }
            if (comptime @typeInfo(ValueType) == .enum_literal) {
                break :union_blk @unionInit(Target, @tagName(value), {});
            }
            if (comptime @typeInfo(ValueType) == .@"struct") {
                const tag_name = comptime singleUnionField(Target, ValueType);
                break :union_blk @unionInit(
                    Target,
                    tag_name,
                    try self.cloneAs(@FieldType(Target, tag_name), @field(value, tag_name), memo),
                );
            }
            break :union_blk switch (value) {
                inline else => |payload, tag| @unionInit(
                    Target,
                    @tagName(tag),
                    try self.cloneAs(@FieldType(Target, @tagName(tag)), payload, memo),
                ),
            };
        },
        else => @compileError("Builder.cloneAs unsupported type: " ++ @typeName(Target)),
    };
}
