//! Optional arena-backed owning convenience facade that constructs ordinary `zast` descriptors.
//!
//! `Builder` does not introduce a second AST or emitter system: every method returns standard
//! `zast` descriptors (`*const Expression`, `*const Block`, `*const FunctionDeclaration`,
//! `Block.Statement`, etc.) that emit directly through `AstContext.emitChecked` or `emit`.
//!
//! ## Ownership and lifetimes
//!
//! `Builder` is a single-owner, non-copyable-by-convention wrapper around a
//! `std.heap.ArenaAllocator` and an arena-backed `Identifier.NameScope`.
//!
//! - Every owning constructor deeply copies built-in strings, slices, nested expressions,
//!   statements, blocks, parameters, fields, members, and declarations into the arena so
//!   mutating or popping caller stack buffers afterward never alters built descriptors.
//! - Every descriptor and slice allocated by `Builder` (`*const Expression`, `*const Block`,
//!   `*const FunctionDeclaration`, argument/element/field/statement slices, etc.) is tracked
//!   in an internal ownership set, keeping pointers address-stable and reusing already-owned
//!   subtrees, shared slices, and DAG expressions in `O(1)` without exponential re-cloning.
//!   Shared pointers and slices inside externally supplied DAGs are memoized within each call.
//! - Opaque `Expression.type_description` payloads (from `fromType` or `Expression.fromType`)
//!   retain their descriptor pointer; pass descriptors allocated by this `Builder` or keep
//!   custom descriptors alive until emission completes.
//! - `boolean`, `nullExpr`, and `undefExpr` return static, address-stable `*const Expression`
//!   pointers with zero allocation and cannot fail.
//! - `deinit` and `reset` invalidate every arena-backed pointer, slice, and fresh name
//!   previously returned by the builder (and `reset` clears the embedded `NameScope`).
//!
//! ## Escaping vs. validated raw spellings
//!
//! - `ident(raw_name)` and `stmtDecl(kind, raw_name, ...)` take raw, unescaped names and escape
//!   them via `Identifier.escape` (`"const"` → `@"const"`, `"a-b"` → `@"a-b"`).
//! - `identRaw(spelling)` and `stmtDeclRaw(kind, spelling, ...)` take already-formatted Zig
//!   spellings — such as return values of `freshName` / `reserveName` or primitives (`"u32"`,
//!   `"type"`, `"_"`) for `identRaw` — validate them, and copy them verbatim without
//!   double-escaping.
//! - Every owning constructor recursively validates externally supplied identifier, builtin,
//!   literal, field, parameter, member, and capture spellings before allocating persistent arena
//!   descriptors or deep-cloning inputs. Validation may allocate temporary traversal storage.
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
const EnumDeclaration = @import("EnumDeclaration.zig");
const Expression = @import("Expression.zig").Expression;
const Field = @import("Field.zig");
const FunctionDeclaration = @import("FunctionDeclaration.zig");
const Identifier = @import("Identifier.zig");
const Literal = @import("Literal.zig");
const StructDeclaration = @import("StructDeclaration.zig");
const UnionDeclaration = @import("UnionDeclaration.zig");
const Allocator = std.mem.Allocator;

/// This file is the owning builder struct.
const Self = @This();
const AllocError = Allocator.Error;
const IdentError = AllocError || Identifier.Error;
const LitError = AllocError || Literal.Error;
const BuildError = AllocError || Identifier.Error || Literal.Error;
const FreshError = IdentError || errors.IndexError;

const OwnedKey = struct {
    type_key: usize,
    addr: usize,
    len: usize,
};
const VisitedMap = std.AutoHashMapUnmanaged(OwnedKey, void);
const CloneMemo = std.AutoHashMapUnmanaged(OwnedKey, usize);

const true_expr: Expression = Literal.boolean(true);
const false_expr: Expression = Literal.boolean(false);
const null_expr: Expression = Literal.nullValue();
const undef_expr: Expression = Literal.undefinedValue();

/// Pointer kind selector reused from `Expression.pointer_type`.
pub const PointerKind = @FieldType(@FieldType(Expression, "pointer_type"), "kind");
/// Binding kind selector (`constant` or `variable`) reused from `Declaration`.
pub const BindingKind = @FieldType(Declaration, "kind");

/// Optional qualifiers and pointer form for `ptrType`.
pub const PointerTypeOptions = struct {
    /// `.single` (`*T`), `.{ .many = sentinel }` (`[*]T` / `[*:s]T`), or `.c` (`[*c]T`).
    kind: PointerKind = .single,
    /// Emit `const` on the pointee type.
    is_const: bool = false,
    /// Emit `volatile` on the pointer type.
    is_volatile: bool = false,
    /// Emit `allowzero` on the pointer type (leave `false` for `.c`).
    is_allowzero: bool = false,
    /// Optional `align(...)` expression.
    alignment: ?*const Expression = null,
};

/// Optional qualifiers and sentinel for `sliceType`.
pub const SliceTypeOptions = struct {
    /// Optional terminator expression (`[:sentinel]T`); `null` omits `:sentinel`.
    sentinel: ?*const Expression = null,
    /// Emit `const` on the slice element type.
    is_const: bool = false,
    /// Emit `volatile` on the slice pointer.
    is_volatile: bool = false,
    /// Emit `allowzero` on the slice pointer.
    is_allowzero: bool = false,
    /// Optional `align(...)` expression.
    alignment: ?*const Expression = null,
};

/// Optional upper bound and sentinel for `slice`.
pub const SliceOptions = struct {
    /// Exclusive upper bound (`base[start..end]`); `null` emits an open slice.
    end: ?*const Expression = null,
    /// Optional terminator (`base[start..end :sentinel]`); `null` omits `:sentinel`.
    sentinel: ?*const Expression = null,
};

/// One named field entry for `structInit`.
pub const StructInitField = struct {
    /// Raw field name, escaped via `Identifier.escape` into the builder arena.
    name: []const u8,
    /// Value expression assigned to this field (deep-copied if not already owned by this builder).
    value: *const Expression,
};

/// Optional explicit type and trailing-comma setting for `structInit` and `arrayInit`.
pub const InitOptions = struct {
    /// Explicit initializer type (`Type{ ... }`); `null` emits `.{ ... }`.
    type_expression: ?*const Expression = null,
    /// Append a trailing comma on non-empty initializers so `zig fmt` wraps items.
    trailing_comma: bool = false,
};

/// Optional captures for value-producing `ifExpr`.
pub const IfExprOptions = struct {
    /// Optional payload capture `|name|` or `|*name|`; its name is escaped via `escapeCapture`.
    payload_capture: ?ControlFlow.Capture = null,
    /// Optional error capture identifier after `else`; escaped via `escapeCapture`.
    else_capture: ?[]const u8 = null,
};

/// Optional captures and fallback branch for `stmtIf`.
pub const IfOptions = struct {
    /// Optional payload capture `|name|` or `|*name|`; its name is escaped via `escapeCapture`.
    payload_capture: ?ControlFlow.Capture = null,
    /// Optional error capture identifier after `else`; escaped via `escapeCapture`.
    else_capture: ?[]const u8 = null,
    /// Optional `else` branch; deeply copied into the builder arena when present.
    else_body: ?ControlFlow.Body = null,
};

/// Optional label, inline flag, and fallback branch for `stmtFor`.
pub const ForOptions = struct {
    /// Optional loop label (`label: for ...`), escaped via `Identifier.escape`.
    label: ?[]const u8 = null,
    /// Emit `inline for` when `true`.
    is_inline: bool = false,
    /// Optional `else` branch; deeply copied into the builder arena when present.
    else_body: ?ControlFlow.Body = null,
};

