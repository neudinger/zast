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
const Container = @import("Container.zig");
const ControlFlow = @import("ControlFlow.zig");
const Declaration = @import("Declaration.zig");
const Expression = @import("Expression.zig").Expression;
const Field = @import("Field.zig");
const FunctionDeclaration = @import("FunctionDeclaration.zig");
const Identifier = @import("Identifier.zig");
const Literal = @import("Literal.zig");
const Allocator = std.mem.Allocator;

/// This file is the owning builder struct.
const Self = @This();
const AllocError = Allocator.Error;
const IdentError = AllocError || Identifier.Error;
const LitError = AllocError || Literal.Error;
const BuildError = AllocError || Identifier.Error || Literal.Error;
const FreshError = IdentError || errors.IndexError;

const NodeKey = descriptor_check.NodeKey;
const VisitedMap = std.AutoHashMapUnmanaged(NodeKey, void);
const CloneMemo = std.AutoHashMapUnmanaged(NodeKey, usize);

const true_expr: Expression = Literal.boolean(true);
const false_expr: Expression = Literal.boolean(false);
const void_expr: Expression = .{ .identifier = "void" };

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

/// Optional payload capture and fallback branch for `stmtIf`.
pub const IfOptions = struct {
    /// Optional payload capture `|name|` or `|*name|`; its name is escaped via `escapeCapture`.
    payload_capture: ?ControlFlow.Capture = null,
    /// Optional `else` branch (capture escaped via `escapeCapture`, body deep-copied).
    else_branch: ?ControlFlow.ElseBranch = null,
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
    /// Optional `else` branch (capture escaped via `escapeCapture`, body deep-copied).
    else_branch: ?ControlFlow.ElseBranch = null,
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

/// Optional qualifier for `param`.
pub const ParamOptions = struct {
    /// Optional `comptime` or `noalias` prefix qualifier, defaulting to `.none`.
    qualifier: FunctionDeclaration.Qualifier = .none,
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
        try self.owned_ptrs.put(self.allocator(), NodeKey.of(expr.unary.operand), {});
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
    return &Literal.null_value;
}

/// Return a static, zero-allocation `undefined` expression pointer.
pub fn undefExpr() *const Expression {
    return &Literal.undefined_value;
}

/// Allocate an array type `[length]child_type` or `[length:sentinel]child_type`.
pub fn arrayType(
    self: *Self,
    length: *const Expression,
    child_type: *const Expression,
    sentinel: ?*const Expression,
) BuildError!*const Expression {
    return self.boxExpr(.array_type, .{
        .length = length,
        .child_type = child_type,
        .sentinel = sentinel,
    });
}

/// Allocate a pointer type (`*T`, `*const T`, `[*]T`, `[*:s]T`, `[*c]T`, with optional qualifiers).
pub fn ptrType(
    self: *Self,
    child_type: *const Expression,
    options: PointerTypeOptions,
) BuildError!*const Expression {
    return self.boxExpr(.pointer_type, merge(.{ .child_type = child_type }, options));
}

/// Allocate a slice type (`[]T`, `[]const T`, `[:sentinel]T`, with optional qualifiers).
pub fn sliceType(
    self: *Self,
    child_type: *const Expression,
    options: SliceTypeOptions,
) BuildError!*const Expression {
    return self.boxExpr(.pointer_type, merge(.{
        .kind = PointerKind{ .slice = options.sentinel },
        .child_type = child_type,
    }, options));
}

/// Allocate an optional type `?child_type`.
pub fn optType(self: *Self, child_type: *const Expression) BuildError!*const Expression {
    return self.boxExpr(.optional_type, child_type);
}

/// Allocate an inline error set `error{ ... }`, escaping each raw name into the arena.
pub fn errorSetType(self: *Self, raw_names: []const []const u8) IdentError!*const Expression {
    for (raw_names) |raw_name| try descriptor_check.validateRawName(raw_name);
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
    return self.boxExpr(.error_union_type, .{
        .error_set = error_set,
        .payload_type = payload_type,
    });
}

/// Wrap an arena-backed descriptor pointer (`*const Container`, etc.) as a type expression.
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
    return self.boxExpr(.binary, .{ .operator = operator, .left = left, .right = right });
}

/// Allocate a prefix unary expression `op operand` (including `.address_of` for `&operand`).
pub fn unary(
    self: *Self,
    operator: Expression.UnaryOperator,
    operand: *const Expression,
) BuildError!*const Expression {
    return self.boxExpr(.unary, .{ .operator = operator, .operand = operand });
}

/// Allocate an explicitly parenthesized `(inner)` expression.
pub fn grouped(self: *Self, inner: *const Expression) BuildError!*const Expression {
    return self.boxExpr(.grouped, inner);
}

/// Allocate a field access `base.name`, escaping `raw_name` into the arena.
pub fn field(
    self: *Self,
    base: *const Expression,
    raw_name: []const u8,
) BuildError!*const Expression {
    return self.boxExpr(.field_access, .{ .base = base, .name = raw(.ident, raw_name) });
}