/// Optional label, modifiers, captures, continue clause, and fallback branch for `stmtWhile`.
pub const WhileOptions = struct {
    /// Optional loop label (`label: while ...`), escaped via `Identifier.escape`.
    label: ?[]const u8 = null,
    /// Emit `inline while` when `true`.
    is_inline: bool = false,
    /// Optional payload capture `|name|` or `|*name|`; its name is escaped via `escapeCapture`.
    payload_capture: ?ControlFlow.Capture = null,
    /// Optional `: (...)` continue clause; deeply copied into the builder arena when present.
    continue_expression: ?ControlFlow.ContinueExpression = null,
    /// Optional error capture identifier after `else`; escaped via `escapeCapture`.
    else_capture: ?[]const u8 = null,
    /// Optional `else` branch; deeply copied into the builder arena when present.
    else_body: ?ControlFlow.Body = null,
};

/// Optional label and trailing-comma setting for `switchExpr` and `stmtSwitch`.
pub const SwitchOptions = struct {
    /// Optional switch label (`label: switch ...`), escaped via `Identifier.escape`.
    label: ?[]const u8 = null,
    /// Emit a trailing comma after the final prong when `prongs.len != 0`.
    trailing_comma: bool = true,
};

/// Optional `inline` flag and payload capture for `switchProng` and `switchElse`.
pub const SwitchProngOptions = struct {
    /// Emit `inline` before the prong items or `else`.
    is_inline: bool = false,
    /// Optional payload capture `|name|` or `|*name|` after `=>`; escaped via `escapeCapture`.
    capture: ?ControlFlow.Capture = null,
};

/// Optional modifiers for `param`.
pub const ParamOptions = struct {
    /// Require this parameter at compile time (`comptime`).
    is_comptime: bool = false,
    /// Mark this parameter `noalias` (cannot be combined with `is_comptime = true`).
    is_noalias: bool = false,
    /// Emit `anytype` instead of an explicit `type_expression` (leave `type_expr == null`).
    is_anytype: bool = false,
};