/// Allocate an array or slice index expression `base[index_expr]`.
pub fn index(
    self: *Self,
    base: *const Expression,
    index_expr: *const Expression,
) BuildError!*const Expression {
    return self.boxExpr(.array_access, .{ .base = base, .index = index_expr });
}

/// Allocate a sub-slice expression `base[start..]`, `base[start..end]`, or `base[start..end :s]`.
pub fn slice(
    self: *Self,
    base: *const Expression,
    start: *const Expression,
    options: SliceOptions,
) BuildError!*const Expression {
    return self.boxExpr(.slice, merge(.{ .base = base, .start = start }, options));
}

/// Allocate a pointer dereference `base.*`.
pub fn deref(self: *Self, base: *const Expression) BuildError!*const Expression {
    return self.boxExpr(.deref, base);
}

/// Allocate an optional unwrap `base.?`.
pub fn unwrap(self: *Self, base: *const Expression) BuildError!*const Expression {
    return self.boxExpr(.unwrap_optional, base);
}

/// Allocate an error propagation expression `try operand`.
pub fn tryExpr(self: *Self, operand: *const Expression) BuildError!*const Expression {
    return self.boxExpr(.unary, .{
        .operator = Expression.UnaryOperator.@"try",
        .operand = operand,
    });
}

/// Allocate a function or method call `callee(arguments...)`, deep-copying `arguments`.
pub fn call(
    self: *Self,
    callee: *const Expression,
    arguments: []const *const Expression,
) BuildError!*const Expression {
    return self.boxExpr(.call, .{ .callee = callee, .arguments = arguments });
}

/// Validate `builtin_name` via `Identifier.validateBuiltin` and allocate `@builtin(args...)`.
pub fn builtinCall(
    self: *Self,
    builtin_name: []const u8,
    arguments: []const *const Expression,
) BuildError!*const Expression {
    return self.boxExpr(.builtin_call, .{
        .name = raw(.builtin, builtin_name),
        .arguments = arguments,
    });
}

/// Allocate a named struct initializer `.{ .field = value }` or `Type{ ... }`.
///
/// Escapes each field name and deep-copies field values into the arena.
pub fn structInit(
    self: *Self,
    fields: []const StructInitField,
    options: InitOptions,
) BuildError!*const Expression {
    return self.boxExpr(.struct_init, merge(.{ .fields = fields }, options));
}

/// Allocate a positional array/tuple initializer `.{ a, b }` or `[2]u8{ a, b }`.
///
/// Deep-copies `elements` into the arena.
pub fn arrayInit(
    self: *Self,
    elements: []const *const Expression,
    options: InitOptions,
) BuildError!*const Expression {
    return self.boxExpr(.array_init, merge(.{ .elements = elements }, options));
}

/// Allocate a value-producing conditional `if (cond) then_expr else else_expr`.
pub fn ifExpr(
    self: *Self,
    condition: *const Expression,
    then_expression: *const Expression,
    else_expression: *const Expression,
    options: IfExprOptions,
) BuildError!*const Expression {
    return self.boxExpr(.@"if", .{
        .condition = condition,
        .payload_capture = rawCap(options.payload_capture),
        .then_expression = then_expression,
        .else_capture = rawOpt(.capture, options.else_capture),
        .else_expression = else_expression,
    });
}

/// Allocate `left orelse right`, deep-copying operands into the arena.
pub fn orelseExpr(
    self: *Self,
    left: *const Expression,
    right: *const Expression,
) BuildError!*const Expression {
    return self.boxExpr(.binary, .{
        .operator = Expression.BinaryOperator.@"orelse",
        .left = left,
        .right = right,
    });
}

/// Allocate `left catch [|capture|] right`, escaping `raw_capture` when non-null.
pub fn catchExpr(
    self: *Self,
    left: *const Expression,
    raw_capture: ?[]const u8,
    right: *const Expression,
) BuildError!*const Expression {
    return self.boxExpr(.@"catch", .{
        .left = left,
        .capture = rawOpt(.capture, raw_capture),
        .right = right,
    });
}

/// Allocate `comptime operand`, deep-copying `operand` into the arena.
pub fn comptimeExpr(self: *Self, operand: *const Expression) BuildError!*const Expression {
    return self.boxExpr(.@"comptime", operand);
}

/// Allocate a block expression `[label:] { ... }` from `body`, deep-copying into the arena.
pub fn blockExpr(self: *Self, body: *const Block) BuildError!*const Expression {
    return self.boxExpr(.block, body);
}

/// Allocate `return [value]` as a `noreturn` expression, deep-copying `value` into the arena.
pub fn returnExpr(self: *Self, value: ?*const Expression) BuildError!*const Expression {
    return self.boxExpr(.@"return", value);
}