/// Optional modifier, error-set, alignment, and calling-convention settings for `funcWithOptions`.
pub const FuncOptions = struct {
    /// Function-level modifier (`inline`, `noinline`, `export`, or `extern`).
    ///
    /// Unlike raw `FunctionDeclaration.modifier` (which expects a pre-quoted Zig string literal
    /// such as `"\"c\""`), a non-null `.@"extern"` payload here takes raw library bytes (for
    /// example `"c"`) that `funcWithOptions` quotes and escapes into the builder arena.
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
/// Returns an already-escaped spelling; pass it to `stmtDeclRaw` and `identRaw`.
pub fn reserveName(self: *Self, raw_name: []const u8) IdentError![]const u8 {
    return self.scope.reserve(self.allocator(), raw_name);
}

/// Generate the next deterministic unused identifier `{raw_prefix}_{counter}` in this builder.
///
/// Returns an already-escaped spelling (for example `"tmp_0"` or `@"a-b_0"`); pass it to
/// `stmtDeclRaw` and `identRaw` to avoid double-escaping.
pub fn freshName(self: *Self, raw_prefix: []const u8) FreshError![]const u8 {
    return self.scope.fresh(self.allocator(), raw_prefix);
}

/// Allocate an escaped identifier expression from `raw_name` (`"const"` → `@"const"`).
///
/// Use `identRaw` instead for already-escaped spellings (from `freshName`/`reserveName`),
/// Zig primitives (`"u32"`, `"type"`, `"usize"`), or the discard `"_"`.
pub fn ident(self: *Self, raw_name: []const u8) IdentError!*const Expression {
    return self.box(Expression{ .identifier = try Identifier.escape(self.allocator(), raw_name) });
}

/// Validate an already-formatted identifier `spelling` and allocate its `Expression`.
///
/// Preserves primitives (`"u32"`, `"type"`, `"bool"`, `"void"`, `"usize"`), discard `"_"`,
/// and pre-escaped `@"..."` spellings while rejecting keywords and multi-token input.
pub fn identRaw(self: *Self, spelling: []const u8) IdentError!*const Expression {
    try Identifier.validate(spelling);
    return self.box(Expression{ .identifier = try self.allocator().dupe(u8, spelling) });
}

/// Allocate an enum literal `.name` expression, escaping `raw_name` into the arena.
pub fn enumLit(self: *Self, raw_name: []const u8) IdentError!*const Expression {
    return self.box(Expression{
        .enum_literal = try Identifier.escape(self.allocator(), raw_name),
    });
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
    const expr = try Literal.int(self.allocator(), value);
    if (expr == .unary) {
        try self.owned_ptrs.put(self.allocator(), ptrKey(expr.unary.operand), {});
    }
    return self.box(expr);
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
    return self.box(try Literal.string(self.allocator(), raw_bytes));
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
    return &null_expr;
}

/// Return a static, zero-allocation `undefined` expression pointer.
pub fn undefExpr() *const Expression {
    return &undef_expr;
}

/// Allocate an array type `[length]child_type` or `[length:sentinel]child_type`.
pub fn arrayType(
    self: *Self,
    length: *const Expression,
    child_type: *const Expression,
    sentinel: ?*const Expression,
) BuildError!*const Expression {
    return self.box(try self.importOwned(Expression{ .array_type = .{
        .length = length,
        .child_type = child_type,
        .sentinel = sentinel,
    } }));
}

/// Allocate a pointer type (`*T`, `*const T`, `[*]T`, `[*:s]T`, `[*c]T`, with optional qualifiers).
pub fn ptrType(
    self: *Self,
    child_type: *const Expression,
    options: PointerTypeOptions,
) BuildError!*const Expression {
    return self.box(try self.importOwned(Expression{ .pointer_type = .{
        .child_type = child_type,
        .kind = options.kind,
        .is_const = options.is_const,
        .is_volatile = options.is_volatile,
        .is_allowzero = options.is_allowzero,
        .alignment = options.alignment,
    } }));
}

/// Allocate a slice type (`[]T`, `[]const T`, `[:sentinel]T`, with optional qualifiers).
pub fn sliceType(
    self: *Self,
    child_type: *const Expression,
    options: SliceTypeOptions,
) BuildError!*const Expression {
    return self.box(try self.importOwned(Expression{ .slice_type = .{
        .child_type = child_type,
        .sentinel = options.sentinel,
        .is_const = options.is_const,
        .is_volatile = options.is_volatile,
        .is_allowzero = options.is_allowzero,
        .alignment = options.alignment,
    } }));
}

/// Allocate an optional type `?child_type`.
pub fn optType(self: *Self, child_type: *const Expression) BuildError!*const Expression {
    return self.box(try self.importOwned(Expression{ .optional_type = child_type }));
}

/// Allocate an inline error set `error{ ... }`, escaping each raw name into the arena.
pub fn errorSetType(self: *Self, raw_names: []const []const u8) IdentError!*const Expression {
    for (raw_names) |raw_name| try validateRawName(raw_name);
    const names = try self.allocator().alloc([]const u8, raw_names.len);
    for (raw_names, names) |raw_name, *slot| {
        slot.* = try Identifier.escape(self.allocator(), raw_name);
    }
    try self.markOwnedSlice(names);
    return self.box(Expression{ .error_set_type = names });
}

/// Allocate an explicit error union type `error_set!payload_type`.
pub fn errorUnionType(
    self: *Self,
    error_set: *const Expression,
    payload_type: *const Expression,
) BuildError!*const Expression {
    return self.box(try self.importOwned(Expression{ .error_union_type = .{
        .error_set = error_set,
        .payload_type = payload_type,
    } }));
}

/// Wrap an arena-backed descriptor pointer (`*const StructDeclaration`, etc.) as a type expression.
///
/// The wrapped descriptor pointer is opaque and is retained rather than deep-copied; pass a
/// descriptor built by this `Builder` or keep it alive until emission completes.
pub fn fromType(self: *Self, descriptor_ptr: anytype) AllocError!*const Expression {
    return self.box(Expression.fromType(descriptor_ptr));
}

/// Allocate a binary expression `left op right`.
pub fn binary(
    self: *Self,
    operator: Expression.BinaryOperator,
    left: *const Expression,
    right: *const Expression,
) BuildError!*const Expression {
    return self.box(try self.importOwned(Expression{ .binary = .{
        .operator = operator,
        .left = left,
        .right = right,
    } }));
}

/// Allocate a prefix unary expression `op operand` (including `.address_of` for `&operand`).
pub fn unary(
    self: *Self,
    operator: Expression.UnaryOperator,
    operand: *const Expression,
) BuildError!*const Expression {
    return self.box(try self.importOwned(Expression{ .unary = .{
        .operator = operator,
        .operand = operand,
    } }));
}

/// Allocate an explicitly parenthesized `(inner)` expression.
pub fn grouped(self: *Self, inner: *const Expression) BuildError!*const Expression {
    return self.box(try self.importOwned(Expression{ .grouped = inner }));
}

/// Allocate a field access `base.name`, escaping `raw_name` into the arena.
pub fn field(
    self: *Self,
    base: *const Expression,
    raw_name: []const u8,
) BuildError!*const Expression {
    try self.validateSingle(base);
    const escaped = try Identifier.escape(self.allocator(), raw_name);
    return self.box(Expression{ .field_access = .{
        .base = try self.cloneSingle(base),
        .name = escaped,
    } });
}

/// Allocate an array or slice index expression `base[index_expr]`.
pub fn index(
    self: *Self,
    base: *const Expression,
    index_expr: *const Expression,
) BuildError!*const Expression {
    return self.box(try self.importOwned(Expression{ .array_access = .{
        .base = base,
        .index = index_expr,
    } }));
}

/// Allocate a sub-slice expression `base[start..]`, `base[start..end]`, or `base[start..end :s]`.
pub fn slice(
    self: *Self,
    base: *const Expression,
    start: *const Expression,
    options: SliceOptions,
) BuildError!*const Expression {
    return self.box(try self.importOwned(Expression{ .slice = .{
        .base = base,
        .start = start,
        .end = options.end,
        .sentinel = options.sentinel,
    } }));
}

/// Allocate a pointer dereference `base.*`.
pub fn deref(self: *Self, base: *const Expression) BuildError!*const Expression {
    return self.box(try self.importOwned(Expression{ .deref = base }));
}

/// Allocate an optional unwrap `base.?`.
pub fn unwrap(self: *Self, base: *const Expression) BuildError!*const Expression {
    return self.box(try self.importOwned(Expression{ .unwrap_optional = base }));
}

/// Allocate an error propagation expression `try operand`.
pub fn tryExpr(self: *Self, operand: *const Expression) BuildError!*const Expression {
    return self.box(try self.importOwned(Expression{ .@"try" = operand }));
}

/// Allocate a function or method call `callee(arguments...)`, deep-copying `arguments`.
pub fn call(
    self: *Self,
    callee: *const Expression,
    arguments: []const *const Expression,
) BuildError!*const Expression {
    try self.validateSingle(.{ callee, arguments });
    var memo: CloneMemo = .empty;
    defer memo.deinit(self.arena.child_allocator);
    return self.box(Expression{ .call = .{
        .callee = try self.cloneValue(callee, &memo),
        .arguments = try self.copyExprsWithMemo(arguments, &memo),
    } });
}

/// Validate `builtin_name` via `Identifier.validateBuiltin` and allocate `@builtin(args...)`.
pub fn builtinCall(
    self: *Self,
    builtin_name: []const u8,
    arguments: []const *const Expression,
) BuildError!*const Expression {
    try Identifier.validateBuiltin(builtin_name);
    try self.validateSingle(arguments);
    var memo: CloneMemo = .empty;
    defer memo.deinit(self.arena.child_allocator);
    return self.box(Expression{ .builtin_call = .{
        .name = try self.dupeOwned(builtin_name),
        .arguments = try self.copyExprsWithMemo(arguments, &memo),
    } });
}

/// Allocate a named struct initializer `.{ .field = value }` or `Type{ ... }`.
///
/// Escapes each field name and deep-copies field values into the arena.
pub fn structInit(
    self: *Self,
    fields: []const StructInitField,
    options: InitOptions,
) BuildError!*const Expression {
    var seen: VisitedMap = .empty;
    defer seen.deinit(self.arena.child_allocator);
    try self.validateValue(options.type_expression, &seen);
    for (fields) |entry| {
        try validateRawName(entry.name);
        try self.validateValue(entry.value, &seen);
    }

    var memo: CloneMemo = .empty;
    defer memo.deinit(self.arena.child_allocator);
    const copied = try self.allocator().alloc(Expression.InitializerField, fields.len);
    for (fields, copied) |entry, *slot| {
        slot.* = .{
            .name = try Identifier.escape(self.allocator(), entry.name),
            .value = try self.cloneExprValueWithMemo(entry.value, &memo),
        };
    }
    try self.markOwnedSlice(copied);
    return self.box(Expression{ .struct_init = .{
        .type_expression = try self.cloneValue(options.type_expression, &memo),
        .fields = copied,
        .trailing_comma = options.trailing_comma,
    } });
}

/// Allocate a positional array/tuple initializer `.{ a, b }` or `[2]u8{ a, b }`.
///
/// Deep-copies `elements` into the arena.
pub fn arrayInit(
    self: *Self,
    elements: []const *const Expression,
    options: InitOptions,
) BuildError!*const Expression {
    try self.validateSingle(.{ options.type_expression, elements });
    var memo: CloneMemo = .empty;
    defer memo.deinit(self.arena.child_allocator);
    return self.box(Expression{ .array_init = .{
        .type_expression = try self.cloneValue(options.type_expression, &memo),
        .elements = try self.copyExprsWithMemo(elements, &memo),
        .trailing_comma = options.trailing_comma,
    } });
}

/// Allocate a value-producing conditional `if (cond) then_expr else else_expr`.
pub fn ifExpr(
    self: *Self,
    condition: *const Expression,
    then_expression: *const Expression,
    else_expression: *const Expression,
    options: IfExprOptions,
) BuildError!*const Expression {
    if (options.payload_capture) |cap| try validateRawName(cap.name);
    if (options.else_capture) |name| try validateRawName(name);
    try self.validateSingle(.{ condition, then_expression, else_expression });
    const node = try self.box(try self.cloneSingle(ControlFlow.IfExpression{
        .condition = condition,
        .payload_capture = try self.escapeOptCapture(options.payload_capture),
        .then_expression = then_expression,
        .else_capture = try self.escapeOptName(options.else_capture, true),
        .else_expression = else_expression,
    }));
    return self.box(Expression{ .@"if" = node });
}

/// Allocate `left orelse right`, deep-copying operands into the arena.
pub fn orelseExpr(
    self: *Self,
    left: *const Expression,
    right: *const Expression,
) BuildError!*const Expression {
    return self.box(try self.importOwned(Expression{ .@"orelse" = .{
        .left = left,
        .right = right,
    } }));
}

/// Allocate `left catch [|capture|] right`, escaping `raw_capture` when non-null.
pub fn catchExpr(
    self: *Self,
    left: *const Expression,
    raw_capture: ?[]const u8,
    right: *const Expression,
) BuildError!*const Expression {
    if (raw_capture) |name| try validateRawName(name);
    try self.validateSingle(.{ left, right });
    return self.box(try self.cloneSingle(Expression{ .@"catch" = .{
        .left = left,
        .capture = try self.escapeOptName(raw_capture, true),
        .right = right,
    } }));
}

/// Allocate `comptime operand`, deep-copying `operand` into the arena.
pub fn comptimeExpr(self: *Self, operand: *const Expression) BuildError!*const Expression {
    return self.box(Expression{ .@"comptime" = try self.importOwned(operand) });
}

/// Allocate a block expression `[label:] { ... }` from `body`, deep-copying into the arena.
pub fn blockExpr(self: *Self, body: *const Block) BuildError!*const Expression {
    return self.box(Expression{ .block = try self.importOwned(body) });
}

/// Allocate `return [value]` as a `noreturn` expression, deep-copying `value` into the arena.
pub fn returnExpr(self: *Self, value: ?*const Expression) BuildError!*const Expression {
    return self.box(Expression{ .@"return" = try self.importOwned(value) });
}

/// Allocate `break [:label] [value]` as a `noreturn` expression, escaping `raw_label`.
pub fn breakExpr(
    self: *Self,
    raw_label: ?[]const u8,
    value: ?*const Expression,
) BuildError!*const Expression {
    return self.jumpExpr(.@"break", raw_label, value);
}

/// Allocate `continue [:label] [value]` as a `noreturn` expression, escaping `raw_label`.
pub fn continueExpr(
    self: *Self,
    raw_label: ?[]const u8,
    value: ?*const Expression,
) BuildError!*const Expression {
    return self.jumpExpr(.@"continue", raw_label, value);
}

fn jumpExpr(
    self: *Self,
    comptime tag: std.meta.Tag(Expression),
    raw_label: ?[]const u8,
    value: ?*const Expression,
) BuildError!*const Expression {
    if (raw_label) |name| try validateRawName(name);
    const copied_val = try self.importOptExprValue(value);
    const jmp = try self.box(Block.Jump{
        .label = try self.escapeOptName(raw_label, false),
        .value = copied_val,
    });
    return self.box(@unionInit(Expression, @tagName(tag), jmp));
}

/// Build a `ControlFlow.SwitchCaseItem.expression` item, deep-copying into the arena.
pub fn switchItemExpr(
    self: *Self,
    expression: *const Expression,
) BuildError!ControlFlow.SwitchCaseItem {
    return .{ .expression = try self.importExprValue(expression) };
}

/// Build a `ControlFlow.SwitchCaseItem.range` (`start...end`), deep-copying bounds.
pub fn switchItemRange(
    self: *Self,
    start: *const Expression,
    end: *const Expression,
) BuildError!ControlFlow.SwitchCaseItem {
    const first, const second = try self.importExprPair(start, end);
    return .{ .range = .{ .start = first, .end = second } };
}

/// Build a match `ControlFlow.SwitchProng`, deep-copying items/body and escaping capture.
pub fn switchProng(
    self: *Self,
    items: []const ControlFlow.SwitchCaseItem,
    body: ControlFlow.Body,
    options: SwitchProngOptions,
) BuildError!ControlFlow.SwitchProng {
    return self.buildSwitchProng(false, items, body, options);
}

/// Build an `else` `ControlFlow.SwitchProng`, deep-copying `body` and escaping capture.
pub fn switchElse(
    self: *Self,
    body: ControlFlow.Body,
    options: SwitchProngOptions,
) BuildError!ControlFlow.SwitchProng {
    return self.buildSwitchProng(true, &.{}, body, options);
}

fn buildSwitchProng(
    self: *Self,
    is_else: bool,
    items: []const ControlFlow.SwitchCaseItem,
    body: ControlFlow.Body,
    options: SwitchProngOptions,
) BuildError!ControlFlow.SwitchProng {
    if (options.capture) |cap| try validateRawName(cap.name);
    try self.validateSingle(.{ items, body });
    return self.cloneSingle(ControlFlow.SwitchProng{
        .is_inline = options.is_inline,
        .items = items,
        .is_else = is_else,
        .capture = try self.escapeOptCapture(options.capture),
        .body = body,
    });
}

/// Allocate a `switch` expression `[label:] switch (cond) { prongs... }`.
pub fn switchExpr(
    self: *Self,
    condition: *const Expression,
    prongs: []const ControlFlow.SwitchProng,
    options: SwitchOptions,
) BuildError!*const Expression {
    const switch_node = try self.buildSwitch(condition, prongs, options);
    return self.box(Expression{ .@"switch" = try self.box(switch_node) });
}

/// Build a `switch` statement `[label:] switch (cond) { prongs... }`.
pub fn stmtSwitch(
    self: *Self,
    condition: *const Expression,
    prongs: []const ControlFlow.SwitchProng,
    options: SwitchOptions,
) BuildError!Block.Statement {
    return .{ .@"switch" = try self.buildSwitch(condition, prongs, options) };
}

fn buildSwitch(
    self: *Self,
    condition: *const Expression,
    prongs: []const ControlFlow.SwitchProng,
    options: SwitchOptions,
) BuildError!ControlFlow.Switch {
    if (options.label) |name| try validateRawName(name);
    try self.validateSingle(.{ condition, prongs });
    return self.cloneSingle(ControlFlow.Switch{
        .label = try self.escapeOptName(options.label, false),
        .condition = condition,
        .prongs = prongs,
        .trailing_comma = options.trailing_comma,
    });
}

/// Wrap an expression as an expression statement (`expr;`), deep-copying into the arena.
pub fn stmtExpr(self: *Self, expression: *const Expression) BuildError!Block.Statement {
    return .{ .expression = try self.importExprValue(expression) };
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
    return self.stmtBinding(kind, false, raw_name, type_expression, value, false);
}

/// Build a local `const`/`var` statement from a pre-formatted spelling (for example `freshName`).
///
/// Validates `spelling` as a legal binding identifier (rejecting keywords, bare `_`, and bare
/// primitives) and copies it verbatim without double-escaping.
pub fn stmtDeclRaw(
    self: *Self,
    kind: BindingKind,
    spelling: []const u8,
    type_expression: ?*const Expression,
    value: *const Expression,
) BuildError!Block.Statement {
    return self.stmtBinding(kind, false, spelling, type_expression, value, true);
}

/// Build a local `comptime var name[: type] = value;` statement, escaping `raw_name`.
pub fn stmtComptimeVar(
    self: *Self,
    raw_name: []const u8,
    type_expression: ?*const Expression,
    value: *const Expression,
) BuildError!Block.Statement {
    return self.stmtBinding(.variable, true, raw_name, type_expression, value, false);
}

/// Build a local `comptime var` statement from a pre-formatted spelling (for example `freshName`).
pub fn stmtComptimeVarRaw(
    self: *Self,
    spelling: []const u8,
    type_expression: ?*const Expression,
    value: *const Expression,
) BuildError!Block.Statement {
    return self.stmtBinding(.variable, true, spelling, type_expression, value, true);
}

fn stmtBinding(
    self: *Self,
    kind: BindingKind,
    is_comptime: bool,
    name: []const u8,
    type_expression: ?*const Expression,
    value: *const Expression,
    raw_spelling: bool,
) BuildError!Block.Statement {
    if (raw_spelling) try validateBindingSpelling(name) else try validateRawName(name);
    try self.validateSingle(.{ type_expression, value });
    const owned_name = if (raw_spelling)
        try self.dupeOwned(name)
    else
        try self.escapeName(name, false);
    var decl_val = try self.cloneDeclValue(kind, type_expression, value);
    decl_val.is_comptime = is_comptime;
    return .{ .declaration = .{ .name = owned_name, .declaration = decl_val } };
}

/// Build an assignment statement (`target = value;`), deep-copying into the arena.
pub fn stmtAssign(
    self: *Self,
    target: *const Expression,
    value: *const Expression,
) BuildError!Block.Statement {
    return self.stmtAssignOp(null, target, value);
}

/// Build a compound assignment statement (`target op= value;`), deep-copying into the arena.
pub fn stmtCompoundAssign(
    self: *Self,
    operator: Block.CompoundAssignOperator,
    target: *const Expression,
    value: *const Expression,
) BuildError!Block.Statement {
    return self.stmtAssignOp(operator, target, value);
}

fn stmtAssignOp(
    self: *Self,
    operator: ?Block.CompoundAssignOperator,
    target: *const Expression,
    value: *const Expression,
) BuildError!Block.Statement {
    const lhs, const rhs = try self.importExprPair(target, value);
    return .{ .assignment = .{ .operator = operator, .target = lhs, .value = rhs } };
}

/// Build a `comptime { ... }` or `comptime stmt;` statement, deep-copying `body`.
pub fn stmtComptime(self: *Self, body: ControlFlow.Body) BuildError!Block.Statement {
    return .{ .@"comptime" = try self.importOwned(body) };
}

/// Build a `defer { ... }` or `defer stmt;` statement, deep-copying `body`.
pub fn stmtDefer(self: *Self, body: ControlFlow.Body) BuildError!Block.Statement {
    return .{ .@"defer" = try self.importOwned(body) };
}

/// Build an `errdefer { ... }` or `errdefer stmt;` statement, deep-copying `body`.
pub fn stmtErrdefer(self: *Self, body: ControlFlow.Body) BuildError!Block.Statement {
    return .{ .@"errdefer" = try self.importOwned(body) };
}

/// Build a `return;` (`value == null`) or `return value;` statement, deep-copying into the arena.
pub fn stmtReturn(self: *Self, value: ?*const Expression) BuildError!Block.Statement {
    return .{ .return_value = try self.importOptExprValue(value) };
}

/// Build a `break;` (`value == null`) or `break value;` statement, deep-copying into the arena.
pub fn stmtBreak(self: *Self, value: ?*const Expression) BuildError!Block.Statement {
    return .{ .@"break" = try self.importOptExprValue(value) };
}

/// Build a `continue;` statement.
pub fn stmtContinue() Block.Statement {
    return .{ .@"continue" = {} };
}

/// Build a `break :label [value];` statement, escaping `raw_label` and deep-copying `value`.
pub fn stmtLabeledBreak(
    self: *Self,
    raw_label: []const u8,
    value: ?*const Expression,
) BuildError!Block.Statement {
    return self.stmtLabeledJump(.labeled_break, raw_label, value);
}

/// Build a `continue :label [value];` statement, escaping `raw_label` and deep-copying `value`.
pub fn stmtLabeledContinue(
    self: *Self,
    raw_label: []const u8,
    value: ?*const Expression,
) BuildError!Block.Statement {
    return self.stmtLabeledJump(.labeled_continue, raw_label, value);
}

fn stmtLabeledJump(
    self: *Self,
    comptime tag: std.meta.Tag(Block.Statement),
    raw_label: []const u8,
    value: ?*const Expression,
) BuildError!Block.Statement {
    try validateRawName(raw_label);
    const copied_val = try self.importOptExprValue(value);
    const label = try self.escapeName(raw_label, false);
    return @unionInit(Block.Statement, @tagName(tag), .{ .label = label, .value = copied_val });
}

/// Allocate a statement `Block`, validating embedded names and deep-copying `statements`.
pub fn block(self: *Self, statements: []const Block.Statement) BuildError!*const Block {
    return self.box(Block{ .statements = try self.importOwned(statements) });
}

/// Allocate a labeled `Block` (`label: { ... }`), escaping `raw_label` and deep-copying statements.
pub fn labeledBlock(
    self: *Self,
    raw_label: []const u8,
    statements: []const Block.Statement,
) BuildError!*const Block {
    try validateRawName(raw_label);
    const copied_stmts = try self.importOwned(statements);
    return self.box(Block{
        .label = try self.escapeName(raw_label, false),
        .statements = copied_stmts,
    });
}

/// Wrap `statements` as a nested `{ ... }` statement, validating and deep-copying them.
pub fn stmtBlock(self: *Self, statements: []const Block.Statement) BuildError!Block.Statement {
    return .{ .block = try self.block(statements) };
}

/// Deep-copy `statements` into an arena-backed `ControlFlow.Body.block`.
pub fn bodyBlock(self: *Self, statements: []const Block.Statement) BuildError!ControlFlow.Body {
    return .{ .block = (try self.block(statements)).* };
}

/// Validate and deep-copy a single `statement` in the arena as `ControlFlow.Body.statement`.
pub fn bodyStmt(self: *Self, statement: Block.Statement) BuildError!ControlFlow.Body {
    return .{ .statement = try self.box(try self.importOwned(statement)) };
}

/// Wrap an expression as a `ControlFlow.Body.statement` (handy for `switch` prong targets).
pub fn bodyExpr(self: *Self, expression: *const Expression) BuildError!ControlFlow.Body {
    return self.bodyStmt(try self.stmtExpr(expression));
}

/// Build a `ControlFlow.ForInput.expression` operand, deep-copying into the arena.
pub fn forInputExpr(self: *Self, expression: *const Expression) BuildError!ControlFlow.ForInput {
    return .{ .expression = try self.importExprValue(expression) };
}

/// Build a `ControlFlow.ForInput.range` operand (`start..` or `start..end`), deep-copying inputs.
pub fn forInputRange(
    self: *Self,
    start: *const Expression,
    end: ?*const Expression,
) BuildError!ControlFlow.ForInput {
    const first, const second = try self.importExprPair(start, end);
    return .{ .range = .{ .start = first, .end = second } };
}

/// Build a statement conditional `if (cond) then_body [else else_body]`, deep-copying into arena.
pub fn stmtIf(
    self: *Self,
    condition: *const Expression,
    then_body: ControlFlow.Body,
    options: IfOptions,
) BuildError!Block.Statement {
    if (options.payload_capture) |cap| try validateRawName(cap.name);
    if (options.else_capture) |name| try validateRawName(name);
    try self.validateSingle(.{ condition, then_body, options.else_body });
    return self.cloneSingle(Block.Statement{ .@"if" = .{
        .condition = condition,
        .payload_capture = try self.escapeOptCapture(options.payload_capture),
        .then_body = then_body,
        .else_capture = try self.escapeOptName(options.else_capture, true),
        .else_body = options.else_body,
    } });
}

/// Build a `for` (or `inline for` via `.{ .is_inline = true }`) statement.
///
/// Deep-copies inputs and bodies into the arena and escapes capture names via `escapeCapture`.
pub fn stmtFor(
    self: *Self,
    inputs: []const ControlFlow.ForInput,
    captures: []const ControlFlow.Capture,
    body: ControlFlow.Body,
    options: ForOptions,
) BuildError!Block.Statement {
    if (options.label) |name| try validateRawName(name);
    try self.validateSingle(.{ inputs, body, options.else_body });
    for (captures) |capture| try validateRawName(capture.name);
    const copied_captures = try self.allocator().alloc(ControlFlow.Capture, captures.len);
    for (captures, copied_captures) |capture, *slot| slot.* = try self.escapeCapture(capture);
    try self.markOwnedSlice(copied_captures);
    return self.cloneSingle(Block.Statement{ .@"for" = .{
        .label = try self.escapeOptName(options.label, false),
        .is_inline = options.is_inline,
        .inputs = inputs,
        .captures = copied_captures,
        .body = body,
        .else_body = options.else_body,
    } });
}

/// Build a `while` (or `inline while`) statement, deep-copying bodies and escaping captures.
pub fn stmtWhile(
    self: *Self,
    condition: *const Expression,
    body: ControlFlow.Body,
    options: WhileOptions,
) BuildError!Block.Statement {
    if (options.label) |name| try validateRawName(name);
    if (options.payload_capture) |cap| try validateRawName(cap.name);
    if (options.else_capture) |name| try validateRawName(name);
    try self.validateSingle(.{ condition, options.continue_expression, body, options.else_body });
    const cont_ptr: ?*const ControlFlow.ContinueExpression =
        if (options.continue_expression) |*clause| clause else null;
    return self.cloneSingle(Block.Statement{ .@"while" = .{
        .label = try self.escapeOptName(options.label, false),
        .is_inline = options.is_inline,
        .condition = condition,
        .payload_capture = try self.escapeOptCapture(options.payload_capture),
        .continue_expression = cont_ptr,
        .body = body,
        .else_capture = try self.escapeOptName(options.else_capture, true),
        .else_body = options.else_body,
    } });
}

/// Build a `FunctionDeclaration.Parameter`, escaping non-null `raw_name` via `escapeCapture`.
///
/// Preserves `"_"` for unused parameters and `null` for unnamed function-type parameters.
/// Set `options.is_comptime`, `options.is_noalias`, or `options.is_anytype` for parameter
/// modifiers (`is_comptime` and `is_noalias` cannot both be `true` during validation or emission).
pub fn param(
    self: *Self,
    raw_name: ?[]const u8,
    type_expression: ?*const Expression,
    options: ParamOptions,
) BuildError!FunctionDeclaration.Parameter {
    if (raw_name) |name| try validateRawName(name);
    const copied_type = try self.importOptExprValue(type_expression);
    return .{
        .name = try self.escapeOptName(raw_name, true),
        .type_expression = copied_type,
        .is_comptime = options.is_comptime,
        .is_noalias = options.is_noalias,
        .is_anytype = options.is_anytype,
    };
}

/// Build a `Field` descriptor, escaping `raw_name` and deep-copying expressions into the arena.
pub fn fieldDesc(
    self: *Self,
    raw_name: []const u8,
    type_expression: ?*const Expression,
    value: ?*const Expression,
) BuildError!Field {
    try self.validateSingle(.{ type_expression, value });
    const escaped = try Identifier.escape(self.allocator(), raw_name);
    var memo: CloneMemo = .empty;
    defer memo.deinit(self.arena.child_allocator);
    return .{
        .name = escaped,
        .type_expression = try self.cloneOptExprValueWithMemo(type_expression, &memo),
        .value = try self.cloneOptExprValueWithMemo(value, &memo),
    };
}

/// Build a struct field member, escaping `raw_name` and deep-copying expressions into the arena.
pub fn memberField(
    self: *Self,
    raw_name: []const u8,
    type_expression: *const Expression,
    default_value: ?*const Expression,
) BuildError!StructDeclaration.Member {
    return .{ .field = try self.fieldDesc(raw_name, type_expression, default_value) };
}

/// Build a struct function/method member, escaping `raw_name` and deep-copying `declaration`.
pub fn memberFn(
    self: *Self,
    raw_name: []const u8,
    declaration: *const FunctionDeclaration,
    visibility: Declaration.Visibility,
) BuildError!StructDeclaration.Member {
    try self.validateSingle(declaration);
    const escaped = try Identifier.escape(self.allocator(), raw_name);
    return .{ .function = .{
        .name = escaped,
        .declaration = try self.cloneSingle(declaration),
        .visibility = visibility,
    } };
}

/// Build a struct `const`/`var` member, escaping `raw_name` and deep-copying expressions.
pub fn memberDecl(
    self: *Self,
    kind: BindingKind,
    raw_name: []const u8,
    type_expression: ?*const Expression,
    value: *const Expression,
    visibility: Declaration.Visibility,
) BuildError!StructDeclaration.Member {
    try validateRawName(raw_name);
    try self.validateSingle(.{ type_expression, value });
    return .{ .declaration = .{
        .name = try Identifier.escape(self.allocator(), raw_name),
        .declaration = try self.cloneDeclValue(kind, type_expression, value),
        .visibility = visibility,
    } };
}

/// Allocate a `FunctionDeclaration`, validating parameter/statement names and deep-copying inputs.
///
/// Defaults `return_type` to `void` when `null`. Non-null parameter names must already be valid
/// Zig parameter spellings (rejects keywords, bare primitives, and malformed text such as `a-b`,
/// while allowing `_` and pre-escaped `@"..."` spellings from `param`). For modifiers, inferred
/// error sets, alignment, or calling conventions, use `funcWithOptions`.
pub fn func(
    self: *Self,
    parameters: []const FunctionDeclaration.Parameter,
    return_type: ?*const Expression,
    body_statements: []const Block.Statement,
) BuildError!*const FunctionDeclaration {
    return self.buildFunc(parameters, return_type, body_statements, .{});
}

/// Allocate a `FunctionDeclaration` with optional modifier, inferred error set, alignment,
/// and calling convention, validating spellings and deep-copying all inputs into the arena.
///
/// Defaults `return_type` to `void` when `null`. Non-null parameter names must already be valid
/// Zig parameter spellings (rejects keywords, bare primitives, and malformed text such as `a-b`,
/// while allowing `_` and pre-escaped `@"..."` spellings from `param`). When `options.modifier`
/// is `.{ .@"extern" = raw_library }`, `raw_library` must be non-empty and free of NUL bytes
/// (`InvalidLiteral` otherwise) and is quoted and escaped as a Zig string literal into the
/// builder arena (for example `"c"` -> `"\"c\""`), matching `string`.
///
/// Validates incompatible header combinations (`InvalidFunctionModifier` for `.@"inline"` with
/// `calling_convention` or `.@"extern"` with `inferred_error_set`, `UnexpectedFunctionBody` for
/// `.@"extern"` with non-empty `body_statements`) and all spellings before allocating persistent
/// arena descriptors. Function-type restrictions (`emitType`) and parameter rules are enforced by
/// `Validation` and emitters.
pub fn funcWithOptions(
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
    }, true);
    try descriptor_check.externLibrary(options.modifier, false);
    return self.buildFunc(parameters, return_type, body_statements, options);
}