/// Allocate `break [:label] [value]` as a `noreturn` expression, escaping `raw_label`.
pub fn breakExpr(
    self: *Self,
    raw_label: ?[]const u8,
    value: ?*const Expression,
) BuildError!*const Expression {
    return self.boxExpr(.@"break", .{ .label = rawOpt(.ident, raw_label), .value = value });
}

/// Allocate `continue [:label] [value]` as a `noreturn` expression, escaping `raw_label`.
pub fn continueExpr(
    self: *Self,
    raw_label: ?[]const u8,
    value: ?*const Expression,
) BuildError!*const Expression {
    return self.boxExpr(.@"continue", .{ .label = rawOpt(.ident, raw_label), .value = value });
}

/// Build a `ControlFlow.SwitchCaseItem.expression` item, deep-copying into the arena.
pub fn switchItemExpr(
    self: *Self,
    expression: *const Expression,
) BuildError!ControlFlow.SwitchCaseItem {
    return .{ .expression = try self.importAs(Expression, expression) };
}

/// Build a `ControlFlow.SwitchCaseItem.range` (`start...end`), deep-copying bounds.
pub fn switchItemRange(
    self: *Self,
    start: *const Expression,
    end: *const Expression,
) BuildError!ControlFlow.SwitchCaseItem {
    return .{
        .range = try self.importAs(@FieldType(ControlFlow.SwitchCaseItem, "range"), .{
            .start = start,
            .end = end,
        }),
    };
}

/// Build a match `ControlFlow.SwitchProng`, deep-copying items/body and escaping capture.
pub fn switchProng(
    self: *Self,
    items: []const ControlFlow.SwitchCaseItem,
    body: ControlFlow.Body,
    options: SwitchProngOptions,
) BuildError!ControlFlow.SwitchProng {
    return self.importAs(ControlFlow.SwitchProng, merge(.{
        .items = items,
        .capture = rawCap(options.capture),
        .body = body,
    }, options));
}

/// Build an `else` `ControlFlow.SwitchProng`, deep-copying `body` and escaping capture.
pub fn switchElse(
    self: *Self,
    body: ControlFlow.Body,
    options: SwitchProngOptions,
) BuildError!ControlFlow.SwitchProng {
    return self.importAs(ControlFlow.SwitchProng, merge(.{
        .items = @as(?[]const ControlFlow.SwitchCaseItem, null),
        .capture = rawCap(options.capture),
        .body = body,
    }, options));
}

/// Allocate a `switch` expression `[label:] switch (cond) { prongs... }`.
pub fn switchExpr(
    self: *Self,
    condition: *const Expression,
    prongs: []const ControlFlow.SwitchProng,
    options: SwitchOptions,
) BuildError!*const Expression {
    return self.boxExpr(.@"switch", merge(.{
        .label = rawOpt(.ident, options.label),
        .condition = condition,
        .prongs = prongs,
    }, options));
}

/// Build a `switch` statement `[label:] switch (cond) { prongs... }`.
pub fn stmtSwitch(
    self: *Self,
    condition: *const Expression,
    prongs: []const ControlFlow.SwitchProng,
    options: SwitchOptions,
) BuildError!Block.Statement {
    return self.stmt(.@"switch", merge(.{
        .label = rawOpt(.ident, options.label),
        .condition = condition,
        .prongs = prongs,
    }, options));
}

/// Wrap an expression as an expression statement (`expr;`), deep-copying into the arena.
pub fn stmtExpr(self: *Self, expression: *const Expression) BuildError!Block.Statement {
    return self.stmt(.expression, expression);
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
    return self.stmt(.declaration, .{
        .name = raw(.ident, raw_name),
        .declaration = .{ .kind = kind, .type_expression = type_expression, .value = value },
    });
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
    return self.stmt(.declaration, .{
        .name = raw(.binding, spelling),
        .declaration = .{ .kind = kind, .type_expression = type_expression, .value = value },
    });
}

/// Build a local `comptime var name[: type] = value;` statement, escaping `raw_name`.
pub fn stmtComptimeVar(
    self: *Self,
    raw_name: []const u8,
    type_expression: ?*const Expression,
    value: *const Expression,
) BuildError!Block.Statement {
    return self.stmt(.declaration, .{
        .name = raw(.ident, raw_name),
        .declaration = .{
            .kind = .variable,
            .is_comptime = true,
            .type_expression = type_expression,
            .value = value,
        },
    });
}