fn buildFunc(
    self: *Self,
    parameters: []const FunctionDeclaration.Parameter,
    return_type: ?*const Expression,
    body_statements: []const Block.Statement,
    options: FuncOptions,
) BuildError!*const FunctionDeclaration {
    try self.validateSingle(.{
        parameters,
        return_type,
        body_statements,
        options.alignment,
        options.calling_convention,
    });
    const modifier: FunctionDeclaration.Modifier = switch (options.modifier) {
        .@"extern" => |maybe_raw| .{
            .@"extern" = if (maybe_raw) |raw_lib| extern_lib_blk: {
                const literal = (try Literal.string(self.allocator(), raw_lib)).string_literal;
                try self.markOwnedSlice(literal);
                break :extern_lib_blk literal;
            } else null,
        },
        .none, .@"inline", .@"noinline", .@"export" => options.modifier,
    };
    var memo: CloneMemo = .empty;
    defer memo.deinit(self.arena.child_allocator);
    return self.box(FunctionDeclaration{
        .modifier = modifier,
        .parameters = try self.cloneValue(parameters, &memo),
        .alignment = try self.cloneOptExprValueWithMemo(options.alignment, &memo),
        .calling_convention = try self.cloneOptExprValueWithMemo(
            options.calling_convention,
            &memo,
        ),
        .inferred_error_set = options.inferred_error_set,
        .return_type = if (return_type) |ret_expr|
            try self.cloneExprValueWithMemo(ret_expr, &memo)
        else
            .{ .identifier = "void" },
        .body = .{ .statements = try self.cloneValue(body_statements, &memo) },
    });
}

/// Allocate a `Declaration` (`const` or `var` binding), deep-copying expressions into the arena.
pub fn decl(
    self: *Self,
    kind: BindingKind,
    type_expression: ?*const Expression,
    value: *const Expression,
) BuildError!*const Declaration {
    try self.validateSingle(.{ type_expression, value });
    return self.box(try self.cloneDeclValue(kind, type_expression, value));
}

/// Allocate a `StructDeclaration`, validating all member names and deep-copying every member.
///
/// Leaves `backing_type == null`; use `packedStructDecl` for `packed struct(T)`.
pub fn structDecl(
    self: *Self,
    members: []const StructDeclaration.Member,
    layout: StructDeclaration.Layout,
) BuildError!*const StructDeclaration {
    return self.box(StructDeclaration{
        .layout = layout,
        .members = try self.importOwned(members),
    });
}

/// Allocate a `packed struct(backing_type)` `StructDeclaration`, validating spellings and
/// deep-copying `backing_type` and every member into the builder arena.
///
/// Validates `backing_type` and `members` before allocating persistent arena descriptors.
/// Use `structDecl(members, .@"packed")` when the backing integer should be inferred.
pub fn packedStructDecl(
    self: *Self,
    members: []const StructDeclaration.Member,
    backing_type: *const Expression,
) BuildError!*const StructDeclaration {
    try self.validateSingle(.{ backing_type, members });
    var memo: CloneMemo = .empty;
    defer memo.deinit(self.arena.child_allocator);
    return self.box(StructDeclaration{
        .layout = .@"packed",
        .backing_type = try self.cloneExprValueWithMemo(backing_type, &memo),
        .members = try self.cloneValue(members, &memo),
    });
}