/// Build a local `comptime var` statement from a pre-formatted spelling (for example `freshName`).
pub fn stmtComptimeVarRaw(
    self: *Self,
    spelling: []const u8,
    type_expression: ?*const Expression,
    value: *const Expression,
) BuildError!Block.Statement {
    return self.stmt(.declaration, .{
        .name = raw(.binding, spelling),
        .declaration = .{
            .kind = .variable,
            .is_comptime = true,
            .type_expression = type_expression,
            .value = value,
        },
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

/// Build a compound assignment statement (`target op= value;`), deep-copying into the arena.
pub fn stmtCompoundAssign(
    self: *Self,
    operator: Block.CompoundAssignOperator,
    target: *const Expression,
    value: *const Expression,
) BuildError!Block.Statement {
    return self.stmt(.assignment, .{ .operator = operator, .target = target, .value = value });
}

/// Build a `comptime { ... }` or `comptime stmt;` statement, deep-copying `body`.
pub fn stmtComptime(self: *Self, body: ControlFlow.Body) BuildError!Block.Statement {
    return self.stmt(.@"comptime", body);
}

/// Build a `defer { ... }` or `defer stmt;` statement, deep-copying `body`.
pub fn stmtDefer(self: *Self, body: ControlFlow.Body) BuildError!Block.Statement {
    return self.stmt(.@"defer", body);
}

/// Build an `errdefer { ... }` or `errdefer stmt;` statement, deep-copying `body`.
pub fn stmtErrdefer(self: *Self, body: ControlFlow.Body) BuildError!Block.Statement {
    return self.stmt(.@"errdefer", body);
}

/// Build a `return;` (`value == null`) or `return value;` statement, deep-copying into the arena.
pub fn stmtReturn(self: *Self, value: ?*const Expression) BuildError!Block.Statement {
    return self.stmt(.return_value, value);
}

/// Build a `break;` (`value == null`) or `break value;` statement, deep-copying into the arena.
pub fn stmtBreak(self: *Self, value: ?*const Expression) BuildError!Block.Statement {
    return self.stmt(.@"break", .{ .value = value });
}

/// Build a `continue;` statement.
pub fn stmtContinue() Block.Statement {
    return .{ .@"continue" = .{} };
}

/// Build a `break :label [value];` statement, escaping `raw_label` and deep-copying `value`.
pub fn stmtLabeledBreak(
    self: *Self,
    raw_label: []const u8,
    value: ?*const Expression,
) BuildError!Block.Statement {
    return self.stmt(.@"break", .{ .label = raw(.ident, raw_label), .value = value });
}

/// Build a `continue :label [value];` statement, escaping `raw_label` and deep-copying `value`.
pub fn stmtLabeledContinue(
    self: *Self,
    raw_label: []const u8,
    value: ?*const Expression,
) BuildError!Block.Statement {
    return self.stmt(.@"continue", .{ .label = raw(.ident, raw_label), .value = value });
}

/// Allocate a statement `Block`, validating embedded names and deep-copying `statements`.
pub fn block(self: *Self, statements: []const Block.Statement) BuildError!*const Block {
    return self.box(try self.importAs(Block, .{ .statements = statements }));
}

/// Allocate a labeled `Block` (`label: { ... }`), escaping `raw_label` and deep-copying statements.
pub fn labeledBlock(
    self: *Self,
    raw_label: []const u8,
    statements: []const Block.Statement,
) BuildError!*const Block {
    return self.box(try self.importAs(Block, .{
        .label = rawOpt(.ident, raw_label),
        .statements = statements,
    }));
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
    return .{ .statement = try self.box(try self.importAs(Block.Statement, statement)) };
}

/// Wrap an expression as a `ControlFlow.Body.statement` (handy for `switch` prong targets).
pub fn bodyExpr(self: *Self, expression: *const Expression) BuildError!ControlFlow.Body {
    return self.bodyStmt(try self.stmtExpr(expression));
}

/// Build a `ControlFlow.ForInput.expression` operand, deep-copying into the arena.
pub fn forInputExpr(self: *Self, expression: *const Expression) BuildError!ControlFlow.ForInput {
    return .{ .expression = try self.importAs(Expression, expression) };
}

/// Build a `ControlFlow.ForInput.range` operand (`start..` or `start..end`), deep-copying inputs.
pub fn forInputRange(
    self: *Self,
    start: *const Expression,
    end: ?*const Expression,
) BuildError!ControlFlow.ForInput {
    return .{
        .range = try self.importAs(@FieldType(ControlFlow.ForInput, "range"), .{
            .start = start,
            .end = end,
        }),
    };
}

/// Build a statement conditional `if (cond) then_body [else else_body]`, deep-copying into arena.
pub fn stmtIf(
    self: *Self,
    condition: *const Expression,
    then_body: ControlFlow.Body,
    options: IfOptions,
) BuildError!Block.Statement {
    return self.stmt(.@"if", .{
        .condition = condition,
        .payload_capture = rawCap(options.payload_capture),
        .then_body = then_body,
        .else_branch = rawElse(options.else_branch),
    });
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
    return self.stmt(.@"for", merge(.{
        .label = rawOpt(.ident, options.label),
        .inputs = inputs,
        .captures = RawCaptureSlice{ .captures = captures },
        .body = body,
    }, options));
}

/// Build a `while` (or `inline while`) statement, deep-copying bodies and escaping captures.
pub fn stmtWhile(
    self: *Self,
    condition: *const Expression,
    body: ControlFlow.Body,
    options: WhileOptions,
) BuildError!Block.Statement {
    return self.stmt(.@"while", merge(.{
        .label = rawOpt(.ident, options.label),
        .condition = condition,
        .payload_capture = rawCap(options.payload_capture),
        .else_branch = rawElse(options.else_branch),
        .body = body,
    }, options));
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
    const ParamTypeSpec = union(enum) { explicit: *const Expression, @"anytype" };
    const type_spec: ParamTypeSpec = if (type_expression) |expr|
        .{ .explicit = expr }
    else
        .@"anytype";
    return self.importAs(FunctionDeclaration.Parameter, merge(.{
        .name = rawOpt(.capture, raw_name),
        .type_spec = type_spec,
    }, options));
}

/// Build a `Field` descriptor, escaping `raw_name` and deep-copying expressions into the arena.
pub fn fieldDesc(
    self: *Self,
    raw_name: []const u8,
    type_expression: ?*const Expression,
    value: ?*const Expression,
) BuildError!Field {
    return self.importAs(Field, .{
        .name = raw(.ident, raw_name),
        .type_expression = type_expression,
        .value = value,
    });
}

/// Build a container field member, escaping `raw_name` and deep-copying expressions into the arena.
pub fn memberField(
    self: *Self,
    raw_name: []const u8,
    type_expression: *const Expression,
    default_value: ?*const Expression,
) BuildError!Container.Member {
    return .{ .field = try self.fieldDesc(raw_name, type_expression, default_value) };
}

/// Build a container function/method member, escaping `raw_name` and deep-copying `declaration`.
pub fn memberFn(
    self: *Self,
    raw_name: []const u8,
    declaration: *const FunctionDeclaration,
    visibility: Declaration.Visibility,
) BuildError!Container.Member {
    return .{
        .function = try self.importAs(@FieldType(Container.Member, "function"), .{
            .name = raw(.ident, raw_name),
            .declaration = declaration,
            .visibility = visibility,
        }),
    };
}

/// Build a container `const`/`var` member, escaping `raw_name` and deep-copying expressions.
pub fn memberDecl(
    self: *Self,
    kind: BindingKind,
    raw_name: []const u8,
    type_expression: ?*const Expression,
    value: *const Expression,
    visibility: Declaration.Visibility,
) BuildError!Container.Member {
    return .{
        .declaration = try self.importAs(@FieldType(Container.Member, "declaration"), .{
            .name = raw(.ident, raw_name),
            .declaration = .{ .kind = kind, .type_expression = type_expression, .value = value },
            .visibility = visibility,
        }),
    };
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
    return self.box(try self.importAs(FunctionDeclaration, .{
        .parameters = parameters,
        .return_type = return_type orelse &void_expr,
        .body = .{ .statements = body_statements },
    }));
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
    }, true, descriptor_check.FastSink{});
    try descriptor_check.externLibrary(options.modifier, false);
    return self.box(try self.importAs(FunctionDeclaration, merge(.{
        .modifier = RawModifier{ .modifier = options.modifier },
        .parameters = parameters,
        .return_type = return_type orelse &void_expr,
        .body = .{ .statements = body_statements },
    }, options)));
}

/// Allocate a `Declaration` (`const` or `var` binding), deep-copying expressions into the arena.
pub fn decl(
    self: *Self,
    kind: BindingKind,
    type_expression: ?*const Expression,
    value: *const Expression,
) BuildError!*const Declaration {
    return self.box(try self.importAs(Declaration, .{
        .kind = kind,
        .type_expression = type_expression,
        .value = value,
    }));
}

/// Allocate a struct `Container`, validating all member names and deep-copying every member.
///
/// Leaves `backing_type == null`; use `packedStructDecl` for `packed struct(T)`.
pub fn structDecl(
    self: *Self,
    members: []const Container.Member,
    layout: Container.Layout,
) BuildError!*const Container {
    return self.box(try self.importAs(Container, .{
        .kind = Container.Kind{ .@"struct" = .{ .layout = layout } },
        .members = members,
    }));
}

/// Allocate a `packed struct(backing_type)` `Container`, validating spellings and
/// deep-copying `backing_type` and every member into the builder arena.
///
/// Validates `backing_type` and `members` before allocating persistent arena descriptors.
/// Use `structDecl(members, .@"packed")` when the backing integer should be inferred.
pub fn packedStructDecl(
    self: *Self,
    members: []const Container.Member,
    backing_type: *const Expression,
) BuildError!*const Container {
    return self.box(try self.importAs(Container, .{
        .kind = Container.Kind{ .@"struct" = .{
            .layout = .@"packed",
            .backing_type = backing_type.*,
        } },
        .members = members,
    }));
}

/// Allocate an enum `Container`, validating `backing_type`/field names and deep-copying fields.
pub fn enumDecl(
    self: *Self,
    backing_type: ?[]const u8,
    fields: []const Field,
    non_exhaustive: bool,
) BuildError!*const Container {
    if (backing_type) |spelling| {
        try Identifier.validate(spelling);
        if (std.zig.isUnderscore(spelling)) return error.InvalidIdentifier;
    }
    const copied_fields = try self.importAs([]const Field, fields);
    const copied_backing: ?Expression = if (backing_type) |spelling|
        .{ .identifier = try self.dupeOwned(spelling) }
    else
        null;
    return self.box(Container{
        .kind = .{ .@"enum" = .{
            .backing_type = copied_backing,
            .non_exhaustive = non_exhaustive,
        } },
        .members = try self.wrapFields(copied_fields),
    });
}

/// Allocate a union `Container`, validating field names and deep-copying `tag_type` and `fields`.
pub fn unionDecl(
    self: *Self,
    tag_type: Container.UnionTag,
    fields: []const Field,
) BuildError!*const Container {
    const copied_tag = try self.importAs(Container.UnionTag, tag_type);
    const copied_fields = try self.importAs([]const Field, fields);
    return self.box(Container{
        .kind = .{ .@"union" = copied_tag },
        .members = try self.wrapFields(copied_fields),
    });
}

fn wrapFields(self: *Self, fields: []const Field) AllocError![]const Container.Member {
    if (fields.len == 0) return &.{};
    const members = try self.allocator().alloc(Container.Member, fields.len);
    for (fields, members) |item, *slot| slot.* = .{ .field = item };
    try self.markOwnedSlice(members);
    return members;
}

const RawKind = enum { ident, capture, binding, builtin };

fn Raw(comptime kind: RawKind) type {
    return struct {
        pub const raw_kind = kind;
        bytes: []const u8,
    };
}

fn raw(comptime kind: RawKind, bytes: []const u8) Raw(kind) {
    return .{ .bytes = bytes };
}

fn rawOpt(comptime kind: RawKind, bytes: ?[]const u8) ?Raw(kind) {
    return if (bytes) |val| .{ .bytes = val } else null;
}

const RawCapture = struct { capture: ControlFlow.Capture };
const RawCaptureSlice = struct { captures: []const ControlFlow.Capture };
const RawElseBranch = struct { branch: ControlFlow.ElseBranch };
const RawModifier = struct { modifier: FunctionDeclaration.Modifier };

fn rawCap(capture: ?ControlFlow.Capture) ?RawCapture {
    return if (capture) |val| .{ .capture = val } else null;
}

fn rawElse(branch: ?ControlFlow.ElseBranch) ?RawElseBranch {
    return if (branch) |val| .{ .branch = val } else null;
}

fn Merged(comptime Primary: type, comptime Options: type) type {
    return struct {
        pub const is_merged = true;
        primary: Primary,
        options: Options,
    };
}

fn merge(primary: anytype, options: anytype) Merged(@TypeOf(primary), @TypeOf(options)) {
    return .{ .primary = primary, .options = options };
}

fn isRawType(comptime Candidate: type) bool {
    return @typeInfo(Candidate) == .@"struct" and @hasDecl(Candidate, "raw_kind");
}

fn isMergedType(comptime Candidate: type) bool {
    return @typeInfo(Candidate) == .@"struct" and @hasDecl(Candidate, "is_merged");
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

fn escapeName(self: *Self, raw_bytes: []const u8, comptime is_capture: bool) IdentError![]const u8 {
    const escaped = if (is_capture)
        try Identifier.escapeCapture(self.allocator(), raw_bytes)
    else
        try Identifier.escape(self.allocator(), raw_bytes);
    try self.markOwnedSlice(escaped);
    return escaped;
}

fn escapeCapture(self: *Self, capture: ControlFlow.Capture) IdentError!ControlFlow.Capture {
    return .{
        .name = try self.escapeName(capture.name, true),
        .by_pointer = capture.by_pointer,
    };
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

fn boxExpr(
    self: *Self,
    comptime tag: std.meta.Tag(Expression),
    payload: anytype,
) BuildError!*const Expression {
    const imported = try self.importAs(@FieldType(Expression, @tagName(tag)), payload);
    return self.box(@unionInit(Expression, @tagName(tag), imported));
}

fn stmt(
    self: *Self,
    comptime tag: std.meta.Tag(Block.Statement),
    payload: anytype,
) BuildError!Block.Statement {
    const imported = try self.importAs(@FieldType(Block.Statement, @tagName(tag)), payload);
    return @unionInit(Block.Statement, @tagName(tag), imported);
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
    if (FieldType == []const u8 and ValueType == []const u8) {
        const role = comptime descriptor_check.stringFieldRole(ParentType, field_name);
        return descriptor_check.validateNameRole(role, field_value);
    }
    if (FieldType == ?[]const u8 and ValueType == ?[]const u8) {
        const role = comptime descriptor_check.stringFieldRole(ParentType, field_name);
        if (field_value) |spelling| return descriptor_check.validateNameRole(role, spelling);
        return;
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
    if (comptime isRawType(ValueType)) {
        return switch (ValueType.raw_kind) {
            .ident, .capture => descriptor_check.validateRawName(value.bytes),
            .binding => descriptor_check.validateNameRole(.binding, value.bytes),
            .builtin => Identifier.validateBuiltin(value.bytes),
        };
    }
    if (ValueType == RawCapture) return descriptor_check.validateRawName(value.capture.name);
    if (ValueType == RawCaptureSlice) {
        for (value.captures) |cap| try descriptor_check.validateRawName(cap.name);
        return;
    }
    if (ValueType == RawElseBranch) {
        if (value.branch.capture) |cap| try descriptor_check.validateRawName(cap);
        return self.validateAs(ControlFlow.Body, value.branch.body, seen);
    }
    if (ValueType == RawModifier) return;
    if (ValueType == StructInitField) {
        try descriptor_check.validateRawName(value.name);
        return self.validateAs(Expression, value.value, seen);
    }
    if (comptime @typeInfo(Target) == .pointer and
        @typeInfo(Target).pointer.size == .one and @typeInfo(ValueType) != .pointer)
    {
        return self.validateAs(@typeInfo(Target).pointer.child, value, seen);
    }
    if (comptime isMergedType(ValueType)) {
        const info = @typeInfo(Target).@"struct";
        inline for (info.field_names, info.field_types) |name, FieldType| {
            if (@hasField(@TypeOf(value.primary), name)) {
                try self.validateField(Target, name, FieldType, @field(value.primary, name), seen);
            } else if (@hasField(@TypeOf(value.options), name)) {
                try self.validateField(Target, name, FieldType, @field(value.options, name), seen);
            }
        }
        return;
    }
    if (comptime @typeInfo(ValueType) == .pointer and
        @typeInfo(ValueType).pointer.size == .one and @typeInfo(Target) != .pointer)
    {
        if (isStaticExpr(value)) return;
        const key = NodeKey.of(value);
        if (self.owned_ptrs.contains(key) or seen.contains(key)) return;
        try self.validateAs(Target, value.*, seen);
        try seen.put(self.arena.child_allocator, key, {});
        return;
    }
    if (Target == Expression) return self.validateExpr(value, seen);
    if (Target == FunctionDeclaration.Modifier) {
        return descriptor_check.externLibrary(value, true);
    }
    switch (@typeInfo(Target)) {
        .void, .bool, .int, .float, .@"enum" => {},
        .optional => |info| if (comptime @typeInfo(ValueType) == .optional) {
            if (value) |inner| try self.validateAs(info.child, inner, seen);
        } else try self.validateAs(info.child, value, seen),
        .pointer => |info| switch (info.size) {
            .one => {
                if (isStaticExpr(value)) return;
                const key = NodeKey.of(value);
                if (self.owned_ptrs.contains(key) or seen.contains(key)) return;
                try self.validateAs(info.child, value.*, seen);
                try seen.put(self.arena.child_allocator, key, {});
            },
            .slice => {
                if (info.child == u8) {
                    @compileError("Builder.validateAs encountered unhandled string slice");
                }
                if (value.len == 0) return;
                const key = NodeKey.of(value);
                if (self.owned_ptrs.contains(key) or seen.contains(key)) return;
                for (value) |item| try self.validateAs(info.child, item, seen);
                try seen.put(self.arena.child_allocator, key, {});
            },
            else => @compileError("Builder.validateAs unsupported pointer: " ++ @typeName(Target)),
        },
        .@"struct" => |info| inline for (info.field_names, info.field_types) |name, FieldType| {
            if (@hasField(ValueType, name)) {
                try self.validateField(Target, name, FieldType, @field(value, name), seen);
            }
        },
        .@"union" => switch (value) {
            inline else => |payload, tag| try self.validateAs(
                @FieldType(Target, @tagName(tag)),
                payload,
                seen,
            ),
        },
        else => @compileError("Builder.validateAs unsupported type: " ++ @typeName(Target)),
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
            const key = NodeKey.of(names);
            if (self.owned_ptrs.contains(key) or seen.contains(key)) return;
            for (names) |name| try Identifier.validate(name);
            try seen.put(self.arena.child_allocator, key, {});
        },
        inline else => |payload| try self.validateAs(@TypeOf(payload), payload, seen),
    }
}

fn cloneAs(
    self: *Self,
    comptime Target: type,
    value: anytype,
    memo: *CloneMemo,
) BuildError!Target {
    const ValueType = @TypeOf(value);
    if (Target == @FieldType(Expression, "type_description")) return value;
    if (comptime isRawType(ValueType)) {
        return switch (ValueType.raw_kind) {
            .ident => try self.escapeName(value.bytes, false),
            .capture => try self.escapeName(value.bytes, true),
            .binding, .builtin => try self.dupeOwned(value.bytes),
        };
    }
    if (ValueType == RawCapture) return try self.escapeCapture(value.capture);
    if (ValueType == RawCaptureSlice) {
        const copied = try self.allocator().alloc(ControlFlow.Capture, value.captures.len);
        for (value.captures, copied) |cap, *slot| slot.* = try self.escapeCapture(cap);
        try self.markOwnedSlice(copied);
        return copied;
    }
    if (ValueType == RawElseBranch) return .{
        .capture = if (value.branch.capture) |cap| try self.escapeName(cap, true) else null,
        .body = try self.cloneAs(ControlFlow.Body, value.branch.body, memo),
    };
    if (ValueType == RawModifier) {
        return switch (value.modifier) {
            .@"extern" => |maybe_raw| .{
                .@"extern" = if (maybe_raw) |raw_lib| extern_lib_blk: {
                    const literal = (try Literal.string(self.allocator(), raw_lib)).string_literal;
                    try self.markOwnedSlice(literal);
                    break :extern_lib_blk literal;
                } else null,
            },
            else => value.modifier,
        };
    }
    if (ValueType == StructInitField) {
        return .{
            .name = try self.escapeName(value.name, false),
            .value = try self.cloneAs(Expression, value.value, memo),
        };
    }
    if (comptime @typeInfo(Target) == .pointer and
        @typeInfo(Target).pointer.size == .one and @typeInfo(ValueType) != .pointer)
    {
        return self.box(try self.cloneAs(@typeInfo(Target).pointer.child, value, memo));
    }
    if (comptime isMergedType(ValueType)) {
        const info = @typeInfo(Target).@"struct";
        var copied: Target = undefined;
        inline for (
            info.field_names,
            info.field_types,
            info.field_attrs,
        ) |field_name, FieldType, attrs| {
            @field(copied, field_name) = if (@hasField(@TypeOf(value.primary), field_name))
                try self.cloneAs(FieldType, @field(value.primary, field_name), memo)
            else if (@hasField(@TypeOf(value.options), field_name))
                try self.cloneAs(FieldType, @field(value.options, field_name), memo)
            else
                comptime attrs.defaultValue(FieldType).?;
        }
        return copied;
    }
    if (comptime @typeInfo(ValueType) == .pointer and
        @typeInfo(ValueType).pointer.size == .one and @typeInfo(Target) != .pointer)
    {
        if (isStaticExpr(value) or self.owned_ptrs.contains(NodeKey.of(value))) return value.*;
        return self.cloneAs(Target, value.*, memo);
    }
    return switch (@typeInfo(Target)) {
        .void, .bool, .int, .float, .@"enum" => value,
        .optional => |info| if (comptime @typeInfo(ValueType) == .optional)
            (if (value) |inner| try self.cloneAs(info.child, inner, memo) else null)
        else
            try self.cloneAs(info.child, value, memo),
        .pointer => |info| switch (info.size) {
            .one => ptr_blk: {
                if (comptime !info.attrs.@"const") {
                    @compileError("Builder.cloneAs expects const pointer, found " ++
                        @typeName(Target));
                }
                if (isStaticExpr(value)) break :ptr_blk value;
                const key = NodeKey.of(value);
                if (self.owned_ptrs.contains(key)) break :ptr_blk value;
                if (memo.get(key)) |cached_addr| break :ptr_blk @ptrFromInt(cached_addr);
                const boxed = try self.box(try self.cloneAs(info.child, value.*, memo));
                try memo.put(self.arena.child_allocator, key, @intFromPtr(boxed));
                break :ptr_blk boxed;
            },
            .slice => slice_blk: {
                if (comptime info.sentinel_ptr != null) {
                    @compileError("Builder.cloneAs unsupported sentinel slice: " ++
                        @typeName(Target));
                }
                if (value.len == 0) break :slice_blk &.{};
                if (comptime @typeInfo(ValueType).pointer.child != info.child) {
                    const items = try self.allocator().alloc(info.child, value.len);
                    for (value, items) |item, *slot| {
                        slot.* = try self.cloneAs(info.child, item, memo);
                    }
                    try self.markOwnedSlice(items);
                    break :slice_blk items;
                }
                const key = NodeKey.of(value);
                if (self.owned_ptrs.contains(key)) break :slice_blk value;
                if (memo.get(key)) |cached_addr| {
                    const ptr: [*]const info.child = @ptrFromInt(cached_addr);
                    break :slice_blk ptr[0..value.len];
                }
                const copied = if (info.child == u8)
                    try self.allocator().dupe(u8, value)
                else elem_blk: {
                    const items = try self.allocator().alloc(info.child, value.len);
                    for (value, items) |item, *slot| {
                        slot.* = try self.cloneAs(info.child, item, memo);
                    }
                    break :elem_blk items;
                };
                try self.markOwnedSlice(copied);
                try memo.put(self.arena.child_allocator, key, @intFromPtr(copied.ptr));
                break :slice_blk copied;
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
                else
                    comptime attrs.defaultValue(FieldType).?;
            }
            break :struct_blk copied;
        },
        .@"union" => |info| union_blk: {
            if (info.tag_type == null) {
                @compileError("Builder.cloneAs requires tagged union, found " ++ @typeName(Target));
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