/// Allocate an `EnumDeclaration`, validating `backing_type`/field names and deep-copying fields.
pub fn enumDecl(
    self: *Self,
    backing_type: ?[]const u8,
    fields: []const Field,
    non_exhaustive: bool,
) BuildError!*const EnumDeclaration {
    if (backing_type) |spelling| {
        try Identifier.validate(spelling);
        if (std.zig.isUnderscore(spelling)) return error.InvalidIdentifier;
    }
    const copied_fields = try self.importOwned(fields);
    const copied_backing = if (backing_type) |spelling| try self.dupeOwned(spelling) else null;
    return self.box(EnumDeclaration{
        .backing_type = copied_backing,
        .fields = copied_fields,
        .non_exhaustive = non_exhaustive,
    });
}

/// Allocate a `UnionDeclaration`, validating field names and deep-copying `tag_type` and `fields`.
pub fn unionDecl(
    self: *Self,
    tag_type: UnionDeclaration.TagType,
    fields: []const Field,
) BuildError!*const UnionDeclaration {
    return self.box(try self.importOwned(UnionDeclaration{
        .tag_type = tag_type,
        .fields = fields,
    }));
}

fn typeKey(comptime Target: type) usize {
    const Marker = struct {
        comptime {
            _ = Target;
        }
        var byte: u8 = 0;
    };
    return @intFromPtr(&Marker.byte);
}

fn ptrKey(ptr: anytype) OwnedKey {
    const PtrType = @TypeOf(ptr);
    const info = @typeInfo(PtrType).pointer;
    return switch (info.size) {
        .one => .{ .type_key = typeKey(info.child), .addr = @intFromPtr(ptr), .len = 0 },
        .slice => .{
            .type_key = typeKey(info.child),
            .addr = @intFromPtr(ptr.ptr),
            .len = ptr.len,
        },
        else => @compileError("ptrKey unsupported pointer: " ++ @typeName(PtrType)),
    };
}

fn markOwnedSlice(self: *Self, slice_val: anytype) AllocError!void {
    if (slice_val.len == 0) return;
    try self.owned_ptrs.put(self.allocator(), ptrKey(slice_val), {});
}

fn dupeOwned(self: *Self, bytes: []const u8) AllocError![]const u8 {
    if (bytes.len == 0) return "";
    if (self.owned_ptrs.contains(ptrKey(bytes))) return bytes;
    const copied = try self.allocator().dupe(u8, bytes);
    try self.markOwnedSlice(copied);
    return copied;
}

fn validateRawName(raw_name: []const u8) Identifier.Error!void {
    if (raw_name.len == 0) return error.EmptyIdentifier;
    if (std.mem.indexOfScalar(u8, raw_name, 0) != null) return error.InvalidIdentifier;
}

fn validateBindingSpelling(spelling: []const u8) Identifier.Error!void {
    try Identifier.validate(spelling);
    if (std.zig.isUnderscore(spelling) or std.zig.isPrimitive(spelling)) {
        return error.InvalidIdentifier;
    }
}

fn validateCaptureSpelling(spelling: []const u8) Identifier.Error!void {
    try Identifier.validate(spelling);
    if (std.zig.isPrimitive(spelling)) return error.InvalidIdentifier;
}

fn validateSingle(self: *const Self, value: anytype) BuildError!void {
    var seen: VisitedMap = .empty;
    defer seen.deinit(self.arena.child_allocator);
    try self.validateValue(value, &seen);
}

fn validateStructSkipping(
    self: *const Self,
    value: anytype,
    comptime skipped_fields: []const []const u8,
    seen: *VisitedMap,
) BuildError!void {
    inline for (@typeInfo(@TypeOf(value)).@"struct".field_names) |field_name| {
        const skip = comptime skip_blk: {
            for (skipped_fields) |name| {
                if (std.mem.eql(u8, field_name, name)) break :skip_blk true;
            }
            break :skip_blk false;
        };
        if (!skip) try self.validateValue(@field(value, field_name), seen);
    }
}

fn validateValue(self: *const Self, value: anytype, seen: *VisitedMap) BuildError!void {
    const ValueType = @TypeOf(value);
    if (ValueType == @FieldType(Expression, "type_description")) return;
    if (ValueType == Expression) return self.validateExpr(value, seen);
    if (ValueType == FunctionDeclaration.Modifier) {
        return descriptor_check.externLibrary(value, true);
    }
    if (ValueType == ControlFlow.Capture) return validateCaptureSpelling(value.name);
    if (ValueType == Field or ValueType == Expression.InitializerField) {
        try Identifier.validate(value.name);
        return self.validateStructSkipping(value, &.{"name"}, seen);
    }
    if (ValueType == FunctionDeclaration.Parameter) {
        if (value.name) |name| try validateCaptureSpelling(name);
        return self.validateStructSkipping(value, &.{"name"}, seen);
    }
    if (ValueType == Block or ValueType == Block.Jump or ValueType == Block.LabeledJump or
        ValueType == ControlFlow.For or ValueType == ControlFlow.Switch or
        ValueType == ControlFlow.IfExpression or ValueType == ControlFlow.If or
        ValueType == ControlFlow.While)
    {
        if (@hasField(ValueType, "label")) {
            const label: ?[]const u8 = value.label;
            if (label) |name| try validateBindingSpelling(name);
        }
        if (@hasField(ValueType, "else_capture")) {
            if (value.else_capture) |name| try validateCaptureSpelling(name);
        }
        return self.validateStructSkipping(value, &.{ "label", "else_capture" }, seen);
    }
    if (ValueType == Block.Statement) {
        return switch (value) {
            .declaration => |binding| {
                try validateBindingSpelling(binding.name);
                try self.validateValue(binding.declaration, seen);
            },
            inline else => |payload| self.validateValue(payload, seen),
        };
    }
    if (ValueType == StructDeclaration.Member) {
        return switch (value) {
            .field => |entry| self.validateValue(entry, seen),
            inline .function, .declaration => |entry| {
                try validateBindingSpelling(entry.name);
                try self.validateValue(entry.declaration, seen);
            },
        };
    }
    switch (@typeInfo(ValueType)) {
        .void, .bool, .int, .float, .@"enum" => {},
        .optional => if (value) |inner| try self.validateValue(inner, seen),
        .pointer => |info| switch (info.size) {
            .one => {
                if (isStaticExpr(value)) return;
                const key = ptrKey(value);
                if (self.owned_ptrs.contains(key) or seen.contains(key)) return;
                try self.validateValue(value.*, seen);
                try seen.put(self.arena.child_allocator, key, {});
            },
            .slice => {
                if (info.child == u8) {
                    @compileError("Builder.validateValue encountered unhandled string slice");
                }
                if (value.len == 0) return;
                const key = ptrKey(value);
                if (self.owned_ptrs.contains(key) or seen.contains(key)) return;
                for (value) |item| try self.validateValue(item, seen);
                try seen.put(self.arena.child_allocator, key, {});
            },
            else => @compileError("Builder.validateValue unsupported pointer: " ++
                @typeName(ValueType)),
        },
        .@"struct" => |info| inline for (info.field_names) |field_name| {
            try self.validateValue(@field(value, field_name), seen);
        },
        .@"union" => switch (value) {
            inline else => |payload| try self.validateValue(payload, seen),
        },
        else => @compileError("Builder.validateValue unsupported type: " ++ @typeName(ValueType)),
    }
}

fn validateExpr(self: *const Self, expr: Expression, seen: *VisitedMap) BuildError!void {
    switch (expr) {
        .integer_literal => |spelling| try Literal.validateIntegerLiteral(spelling),
        .string_literal => |spelling| try Literal.validateStringLiteral(spelling),
        .char_literal => |spelling| try Literal.validateCharLiteral(spelling),
        .identifier, .enum_literal => |spelling| try Identifier.validate(spelling),
        .error_set_type => |names| {
            if (names.len == 0) return;
            const key = ptrKey(names);
            if (self.owned_ptrs.contains(key) or seen.contains(key)) return;
            for (names) |name| try Identifier.validate(name);
            try seen.put(self.arena.child_allocator, key, {});
        },
        .field_access => |acc| {
            try Identifier.validate(acc.name);
            try self.validateValue(acc.base, seen);
        },
        .builtin_call => |inv| {
            try Identifier.validateBuiltin(inv.name);
            try self.validateValue(inv.arguments, seen);
        },
        .@"catch" => |catch_expr| {
            if (catch_expr.capture) |name| try validateCaptureSpelling(name);
            try self.validateValue(catch_expr.left, seen);
            try self.validateValue(catch_expr.right, seen);
        },
        inline else => |payload| try self.validateValue(payload, seen),
    }
}

fn box(self: *Self, value: anytype) AllocError!*const @TypeOf(value) {
    comptime std.debug.assert(@sizeOf(@TypeOf(value)) > 0);
    const ptr = try self.allocator().create(@TypeOf(value));
    ptr.* = value;
    try self.owned_ptrs.put(self.allocator(), ptrKey(@as(*const @TypeOf(value), ptr)), {});
    return ptr;
}

fn isStaticExpr(ptr: anytype) bool {
    if (@TypeOf(ptr) != *const Expression) return false;
    return ptr == &true_expr or ptr == &false_expr or ptr == &null_expr or ptr == &undef_expr;
}

fn importOwned(self: *Self, value: anytype) BuildError!@TypeOf(value) {
    try self.validateSingle(value);
    return self.cloneSingle(value);
}

fn cloneDeclValue(
    self: *Self,
    kind: BindingKind,
    type_expression: ?*const Expression,
    value: *const Expression,
) AllocError!Declaration {
    var memo: CloneMemo = .empty;
    defer memo.deinit(self.arena.child_allocator);
    return .{
        .kind = kind,
        .type_expression = try self.cloneOptExprValueWithMemo(type_expression, &memo),
        .value = try self.cloneExprValueWithMemo(value, &memo),
    };
}

fn cloneSingle(self: *Self, value: anytype) AllocError!@TypeOf(value) {
    var memo: CloneMemo = .empty;
    defer memo.deinit(self.arena.child_allocator);
    return self.cloneValue(value, &memo);
}

fn importExprValue(self: *Self, expr: *const Expression) BuildError!Expression {
    if (isStaticExpr(expr) or self.owned_ptrs.contains(ptrKey(expr))) return expr.*;
    return self.importOwned(expr.*);
}

fn importOptExprValue(self: *Self, expr: ?*const Expression) BuildError!?Expression {
    return if (expr) |item| try self.importExprValue(item) else null;
}

fn importExprPair(
    self: *Self,
    first: *const Expression,
    second: anytype,
) BuildError!struct {
    Expression,
    if (@typeInfo(@TypeOf(second)) == .optional) ?Expression else Expression,
} {
    try self.validateSingle(.{ first, second });
    var memo: CloneMemo = .empty;
    defer memo.deinit(self.arena.child_allocator);
    return .{
        try self.cloneExprValueWithMemo(first, &memo),
        if (@typeInfo(@TypeOf(second)) == .optional)
            try self.cloneOptExprValueWithMemo(second, &memo)
        else
            try self.cloneExprValueWithMemo(second, &memo),
    };
}

fn cloneExprValueWithMemo(
    self: *Self,
    expr: *const Expression,
    memo: *CloneMemo,
) AllocError!Expression {
    if (isStaticExpr(expr) or self.owned_ptrs.contains(ptrKey(expr))) return expr.*;
    return self.cloneValue(expr.*, memo);
}

fn cloneOptExprValueWithMemo(
    self: *Self,
    expr: ?*const Expression,
    memo: *CloneMemo,
) AllocError!?Expression {
    return if (expr) |item| try self.cloneExprValueWithMemo(item, memo) else null;
}

fn cloneValue(self: *Self, value: anytype, memo: *CloneMemo) AllocError!@TypeOf(value) {
    const ValueType = @TypeOf(value);
    if (ValueType == @FieldType(Expression, "type_description")) return value;
    return switch (@typeInfo(ValueType)) {
        .void, .bool, .int, .float, .@"enum" => value,
        .optional => if (value) |inner| try self.cloneValue(inner, memo) else null,
        .pointer => |info| switch (info.size) {
            .one => ptr_blk: {
                if (comptime !info.attrs.@"const") {
                    @compileError("Builder.cloneValue expects const pointer, found " ++
                        @typeName(ValueType));
                }
                if (isStaticExpr(value)) break :ptr_blk value;
                const key = ptrKey(value);
                if (self.owned_ptrs.contains(key)) break :ptr_blk value;
                if (memo.get(key)) |cached_addr| break :ptr_blk @ptrFromInt(cached_addr);
                const boxed = try self.box(try self.cloneValue(value.*, memo));
                try memo.put(self.arena.child_allocator, key, @intFromPtr(boxed));
                break :ptr_blk boxed;
            },
            .slice => slice_blk: {
                if (comptime info.sentinel_ptr != null) {
                    @compileError("Builder.cloneValue unsupported sentinel slice: " ++
                        @typeName(ValueType));
                }
                if (value.len == 0) break :slice_blk &.{};
                const key = ptrKey(value);
                if (self.owned_ptrs.contains(key)) break :slice_blk value;
                if (memo.get(key)) |cached_addr| {
                    const ptr: [*]const info.child = @ptrFromInt(cached_addr);
                    break :slice_blk ptr[0..value.len];
                }
                const copied = if (info.child == u8)
                    try self.allocator().dupe(u8, value)
                else elem_blk: {
                    const items = try self.allocator().alloc(info.child, value.len);
                    for (value, items) |item, *slot| slot.* = try self.cloneValue(item, memo);
                    break :elem_blk items;
                };
                try self.markOwnedSlice(copied);
                try memo.put(self.arena.child_allocator, key, @intFromPtr(copied.ptr));
                break :slice_blk copied;
            },
            else => @compileError("Builder.cloneValue unsupported pointer: " ++
                @typeName(ValueType)),
        },
        .@"struct" => |info| struct_blk: {
            var copied: ValueType = undefined;
            inline for (info.field_names) |field_name| {
                @field(copied, field_name) = try self.cloneValue(@field(value, field_name), memo);
            }
            break :struct_blk copied;
        },
        .@"union" => |info| union_blk: {
            if (info.tag_type == null) {
                @compileError("Builder.cloneValue requires tagged union, found " ++
                    @typeName(ValueType));
            }
            break :union_blk switch (value) {
                inline else => |payload, tag| @unionInit(
                    ValueType,
                    @tagName(tag),
                    try self.cloneValue(payload, memo),
                ),
            };
        },
        else => @compileError("Builder.cloneValue unsupported type: " ++ @typeName(ValueType)),
    };
}

fn copyExprsWithMemo(
    self: *Self,
    expressions: []const *const Expression,
    memo: *CloneMemo,
) AllocError![]const Expression {
    if (expressions.len == 0) return &.{};
    const copied = try self.allocator().alloc(Expression, expressions.len);
    for (expressions, copied) |expr, *slot| {
        slot.* = try self.cloneExprValueWithMemo(expr, memo);
    }
    try self.markOwnedSlice(copied);
    return copied;
}

fn escapeName(self: *Self, raw: []const u8, comptime is_capture: bool) IdentError![]const u8 {
    const escaped = if (is_capture)
        try Identifier.escapeCapture(self.allocator(), raw)
    else
        try Identifier.escape(self.allocator(), raw);
    try self.markOwnedSlice(escaped);
    return escaped;
}

fn escapeOptName(self: *Self, name: ?[]const u8, comptime is_capture: bool) IdentError!?[]const u8 {
    return if (name) |raw| try self.escapeName(raw, is_capture) else null;
}

fn escapeCapture(self: *Self, capture: ControlFlow.Capture) IdentError!ControlFlow.Capture {
    return .{ .name = try self.escapeName(capture.name, true), .by_pointer = capture.by_pointer };
}

fn escapeOptCapture(self: *Self, capture: ?ControlFlow.Capture) IdentError!?ControlFlow.Capture {
    return if (capture) |item| try self.escapeCapture(item) else null;
}
