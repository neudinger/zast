//! Composable descriptions for Zig values and types.
//!
//! See `Expression` for ownership rules, context setup, and examples covering
//! precedence, binary and unary operators, indexing and slicing, compound
//! types, calls, builtins, and initializers.

const std = @import("std");
const AstContext = @import("AstContext.zig");
const Block = @import("Block.zig");
const ChildNodes = @import("ChildNodes.zig");
const ControlFlow = @import("ControlFlow.zig");
const Ast = std.zig.Ast;
const Token = std.zig.Token;

/// Emit an expression, wrapping it in parentheses when `needs_parens` is `true`.
/// Package-internal helper shared with `Block` and `ControlFlow`.
pub fn emitGroupedIf(
    expression: Expression,
    allocator: std.mem.Allocator,
    context: *AstContext,
    needs_parens: bool,
) anyerror!Ast.Node.Index {
    return expression.emitWithGrouping(allocator, context, needs_parens);
}

/// Return the Zig token tag for a binary operator.
/// Package-internal helper shared with `Block.CompoundAssignOperator`.
pub fn binaryTokenTag(operator: Expression.BinaryOperator) Token.Tag {
    return operator.tokenTag();
}

/// Emit an expression at `minimum_precedence`, inserting parentheses below that tier.
/// Package-internal helper shared with `ControlFlow`.
pub fn emitAtPrecedence(
    expression: Expression,
    allocator: std.mem.Allocator,
    context: *AstContext,
    minimum_precedence: Expression.Precedence,
) anyerror!Ast.Node.Index {
    return emitGroupedIf(
        expression,
        allocator,
        context,
        @backingInt(expression.precedence()) < @backingInt(minimum_precedence),
    );
}

/// Emit an upper bound immediately after `..` (in slices or `for` ranges), grouping
/// dot-leading expressions so Zig's renderer never merges `..` and `.` into `...`.
/// Package-internal helper shared with `ControlFlow`.
pub fn emitRangeBound(
    expression: Expression,
    allocator: std.mem.Allocator,
    context: *AstContext,
) anyerror!Ast.Node.Index {
    return emitGroupedIf(expression, allocator, context, startsWithPeriod(expression));
}

/// Walk the unparenthesized leftmost operand chain to its leading leaf,
/// returning `null` when `.grouped` or parent precedence already emits `(`.
fn leftmost(expression: Expression) ?Expression {
    var current = expression;
    while (true) switch (current) {
        .grouped => return null,
        inline .struct_init, .array_init => |init_expr| {
            const type_expr = init_expr.type_expression orelse return current;
            if (@backingInt(type_expr.precedence()) <
                @backingInt(Expression.Precedence.type_prefix))
            {
                return null;
            }
            current = type_expr.*;
        },
        inline .binary, .shift_left, .@"orelse", .@"catch" => |operands| {
            if (current.binaryLeftNeedsParens(operands.left.*)) return null;
            current = operands.left.*;
        },
        inline .error_union_type,
        .field_access,
        .array_access,
        .slice,
        .deref,
        .unwrap_optional,
        .call,
        => |payload, kind| {
            const child: Expression = switch (kind) {
                .error_union_type => payload.error_set.*,
                .field_access, .array_access, .slice => payload.base.*,
                .deref, .unwrap_optional => payload.*,
                .call => payload.callee.*,
                else => comptime unreachable,
            };
            if (@backingInt(child.precedence()) < @backingInt(Expression.Precedence.suffix)) {
                return null;
            }
            current = child;
        },
        else => return current,
    };
}

/// Report whether emitting `expression` starts with a `.` token that Zig's
/// slice renderer could merge with a preceding `..` into `...`.
fn startsWithPeriod(expression: Expression) bool {
    const leaf = leftmost(expression) orelse return false;
    return leaf == .enum_literal or leaf == .struct_init or leaf == .array_init;
}

fn startsWithBlock(expression: Expression) bool {
    return if (leftmost(expression)) |leaf| leaf == .block else false;
}

/// Report whether `expression`'s leading token is a `{`, `label: {`, `switch`,
/// or `label: switch` that statement parsers would split from following syntax.
/// Package-internal helper shared with `Block`.
pub fn startsWithBlockOrSwitch(expression: Expression) bool {
    const leaf = leftmost(expression) orelse return false;
    return leaf == .block or leaf == .@"switch";
}

/// Report whether emitting `expression` bare in statement position requires
/// grouping so Zig does not split a leading block or `switch` from trailing
/// operators, suffixes, or clauses. Package-internal helper shared with `Block`.
pub fn needsStatementGrouping(expression: Expression) bool {
    return switch (expression) {
        .block, .@"switch" => false,
        .@"comptime" => |inner| inner.* != .block and startsWithBlock(inner.*),
        .@"if" => |cond| (cond.then_expression.* != .block and
            startsWithBlock(cond.then_expression.*)) or
            needsStatementGrouping(cond.else_expression.*),
        else => startsWithBlockOrSwitch(expression),
    };
}

/// Report whether emitting `expression` terminates with a block or `switch`
/// brace that must not be followed by `;` at block statement level.
/// Package-internal helper shared with `Block`.
pub fn endsWithBlock(expression: Expression) bool {
    return switch (expression) {
        .block, .@"switch" => true,
        .@"if" => |cond| endsWithBlock(cond.else_expression.*),
        .@"comptime" => |inner| inner.* == .block,
        else => false,
    };
}

/// Jump construct selector shared by `Block.Statement` and `Expression` emission.
/// Package-internal helper shared with `Block`.
pub const JumpKind = enum { @"return", @"break", @"continue" };

/// Emit `return [val]`, `break [:label] [val]`, or `continue [:label] [val]` without `;`.
/// Package-internal helper shared with `Block`.
pub fn emitJump(
    allocator: std.mem.Allocator,
    context: *AstContext,
    comptime kind: JumpKind,
    label: ?[]const u8,
    value: ?Expression,
) anyerror!Ast.Node.Index {
    const keyword = @field(Token.Tag, "keyword_" ++ @tagName(kind));
    const tag = @field(Ast.Node.Tag, @tagName(kind));
    const keyword_token = try context.token(allocator, keyword, null);
    var label_token: Ast.OptionalTokenIndex = .none;
    if (kind != .@"return") {
        if (label) |name| {
            _ = try context.token(allocator, .colon, null);
            label_token = .fromToken(try context.token(allocator, .identifier, name));
        }
    }
    const value_node = try Expression.emitOptional(value, allocator, context, &.{}, &.{});
    return context.addNode(allocator, tag, keyword_token, if (kind == .@"return")
        .{ .opt_node = value_node }
    else
        .{ .opt_token_and_opt_node = .{ label_token, value_node } });
}

/// A borrowed, acyclic description of a Zig value expression or type expression.
///
/// ## Usage
///
/// Use `const Expression = @import("zast").Expression;`.
///
/// ## Ownership and errors
///
/// This is a generator description, not an `std.zig.Ast.Node` or a generated
/// runtime value. Recursive variants point to other `Expression` values and
/// must form an acyclic graph. Children can be shared, but each occurrence emits
/// fresh syntax. Descriptions borrow their strings and children until `emit`
/// returns; no copying occurs before emission.
/// Emission copies spellings into an `AstContext` and allocates its nodes with the
/// supplied allocator. No description here needs its own `deinit`.
///
/// Allocating emitters may leave partial syntax on failure; discard that output.
/// Spellings and semantic validity remain the caller's responsibility; Zig
/// performs name resolution and type checking on the generated code.
///
/// ## Example setup
///
/// Examples assume the import above and:
///
/// - `AstContext = @import("zast").AstContext`.
/// - An `allocator` and `var context: AstContext = .{};`.
/// - Node zero reserved as `.root` before emitting any child nodes.
///
/// `AstContext` contains a complete example of finalizing and rendering a tree.
///
/// ## Precedence example
///
/// Compose expressions from stable child descriptions; precedence adds the
/// parentheses needed to preserve their meaning:
///
/// ```zig
/// const literal_one: Expression = .{ .integer_literal = "1" };
/// const shift_amount: Expression = .{ .integer_literal = "4" };
/// const shifted_value: Expression = .{
///     .shift_left = .{ .left = &literal_one, .right = &shift_amount },
/// };
/// const negative_flag: Expression = .{ .negate = &shifted_value };
/// const expression_node = try negative_flag.emit(allocator, &context);
/// // Attach expression_node to an enclosing construct.
/// ```
///
/// ### Expected output
///
/// Expression inside a completed AST, without a semicolon:
///
/// ```zig
/// -(1 << 4)
/// ```
///
/// ## Binary and unary operators
///
/// General `.binary` and `.unary` expressions cover the operators listed in
/// `BinaryOperator` and `UnaryOperator` (excluding `orelse`, `catch`, and
/// `try`, which uses `.@"try"`), inserting parentheses when needed to preserve
/// precedence, associativity, non-chainable comparisons, and mixed bitwise
/// chains. With the context setup above:
///
/// ```zig
/// const Declaration = @import("zast").Declaration;
/// const left: Expression = .{ .identifier = "left" };
/// const middle: Expression = .{ .identifier = "middle" };
/// const right: Expression = .{ .identifier = "right" };
/// const difference: Expression = .{ .binary = .{
///     .operator = .sub,
///     .left = &middle,
///     .right = &right,
/// } };
/// const right_nested: Expression = .{ .binary = .{
///     .operator = .sub,
///     .left = &left,
///     .right = &difference,
/// } };
/// const masked: Expression = .{ .binary = .{
///     .operator = .bit_and,
///     .left = &left,
///     .right = &middle,
/// } };
/// const inverted: Expression = .{ .unary = .{
///     .operator = .bit_not,
///     .operand = &right,
/// } };
/// const combined: Expression = .{ .binary = .{
///     .operator = .bit_or,
///     .left = &masked,
///     .right = &inverted,
/// } };
/// const remainder: Expression = .{ .binary = .{
///     .operator = .mod,
///     .left = &left,
///     .right = &right,
/// } };
/// try (Declaration{ .value = right_nested }).emit(allocator, &context, "difference", .public);
/// try (Declaration{ .value = combined }).emit(allocator, &context, "combined", .public);
/// try (Declaration{ .value = remainder }).emit(allocator, &context, "remainder", .public);
/// ```
///
/// ### Expected output
///
/// After finalizing and rendering the context:
///
/// ```zig
/// pub const difference = left - (middle - right);
/// pub const combined = (left & middle) | ~right;
/// pub const remainder = left % right;
/// ```
///
/// `.mod` always emits Zig's `%` remainder operator verbatim rather than
/// rewriting to `@mod` or `@rem`. Legacy `.shift_left`, `.negate`, and
/// `.address_of` remain equivalent shorthands.
///
/// ## Indexing, slicing, dereference, and unwrap
///
/// Postfix `.array_access`, `.slice`, `.deref`, and `.unwrap_optional` share
/// `.suffix` precedence with `.field_access` and `.call`, so chains stay flat
/// while lower-precedence bases group automatically. Writable forms such as
/// `.array_access`, `.deref`, and chained targets (for example `data[0..2][0]`
/// or `maybe.?.*`) work in `Block.Statement.assignment`; a bare `.slice` is a
/// value expression, not directly assignable. With the context setup above
/// (assuming `row`, `start`, `end`, `ptr`, and `maybe` exist in scope):
///
/// ```zig
/// const Declaration = @import("zast").Declaration;
/// const row: Expression = .{ .identifier = "row" };
/// const index: Expression = .{ .integer_literal = "0" };
/// const start: Expression = .{ .identifier = "start" };
/// const end: Expression = .{ .identifier = "end" };
/// const ptr: Expression = .{ .identifier = "ptr" };
/// const maybe: Expression = .{ .identifier = "maybe" };
/// const element: Expression = .{ .array_access = .{ .base = &row, .index = &index } };
/// const window: Expression = .{ .slice = .{
///     .base = &row,
///     .start = &start,
///     .end = &end,
///     .sentinel = &index,
/// } };
/// const value: Expression = .{ .deref = &ptr };
/// const unwrapped: Expression = .{ .unwrap_optional = &maybe };
/// try (Declaration{ .value = element }).emit(allocator, &context, "element", .public);
/// try (Declaration{ .value = window }).emit(allocator, &context, "window", .public);
/// try (Declaration{ .value = value }).emit(allocator, &context, "value", .public);
/// try (Declaration{ .value = unwrapped }).emit(allocator, &context, "unwrapped", .public);
/// ```
///
/// ### Expected output
///
/// After finalizing and rendering the context:
///
/// ```zig
/// pub const element = row[0];
/// pub const window = row[start..end :0];
/// pub const value = ptr.*;
/// pub const unwrapped = maybe.?;
/// ```
///
/// ## Compound types
///
/// Compound descriptions also work as named aliases through `Declaration`. With
/// the context setup above, the following emits six complete declarations:
///
/// ```zig
/// const Declaration = @import("zast").Declaration;
/// const byte_type: Expression = .{ .identifier = "u8" };
/// const length: Expression = .{ .integer_literal = "4" };
/// const zero: Expression = .{ .integer_literal = "0" };
/// const alignment: Expression = .{ .integer_literal = "1" };
/// const buffer: Expression = .{ .array_type = .{
///     .length = &length, .child_type = &byte_type, .sentinel = &zero,
/// } };
/// const raw_bytes: Expression = .{ .pointer_type = .{
///     .child_type = &byte_type, .kind = .{ .many = &zero },
///     .is_allowzero = true, .alignment = &alignment,
///     .is_const = true, .is_volatile = true,
/// } };
/// const c_bytes: Expression = .{ .pointer_type = .{
///     .child_type = &byte_type, .kind = .c,
/// } };
/// const text: Expression = .{ .slice_type = .{
///     .child_type = &byte_type, .sentinel = &zero, .is_const = true,
/// } };
/// const failures: Expression = .{ .error_set_type = &.{"Invalid"} };
/// const result: Expression = .{ .error_union_type = .{
///     .error_set = &failures, .payload_type = &text,
/// } };
/// try (Declaration{ .value = buffer }).emit(allocator, &context, "Buffer", .public);
/// try (Declaration{ .value = raw_bytes }).emit(allocator, &context, "RawBytes", .public);
/// try (Declaration{ .value = c_bytes }).emit(allocator, &context, "CBytes", .public);
/// try (Declaration{ .value = text }).emit(allocator, &context, "Text", .public);
/// try (Declaration{ .value = failures }).emit(allocator, &context, "Failure", .public);
/// try (Declaration{ .value = result }).emit(allocator, &context, "Result", .public);
/// ```
///
/// ### Expected output
///
/// After finalizing and rendering the context:
///
/// ```zig
/// pub const Buffer = [4:0]u8;
/// pub const RawBytes = [*:0]allowzero align(1) const volatile u8;
/// pub const CBytes = [*c]u8;
/// pub const Text = [:0]const u8;
/// pub const Failure = error{Invalid};
/// pub const Result = error{Invalid}![:0]const u8;
/// ```
///
/// ## Calls and builtins
///
/// Calls compose with member access and other calls. With `Declaration` and the
/// context setup above, this builds a call through an imported namespace:
///
/// ```zig
/// const standard_library: Expression = .{ .builtin_call = .{
///     .name = "@import", .arguments = &.{.{ .string_literal = "\"std\"" }},
/// } };
/// const math_namespace: Expression = .{ .field_access = .{
///     .base = &standard_library, .name = "math",
/// } };
/// const rotate_function: Expression = .{ .field_access = .{
///     .base = &math_namespace, .name = "rotl",
/// } };
/// const rotation: Expression = .{ .call = .{
///     .callee = &rotate_function,
///     .arguments = &.{
///         .{ .identifier = "u8" },
///         .{ .integer_literal = "21" },
///         .{ .integer_literal = "1" },
///     },
/// } };
/// try (Declaration{ .value = rotation }).emit(allocator, &context, "answer", .public);
/// ```
///
/// ### Expected output
///
/// The generated declaration evaluates to 42:
///
/// ```zig
/// pub const answer = @import("std").math.rotl(u8, 21, 1);
/// ```
///
/// Emission writes the invocation; it does not call the function. Zig checks
/// names, argument counts, and types when the generated code is compiled.
///
/// ## Initializers and enum literals
///
/// Initializers compose values without declaring new types. With `Declaration`
/// and the context setup above:
///
/// ```zig
/// const options: Expression = .{ .struct_init = .{ .fields = &.{
///     .{ .name = "required", .value = .{ .identifier = "true" } },
/// } } };
/// const empty: Expression = .{ .struct_init = .{} };
/// const status: Expression = .{ .enum_literal = "unknown" };
/// const values: Expression = .{ .array_init = .{ .elements = &.{
///     status, .{ .enum_literal = "string" },
/// } } };
/// try (Declaration{ .value = options }).emit(allocator, &context, "options", .public);
/// try (Declaration{ .value = empty }).emit(allocator, &context, "empty", .public);
/// try (Declaration{ .value = status }).emit(allocator, &context, "status", .public);
/// try (Declaration{ .value = values }).emit(allocator, &context, "values", .public);
/// ```
///
/// ### Expected output
///
/// ```zig
/// pub const options = .{ .required = true };
/// pub const empty = .{};
/// pub const status = .unknown;
/// pub const values = .{ .unknown, .string };
/// ```
///
/// Set an initializer's `type_expression` to emit `Options{ ... }` or `[2]u8{ ... }`.
/// Named fields and positional elements cannot be mixed in one initializer.
/// Field names are syntax tokens; their values supply the child AST nodes.
///
/// ## Typed initializers
///
/// With `Declaration` and a fresh context, an explicit type selects a named
/// struct initializer or a typed array initializer. The generated file must
/// separately declare `Options`, for example `const Options = struct { required: bool };`.
///
/// ```zig
/// const options_type: Expression = .{ .identifier = "Options" };
/// const options: Expression = .{ .struct_init = .{
///     .type_expression = &options_type,
///     .fields = &.{.{ .name = "required", .value = .{ .identifier = "true" } }},
///     .trailing_comma = true,
/// } };
/// const byte_type: Expression = .{ .identifier = "u8" };
/// const length: Expression = .{ .integer_literal = "2" };
/// const pair_type: Expression = .{ .array_type = .{
///     .length = &length, .child_type = &byte_type,
/// } };
/// const bytes: Expression = .{ .array_init = .{
///     .type_expression = &pair_type,
///     .elements = &.{ .{ .integer_literal = "1" }, .{ .integer_literal = "2" } },
/// } };
/// try (Declaration{ .value = options }).emit(allocator, &context, "options", .public);
/// try (Declaration{ .value = bytes }).emit(allocator, &context, "bytes", .public);
/// ```
///
/// ### Expected output
///
/// ```zig
/// pub const options = Options{
///     .required = true,
/// };
/// pub const bytes = [2]u8{ 1, 2 };
/// ```
pub const Expression = union(enum) {
    /// One nonnegative Zig integer numeral, such as `42` or `0xff`.
    /// For `-1`, use `.negate` around `.integer_literal = "1"`.
    integer_literal: []const u8,
    /// Complete quoted Zig string spelling, e.g. `.string_literal = "\"hello\""`.
    /// Contents are copied verbatim; this does not quote or escape raw text.
    string_literal: []const u8,
    /// Complete Zig character spelling, e.g. `.char_literal = "'x'"`.
    char_literal: []const u8,
    /// A variable/type identifier such as `counter` or `u32`, or an identifier
    /// AST literal such as `true`, `false`, or `null`. No name lookup is done.
    identifier: []const u8,
    /// Enum literal `.unknown` or `.string`; supply the name without its period.
    /// Escaped identifiers include their full spelling, e.g. `@"error"`.
    /// Zig resolves the target enum or tagged union from the surrounding context.
    enum_literal: []const u8,
    /// A borrowed generator's anonymous type expression. Use `fromType` to bind
    /// a descriptor to its `emitType` method without importing concrete generators.
    /// The method runs during emission in the same context; no root is registered.
    type_description: struct {
        /// Borrowed descriptor address, retained until emission finishes.
        descriptor: *const anyopaque,
        /// Typed adapter installed by `fromType`; propagates the generator's errors.
        emit_type: *const fn (*const anyopaque, std.mem.Allocator, *AstContext) anyerror!std.zig.Ast.Node.Index,
    },

    /// Prefix unary expression `op operand` for any `UnaryOperator`.
    /// Operands below `.prefix` precedence are grouped automatically.
    unary: struct {
        /// Prefix unary operator emitted before `operand`.
        operator: UnaryOperator,
        /// Borrowed operand expression, grouped automatically when needed.
        operand: *const Expression,
    },
    /// `-operand`; the child is grouped automatically when needed.
    negate: *const Expression,
    /// Pointer value `&value`; the child must be addressable in generated Zig.
    /// Use `.pointer_type` to describe the type `*T` instead.
    address_of: *const Expression,
    /// `try operand`: unwrap success or return its error from the enclosing function.
    /// The child must resolve to an error union; Zig checks the surrounding return
    /// type when compiling the output. This does not handle errors during emission.
    ///
    /// Example: `.{ .@"try" = &read_call }` emits `try read(bytes)` when `read_call`
    /// describes that call. A member access on this expression emits
    /// `(try read(bytes)).value`, preserving which result is unwrapped.
    @"try": *const Expression,
    /// `?T`, where the borrowed child expression must resolve to a type.
    optional_type: *const Expression,
    /// `[length]T` or `[length:sentinel]T`; all children are borrowed expressions.
    /// The length must resolve to a comptime integer and the sentinel to a value
    /// of the element type. Zig checks those semantics when compiling the output.
    /// For example, length `4`, sentinel `0`, and child type `u8` emit `[4:0]u8`.
    array_type: struct {
        /// Element count expression, without brackets.
        length: *const Expression,
        /// Expression resolving to the array element type.
        child_type: *const Expression,
        /// Null omits `:sentinel`; the sentinel is excluded from the length.
        sentinel: ?*const Expression = null,
    },
    /// Pointer type `*T`, `[*]T`, `[*:sentinel]T`, or `[*c]T`.
    /// Defaults preserve the single-item pointer API. This does not take an address.
    /// Address spaces and packed-field bit ranges are not supported.
    pointer_type: struct {
        /// Borrowed expression resolving to the pointed-to type.
        child_type: *const Expression,
        /// Select the pointer syntax. Only `.many` accepts a sentinel expression.
        /// `.single` emits `*T`; `.{ .many = null }` emits `[*]T`;
        /// `.{ .many = &zero }` emits `[*:0]T`; `.c` emits `[*c]T`.
        kind: union(enum) {
            /// One pointed-to value; no sentinel.
            single,
            /// Unknown-length sequence, optionally terminated by a sentinel.
            many: ?*const Expression,
            /// C-interoperability pointer; no sentinel.
            c,
        } = .single,
        /// Qualify the pointee as const; independent of `const`/`var` bindings.
        is_const: bool = false,
        /// Emit `volatile`, preserving observable accesses through the pointer.
        is_volatile: bool = false,
        /// Emit `allowzero`; zero becomes an allowed address, not an optional.
        /// Leave false for `.c`: C pointers already allow zero, and Zig rejects
        /// an explicit `allowzero` qualifier on them.
        is_allowzero: bool = false,
        /// Borrowed byte-alignment expression; null omits `align(...)`.
        alignment: ?*const Expression = null,
    },
    /// Slice type `[]T` or `[:sentinel]T`, with optional pointer qualifiers.
    /// For example, sentinel `0` and is_const emit `[:0]const T`.
    slice_type: struct {
        /// Borrowed expression resolving to the slice element type.
        child_type: *const Expression,
        /// Borrowed terminator expression; null emits an ordinary `[]T` slice.
        sentinel: ?*const Expression = null,
        /// Qualify the elements as const; independent of the binding's kind.
        is_const: bool = false,
        /// Emit `volatile` for accesses through the slice's pointer.
        is_volatile: bool = false,
        /// Emit `allowzero` for the slice's pointer.
        is_allowzero: bool = false,
        /// Borrowed byte-alignment expression; null omits `align(...)`.
        alignment: ?*const Expression = null,
    },
    /// Borrowed complete identifier spellings, such as `&.{"Invalid", "Missing"}`.
    /// Emits `error{ Invalid, Missing }`; an empty slice emits `error{}`.
    /// Supply escaped identifiers yourself. Names are tokens, not container field nodes.
    error_set_type: []const []const u8,
    /// Explicit error union `Error!T`. Use an identifier or inline error set on
    /// the left; the payload may be any composed type. This does not emit the
    /// function-specific inferred form `!T`. Nested unions associate to the right.
    error_union_type: struct {
        /// Borrowed expression resolving to an error set.
        error_set: *const Expression,
        /// Borrowed expression resolving to the success payload type.
        payload_type: *const Expression,
    },
    /// Binary expression `left op right` for any `BinaryOperator`.
    /// Operands are grouped automatically to preserve precedence, associativity,
    /// non-chainable comparisons, and mixed bitwise chains.
    binary: struct {
        /// Binary operator emitted between `left` and `right`.
        operator: BinaryOperator,
        /// Borrowed left-hand operand expression, grouped automatically when needed.
        left: *const Expression,
        /// Borrowed right-hand operand expression, grouped automatically when needed.
        right: *const Expression,
    },
    /// `left << right`, with automatic grouping of nested operands.
    shift_left: struct {
        /// Value expression to shift.
        left: *const Expression,
        /// Shift amount expression.
        right: *const Expression,
    },
    /// Qualified access such as `limits.maximum` or `schema.Reading`.
    field_access: struct {
        /// Expression before the period, grouped when its precedence requires it.
        base: *const Expression,
        /// Complete identifier spelling after the period; no leading `.`.
        name: []const u8,
    },
    /// Element indexing `base[index]`, such as `current[offset + 1]` or
    /// `trace[row][col]`. Chains at `.suffix` precedence and works as a
    /// writable target in `Block.Statement.assignment`.
    array_access: struct {
        /// Indexed expression before `[`, grouped when below `.suffix`.
        base: *const Expression,
        /// Index expression inside `[...]`, emitted at `Precedence.lowest`.
        index: *const Expression,
    },
    /// Sub-slice `base[start..]`, `base[start..end]`, `base[start.. :sentinel]`,
    /// or `base[start..end :sentinel]`. Selects `.slice_open`, `.slice`, or
    /// `.slice_sentinel` from `end` and `sentinel`.
    slice: struct {
        /// Sliced expression before `[`, grouped when below `.suffix`.
        base: *const Expression,
        /// Lower bound expression before `..`, emitted at `Precedence.lowest`.
        start: *const Expression,
        /// Optional exclusive upper bound after `..`; `null` emits an open slice.
        /// Dot-leading bounds are grouped automatically so `..` and `.` never
        /// render as `...`.
        end: ?*const Expression = null,
        /// Optional terminator expression after `:`; `null` omits `:sentinel`.
        sentinel: ?*const Expression = null,
    },
    /// Postfix pointer dereference `base.*`. Emits `.period_asterisk` and chains
    /// at `.suffix` precedence; valid as a writable assignment target.
    deref: *const Expression,
    /// Postfix optional unwrap `base.?`. Emits `.period` followed by
    /// `.question_mark` and chains at `.suffix` precedence.
    unwrap_optional: *const Expression,
    /// Named initializer `.{ .required = true }` or `Options{ .required = true }`.
    /// This constructs a value, including a tagged-union payload, not a type.
    struct_init: struct {
        /// Borrowed explicit type; null emits the inferred form `.{ ... }`.
        type_expression: ?*const Expression = null,
        /// Borrowed ordered field assignments; empty emits `.{}` or `Type{}`.
        fields: []const InitializerField = &.{},
        /// Append a comma after the final field, making Zig render one per line.
        /// Ignored for empty initializers; false keeps compact formatting.
        trailing_comma: bool = false,
    },
    /// Positional initializer `.{ 1, 2 }` or `[2]u8{ 1, 2 }` for tuples/arrays.
    /// An empty list uses the same AST form as an empty named initializer.
    array_init: struct {
        /// Borrowed explicit type; null emits the inferred form `.{ ... }`.
        type_expression: ?*const Expression = null,
        /// Borrowed ordered element expressions; no field names are emitted.
        elements: []const Expression = &.{},
        /// Append a comma after the final element; Zig controls line wrapping.
        /// Ignored for empty initializers.
        trailing_comma: bool = false,
    },
    /// Ordinary invocation `callee(arguments)`, including methods and functions
    /// returning types. Compose qualified callees with `.field_access`.
    ///
    /// The callee is grouped when required; arguments are complete expressions.
    /// For example, `.call = .{ .callee = &read_function }` emits `read()`.
    call: struct {
        /// Borrowed expression resolving to a function, such as `std.EnumArray`.
        callee: *const Expression,
        /// Borrowed arguments in source order; empty emits `()`. No trailing comma.
        arguments: []const Expression = &.{},
    },
    /// Compiler invocation such as `@import("std")`, `@This()`, or
    /// `@FieldType(Reading, "value")`. The builtin name is a token, not a callee
    /// expression.
    ///
    /// For example, `.builtin_call = .{ .name = "@This" }` emits `@This()`.
    builtin_call: struct {
        /// Complete builtin spelling including `@`; copied without validation.
        name: []const u8,
        /// Borrowed arguments in source order; empty emits `()`. No trailing comma.
        arguments: []const Expression = &.{},
    },
    /// Explicit `(expression)` even when precedence would not require grouping.
    grouped: *const Expression,
    /// Value-producing conditional `if (cond) [|val|] then_expr else [|err|] else_expr`.
    ///
    /// Both branches are required; borrows `ControlFlow.IfExpression` by pointer
    /// so ordinary `Expression` values remain compact. Emits at
    /// `Precedence.control_flow` (below `.bool_or`), grouping automatically inside
    /// operators, suffix chains, assignment targets, and type slots while keeping
    /// top-level bindings, assignment values, and `else if` chains flat.
    @"if": *const ControlFlow.IfExpression,
    /// Optional fallback `left orelse right` at `.bitwise` precedence (`40`).
    ///
    /// Groups mixed `.bitwise` operands on the left and lower/equal-precedence
    /// non-control-flow operands on the right; greedy control-flow RHS operands
    /// (`return`, `break`, `continue`, `if`, `comptime`) emit ungrouped unless the
    /// enclosing `orelse` sits on the left of another operator.
    @"orelse": struct {
        /// Optional-typed expression before `orelse`.
        left: *const Expression,
        /// Fallback expression (or `noreturn` jump) after `orelse`.
        right: *const Expression,
    },
    /// Error-union fallback `left catch [|err|] right` at `.bitwise` precedence (`40`).
    ///
    /// Shares `orelse` grouping rules; set `capture` to emit `|name|` after `catch`.
    @"catch": struct {
        /// Error-union expression before `catch`.
        left: *const Expression,
        /// Optional error capture identifier without pipes; copied without escaping.
        capture: ?[]const u8 = null,
        /// Fallback expression (or `noreturn` jump) after `catch [|err|]`.
        right: *const Expression,
    },
    /// Compile-time expression `comptime operand` at `Precedence.control_flow`.
    @"comptime": *const Expression,
    /// Block expression `[label:] { ... }` (`.primary` when labeled, `.initializer` otherwise).
    block: *const Block,
    /// Value-producing `[label:] switch (cond) { prongs... }` at `.primary` precedence.
    @"switch": *const ControlFlow.Switch,
    /// `return [expr]` as a `noreturn` expression (for example on the RHS of `orelse`/`catch`).
    @"return": ?*const Expression,
    /// `break [:label] [expr]` as a `noreturn` expression.
    @"break": *const Block.Jump,
    /// `continue [:label] [expr]` as a `noreturn` expression (including labeled `switch` continue).
    @"continue": *const Block.Jump,

    /// Zig binary operator connecting two expressions in `Expression.binary`.
    ///
    /// Variant names match `std.zig.Ast.Node.Tag` one-to-one for the 27
    /// supported `.node_and_node` binary operators (excluding `orelse` and
    /// `catch`). Use `precedence` to inspect grouping strength.
    pub const BinaryOperator = enum {
        /// Logical OR (`left or right`).
        bool_or,
        /// Logical AND (`left and right`).
        bool_and,
        /// Equality comparison (`left == right`); non-chainable without grouping.
        equal_equal,
        /// Inequality comparison (`left != right`); non-chainable without grouping.
        bang_equal,
        /// Less-than comparison (`left < right`); non-chainable without grouping.
        less_than,
        /// Less-than-or-equal comparison (`left <= right`); non-chainable without grouping.
        less_or_equal,
        /// Greater-than comparison (`left > right`); non-chainable without grouping.
        greater_than,
        /// Greater-than-or-equal comparison (`left >= right`); non-chainable without grouping.
        greater_or_equal,
        /// Bitwise AND (`left & right`).
        bit_and,
        /// Bitwise exclusive OR (`left ^ right`).
        bit_xor,
        /// Bitwise OR (`left | right`).
        bit_or,
        /// Left bit shift (`left << right`).
        shl,
        /// Saturating left bit shift (`left <<| right`).
        shl_sat,
        /// Right bit shift (`left >> right`).
        shr,
        /// Addition (`left + right`).
        add,
        /// Subtraction (`left - right`).
        sub,
        /// Wrapping addition (`left +% right`).
        add_wrap,
        /// Wrapping subtraction (`left -% right`).
        sub_wrap,
        /// Saturating addition (`left +| right`).
        add_sat,
        /// Saturating subtraction (`left -| right`).
        sub_sat,
        /// Compile-time array concatenation (`left ++ right`).
        array_cat,
        /// Multiplication (`left * right`).
        mul,
        /// Division (`left / right`).
        div,
        /// Remainder (`left % right`); emits Zig's `%` operator verbatim and never
        /// rewrites to `@mod` or `@rem`.
        mod,
        /// Wrapping multiplication (`left *% right`).
        mul_wrap,
        /// Saturating multiplication (`left *| right`).
        mul_sat,
        /// Error-set union (`ErrorA || ErrorB`).
        merge_error_sets,

        /// Return the `Precedence` tier used to group this operator's operands.
        pub fn precedence(operator: BinaryOperator) Precedence {
            return operator.metadata()[1];
        }

        fn tokenTag(operator: BinaryOperator) Token.Tag {
            return operator.metadata()[0];
        }

        fn nodeTag(operator: BinaryOperator) Ast.Node.Tag {
            return switch (operator) {
                inline else => |tag| @field(Ast.Node.Tag, @tagName(tag)),
            };
        }

        fn metadata(operator: BinaryOperator) struct { Token.Tag, Precedence } {
            return switch (operator) {
                .bool_or => .{ .keyword_or, .bool_or },
                .bool_and => .{ .keyword_and, .bool_and },
                .equal_equal => .{ .equal_equal, .comparison },
                .bang_equal => .{ .bang_equal, .comparison },
                .less_than => .{ .angle_bracket_left, .comparison },
                .less_or_equal => .{ .angle_bracket_left_equal, .comparison },
                .greater_than => .{ .angle_bracket_right, .comparison },
                .greater_or_equal => .{ .angle_bracket_right_equal, .comparison },
                .bit_and => .{ .ampersand, .bitwise },
                .bit_xor => .{ .caret, .bitwise },
                .bit_or => .{ .pipe, .bitwise },
                .shl => .{ .angle_bracket_angle_bracket_left, .shift },
                .shl_sat => .{ .angle_bracket_angle_bracket_left_pipe, .shift },
                .shr => .{ .angle_bracket_angle_bracket_right, .shift },
                .add => .{ .plus, .addition },
                .sub => .{ .minus, .addition },
                .add_wrap => .{ .plus_percent, .addition },
                .sub_wrap => .{ .minus_percent, .addition },
                .add_sat => .{ .plus_pipe, .addition },
                .sub_sat => .{ .minus_pipe, .addition },
                .array_cat => .{ .plus_plus, .addition },
                .mul => .{ .asterisk, .multiplication },
                .div => .{ .slash, .multiplication },
                .mod => .{ .percent, .multiplication },
                .mul_wrap => .{ .asterisk_percent, .multiplication },
                .mul_sat => .{ .asterisk_pipe, .multiplication },
                .merge_error_sets => .{ .pipe_pipe, .multiplication },
            };
        }
    };

    /// Zig value prefix unary operator applied to one expression in `Expression.unary`.
    ///
    /// Variant names match `std.zig.Ast.Node.Tag` one-to-one for the five
    /// supported value prefix unary operators; use `.@"try"` for `try`.
    pub const UnaryOperator = enum {
        /// Arithmetic negation (`-operand`).
        negation,
        /// Wrapping arithmetic negation (`-%operand`).
        negation_wrap,
        /// Boolean negation (`!operand`).
        bool_not,
        /// Bitwise NOT (`~operand`).
        bit_not,
        /// Address-of (`&operand`); the operand must be addressable in generated Zig.
        address_of,

        fn tokenTag(operator: UnaryOperator) Token.Tag {
            return switch (operator) {
                .negation => .minus,
                .negation_wrap => .minus_percent,
                .bool_not => .bang,
                .bit_not => .tilde,
                .address_of => .ampersand,
            };
        }

        fn nodeTag(operator: UnaryOperator) Ast.Node.Tag {
            return switch (operator) {
                inline else => |tag| @field(Ast.Node.Tag, @tagName(tag)),
            };
        }
    };

    /// A borrowed `.name = value` assignment inside a struct/union initializer.
    ///
    /// Unlike a container field, this has no type or default value: `value` is
    /// required. The description `.{ .name = "kind", .value = .{ .enum_literal = "string" } }`
    /// emits `.kind = .string`.
    ///
    /// The enclosing initializer supplies separators and owns no description data.
    pub const InitializerField = struct {
        /// Complete identifier spelling without a leading period; not escaped.
        name: []const u8,
        /// Expression assigned to this field; all nested descriptions are borrowed.
        value: Expression,
    };

    /// Borrow a descriptor implementing `emitType(allocator, context) !Ast.Node.Index`.
    ///
    /// ### Descriptor contract
    ///
    /// - Accepts a single-item pointer, including pointers returned by generator `init`.
    /// - Enum, union, struct, and function descriptions work without special cases.
    /// - The descriptor's method must accept a const receiver and emit a complete
    ///   type expression, without a declaration prefix, semicolon, or root registration.
    ///
    /// ### Ownership and errors
    ///
    /// No allocation, copying, validation, or emission happens here. Keep the
    /// descriptor and its borrowed children alive until `emit` returns; the graph
    /// must be acyclic. Later edits through a mutable alias are observed at emission.
    /// Each occurrence emits fresh syntax; use an identifier to refer to one named type.
    /// A function pointer restores the descriptor's checked pointer type and calls
    /// `emitType`. Its validation/allocation errors propagate without translation.
    ///
    /// ### Example
    ///
    /// With the type's context setup and `Declaration` import:
    ///
    /// ```zig
    /// const EnumDeclaration = @import("zast").EnumDeclaration;
    /// const tags: EnumDeclaration = .{ .backing_type = "u8", .fields = &.{
    ///     .{ .name = "none", .value = .{ .integer_literal = "0" } },
    ///     .{ .name = "text", .value = .{ .integer_literal = "1" } },
    /// } };
    /// const standard_library: Expression = .{ .builtin_call = .{
    ///     .name = "@import",
    ///     .arguments = &.{.{ .string_literal = "\"std\"" }},
    /// } };
    /// const array_function: Expression = .{ .field_access = .{
    ///     .base = &standard_library, .name = "EnumArray",
    /// } };
    /// const counts: Expression = .{ .call = .{
    ///     .callee = &array_function,
    ///     .arguments = &.{ Expression.fromType(&tags), .{ .identifier = "u32" } },
    /// } };
    /// try (Declaration{ .value = counts }).emit(allocator, &context, "Counts", .public);
    /// ```
    ///
    /// ### Expected output
    ///
    /// ```zig
    /// pub const Counts = @import("std").EnumArray(enum(u8) {
    ///     none = 0,
    ///     text = 1,
    /// }, u32);
    /// ```
    pub fn fromType(description: anytype) Expression {
        const pointer_info = @typeInfo(@TypeOf(description));
        if (pointer_info != .pointer or pointer_info.pointer.size != .one)
            @compileError("fromType expects a single-item pointer to a type descriptor");
        const Descriptor = pointer_info.pointer.child;
        const borrowed: *const Descriptor = description;
        const Adapter = struct {
            fn emitType(erased: *const anyopaque, allocator: std.mem.Allocator, context: *AstContext) anyerror!std.zig.Ast.Node.Index {
                const typed: *const Descriptor = @ptrCast(@alignCast(erased));
                return typed.emitType(allocator, context);
            }
        };
        return .{ .type_description = .{ .descriptor = borrowed, .emit_type = Adapter.emitType } };
    }

    /// Binding strength of the supported expression forms, weakest to strongest.
    /// Used internally for grouping; ordinary callers can just use `emit`.
    pub const Precedence = enum(u8) {
        /// Greedy value-producing control flow (`if (cond) then else other`).
        control_flow,
        /// Logical OR, `left or right`.
        bool_or,
        /// Logical AND, `left and right`.
        bool_and,
        /// Non-chainable comparisons: `==`, `!=`, `<`, `<=`, `>`, and `>=`.
        comparison,
        /// Bitwise operators `&`, `^`, and `|`; mixed left chains are grouped.
        bitwise,
        /// Bit shifts: `<<`, `<<|`, and `>>` (including legacy `.shift_left`).
        shift,
        /// Additive operators `+`, `-`, `+%`, `-%`, `+|`, `-|`, and `++`.
        addition,
        /// Multiplicative operators `*`, `/`, `%`, `*%`, `*|`, and error-set `||`.
        multiplication,
        /// Typed `T{ ... }`; group in prefix/type and suffix operands so its
        /// braces cannot attach to a different type or escape a suffix chain.
        initializer,
        /// Value prefix operators: `-`, `-%`, `!`, `~`, `&`, and `try`.
        prefix,
        /// Type constructors and explicit error unions (`?T`, `*T`, `[]T`, `[N]T`,
        /// `E!T`). Borrowed type emitters use this conservatively: e.g. a function
        /// type's return type must not consume a following member access or call.
        type_prefix,
        /// Calls, member access, indexing, slicing, dereference, and optional
        /// unwrap, such as `read()[0].value.*.?`.
        suffix,
        /// Literals, identifiers, inferred initializers, builtins, and grouped expressions.
        primary,

        /// Weakest expression precedence, used as the top-level and grouped floor.
        pub const lowest: Precedence = .control_flow;
    };

    /// Return the binding strength used when placing this expression in a parent.
    /// This is grouping metadata, not a check of the expression's Zig type or validity.
    pub fn precedence(expression: Expression) Precedence {
        return switch (expression) {
            .@"if", .@"comptime", .@"return", .@"break", .@"continue" => .control_flow,
            .binary => |operation| operation.operator.precedence(),
            .@"orelse", .@"catch" => .bitwise,
            .shift_left => .shift,
            .unary, .negate, .address_of, .@"try" => .prefix,
            .optional_type,
            .array_type,
            .pointer_type,
            .slice_type,
            .error_union_type,
            .type_description,
            => .type_prefix,
            .field_access, .array_access, .slice, .deref, .unwrap_optional, .call => .suffix,
            .block => |body| if (body.label != null) .primary else .initializer,
            inline .struct_init,
            .array_init,
            => |initializer| if (initializer.type_expression != null) .initializer else .primary,
            .integer_literal,
            .string_literal,
            .char_literal,
            .identifier,
            .enum_literal,
            .error_set_type,
            .builtin_call,
            .grouped,
            .@"switch",
            => .primary,
        };
    }

    /// Append tokens and nodes, returning this expression's node index.
    ///
    /// Adds grouping when needed but no `;`, field comma, or named declaration.
    /// The enclosing construct must attach the returned node in the same context.
    /// Pass the context's buffer allocator; descriptions can expire afterward.
    ///
    /// ### Errors
    ///
    /// Propagates allocation errors and borrowed type emitters' validation errors.
    /// No partial-output rollback; discard the context after an emission failure.
    pub fn emit(
        expression: Expression,
        allocator: std.mem.Allocator,
        context: *AstContext,
    ) anyerror!std.zig.Ast.Node.Index {
        return emitAtPrecedence(expression, allocator, context, Precedence.lowest);
    }

    /// Emit this expression in a Zig `TypeExpr` grammar slot, returning its node index.
    ///
    /// Enforces `.type_prefix` precedence so lower-precedence expressions (such as
    /// binary `First || Second`, unary `!T`, or `try getType()`) are grouped in
    /// parentheses, matching Zig's grammar for variable annotations, container
    /// fields, function parameters, and function return types.
    ///
    /// Adds grouping when needed but no `:`, `,`, or `;`. The enclosing construct
    /// must attach the returned node in the same context. Pass the context's buffer
    /// allocator; descriptions remain borrowed only until this call returns.
    ///
    /// ### Errors
    ///
    /// Propagates allocation errors and borrowed type emitters' validation errors.
    /// No partial-output rollback; discard the context after an emission failure.
    pub fn emitTypeExpression(
        expression: Expression,
        allocator: std.mem.Allocator,
        context: *AstContext,
    ) anyerror!std.zig.Ast.Node.Index {
        return emitAtPrecedence(expression, allocator, context, .type_prefix);
    }

    /// Emit a present optional expression between fixed prefix and suffix tokens.
    ///
    /// Accepts `?Expression` or an optional pointer to one; typed `null` emits no
    /// syntax. Pass an explicitly typed optional, rather than untyped `null`.
    /// Prefix and suffix tags must have fixed lexemes, such as `.colon` or `.r_paren`.
    /// Uses ordinary expression precedence. Errors retain partial output.
    /// Borrows the description until emission ends; context owns the result.
    ///
    /// ### Example
    ///
    /// With the type's allocator and context setup, an annotation can be emitted
    /// after its name token (the caller still attaches the returned node):
    ///
    /// ```zig
    /// const annotation: ?Expression = .{ .identifier = "u32" };
    /// const type_node = try Expression.emitOptional(
    ///     annotation, allocator, &context, &.{.colon}, &.{},
    /// );
    /// // type_node contains the identifier node; no declaration is created.
    /// ```
    ///
    /// ### Expected output
    ///
    /// Appended source bytes: `": u32 "`. A `null` annotation returns
    /// `.none` and leaves source, tokens, and nodes unchanged.
    pub fn emitOptional(
        expression: anytype,
        allocator: std.mem.Allocator,
        context: *AstContext,
        comptime prefix: []const std.zig.Token.Tag,
        comptime suffix: []const std.zig.Token.Tag,
    ) anyerror!std.zig.Ast.Node.OptionalIndex {
        const value = expression orelse return .none;
        inline for (prefix) |tag| _ = try context.token(allocator, tag, null);
        const value_node = try value.emit(allocator, context);
        inline for (suffix) |tag| _ = try context.token(allocator, tag, null);
        return value_node.toOptional();
    }

    /// Select a fixed struct_init/array_init layout and its optional comma variant.
    fn initializerTag(comptime kind: std.meta.Tag(Expression), comptime suffix: []const u8, trailing: bool) std.zig.Ast.Node.Tag {
        const tag_name = @tagName(kind) ++ suffix;
        return if (trailing) @field(std.zig.Ast.Node.Tag, tag_name ++ "_comma") else @field(std.zig.Ast.Node.Tag, tag_name);
    }

    /// Report whether `expression` ends in an unparenthesized greedy control-flow
    /// form (`if`, `comptime`, `return`, `break`, `continue`) that would consume
    /// a following binary operator if not grouped on the left.
    fn endsWithControlFlow(expression: Expression) bool {
        return switch (expression) {
            .@"if", .@"comptime", .@"return", .@"break", .@"continue" => true,
            inline .@"orelse", .@"catch" => |operands| operands.right.precedence() == .control_flow,
            .binary => |operands| @backingInt(operands.operator.precedence()) <
                @backingInt(Precedence.bitwise) and
                @backingInt(operands.right.precedence()) >
                    @backingInt(operands.operator.precedence()) and
                operands.right.endsWithControlFlow(),
            else => false,
        };
    }

    /// Return the underlying binary operator for `.binary` and legacy `.shift_left`.
    fn binaryOperator(expression: Expression) ?BinaryOperator {
        return switch (expression) {
            .binary => |operation| operation.operator,
            .shift_left => .shl,
            else => null,
        };
    }

    /// Report whether the left operand of a binary/unwrap operator needs grouping.
    fn binaryLeftNeedsParens(parent: Expression, left: Expression) bool {
        const parent_tier = parent.precedence();
        const left_tier = left.precedence();
        const same_bitwise_op = if (parent.binaryOperator()) |bin_op|
            left.binaryOperator() == bin_op
        else
            @as(std.meta.Tag(Expression), left) == @as(std.meta.Tag(Expression), parent);
        const group_same_left = parent_tier == .comparison or
            (parent_tier == .bitwise and !same_bitwise_op);
        return @backingInt(left_tier) < @backingInt(parent_tier) or
            (left_tier == parent_tier and group_same_left) or
            left.endsWithControlFlow();
    }

    /// Emit an expression, wrapping in parentheses when explicit or required by parent.
    fn emitWithGrouping(
        expression: Expression,
        allocator: std.mem.Allocator,
        context: *AstContext,
        needs_parens: bool,
    ) anyerror!Ast.Node.Index {
        if (expression == .grouped or needs_parens) {
            const operand = if (expression == .grouped) expression.grouped.* else expression;
            const opening_token = try context.token(allocator, .l_paren, null);
            const operand_node = try operand.emit(allocator, context);
            const closing_token = try context.token(allocator, .r_paren, null);
            return context.addNode(allocator, .grouped_expression, opening_token, .{
                .node_and_token = .{ operand_node, closing_token },
            });
        }

        switch (expression) {
            .type_description => |description| return description.emit_type(description.descriptor, allocator, context),
            inline .identifier, .enum_literal, .integer_literal, .string_literal, .char_literal => |spelling, kind| {
                const syntax_name = switch (kind) {
                    .integer_literal => "number_literal",
                    .enum_literal => "identifier",
                    else => @tagName(kind),
                };
                const token_tag = @field(std.zig.Token.Tag, syntax_name);
                const node_tag = if (kind == .enum_literal) .enum_literal else @field(std.zig.Ast.Node.Tag, syntax_name);
                if (kind == .enum_literal) _ = try context.token(allocator, .period, null);
                const main_token = try context.token(allocator, token_tag, spelling);
                return context.addNode(allocator, node_tag, main_token, undefined);
            },
            inline .unary,
            .negate,
            .address_of,
            .@"try",
            .optional_type,
            .@"comptime",
            => |payload, kind| {
                const token_tag: Token.Tag, const node_tag: Ast.Node.Tag = switch (kind) {
                    .unary => .{ payload.operator.tokenTag(), payload.operator.nodeTag() },
                    .negate => .{
                        UnaryOperator.negation.tokenTag(),
                        UnaryOperator.negation.nodeTag(),
                    },
                    .address_of => .{
                        UnaryOperator.address_of.tokenTag(),
                        UnaryOperator.address_of.nodeTag(),
                    },
                    .@"try" => .{ .keyword_try, .@"try" },
                    .optional_type => .{ .question_mark, .optional_type },
                    .@"comptime" => .{ .keyword_comptime, .@"comptime" },
                    else => unreachable,
                };
                const operand = if (kind == .unary) payload.operand.* else payload.*;
                const floor: Precedence = switch (kind) {
                    .optional_type => .type_prefix,
                    .@"comptime" => Precedence.lowest,
                    else => .prefix,
                };
                const operator_token = try context.token(allocator, token_tag, null);
                const operand_node = try emitAtPrecedence(operand, allocator, context, floor);
                return context.addNode(allocator, node_tag, operator_token, .{
                    .node = operand_node,
                });
            },
            .array_type => |array| {
                const opening_token = try context.token(allocator, .l_bracket, null);
                const length_node = try array.length.emit(allocator, context);
                const sentinel_node = try emitOptional(array.sentinel, allocator, context, &.{.colon}, &.{});
                _ = try context.token(allocator, .r_bracket, null);
                const child_node = try array.child_type.emitTypeExpression(allocator, context);
                if (sentinel_node.unwrap()) |sentinel| {
                    // ArrayTypeSentinel stores the sentinel and element type, in order.
                    const extra_index = try context.addExtra(allocator, &.{ @backingInt(sentinel), @backingInt(child_node) });
                    return context.addNode(allocator, .array_type_sentinel, opening_token, .{
                        .node_and_extra = .{ length_node, extra_index },
                    });
                }
                return context.addNode(allocator, .array_type, opening_token, .{
                    .node_and_node = .{ length_node, child_node },
                });
            },
            inline .pointer_type, .slice_type => |type_description, kind| {
                const is_single = if (kind == .pointer_type) type_description.kind == .single else false;
                const type_token = try context.token(allocator, if (is_single) .asterisk else .l_bracket, null);
                const sentinel_expression = if (kind == .slice_type) type_description.sentinel else switch (type_description.kind) {
                    .many => |sentinel| sentinel,
                    .single, .c => null,
                };
                var sentinel_node: std.zig.Ast.Node.OptionalIndex = .none;
                if (!is_single) {
                    if (kind == .pointer_type) {
                        _ = try context.token(allocator, .asterisk, null);
                        if (type_description.kind == .c) _ = try context.token(allocator, .identifier, "c");
                    }
                    sentinel_node = try emitOptional(sentinel_expression, allocator, context, &.{.colon}, &.{});
                    _ = try context.token(allocator, .r_bracket, null);
                }
                if (type_description.is_allowzero) _ = try context.token(allocator, .keyword_allowzero, null);
                const alignment_node = try emitOptional(type_description.alignment, allocator, context, &.{ .keyword_align, .l_paren }, &.{.r_paren});
                if (type_description.is_const) _ = try context.token(allocator, .keyword_const, null);
                if (type_description.is_volatile) _ = try context.token(allocator, .keyword_volatile, null);
                const child_node = try type_description.child_type.emitTypeExpression(
                    allocator,
                    context,
                );
                if (sentinel_node != .none and alignment_node != .none) {
                    // PtrType needs three slots: sentinel, alignment, and absent address space.
                    const extra_index = try context.addExtra(allocator, &.{
                        @backingInt(sentinel_node), @backingInt(alignment_node), @backingInt(std.zig.Ast.Node.OptionalIndex.none),
                    });
                    return context.addNode(allocator, .ptr_type, type_token, .{
                        .extra_and_node = .{ extra_index, child_node },
                    });
                }
                // The simple layouts store either alignment or sentinel inline.
                return context.addNode(allocator, if (sentinel_node == .none) .ptr_type_aligned else .ptr_type_sentinel, type_token, .{
                    .opt_node_and_node = .{ if (sentinel_node == .none) alignment_node else sentinel_node, child_node },
                });
            },
            .error_set_type => |names| {
                const error_token = try context.token(allocator, .keyword_error, null);
                const opening_token = try context.token(allocator, .l_brace, null);
                for (names, 0..) |name, name_index| {
                    if (name_index != 0) _ = try context.token(allocator, .comma, null);
                    _ = try context.token(allocator, .identifier, name);
                }
                const closing_token = try context.token(allocator, .r_brace, null);
                return context.addNode(allocator, .error_set_decl, error_token, .{
                    .token_and_token = .{ opening_token, closing_token },
                });
            },
            .error_union_type => |error_union| {
                const error_set = try emitAtPrecedence(
                    error_union.error_set.*,
                    allocator,
                    context,
                    .suffix,
                );
                const operator_token = try context.token(allocator, .bang, null);
                const payload = try error_union.payload_type.emitTypeExpression(allocator, context);
                return context.addNode(allocator, .error_union, operator_token, .{
                    .node_and_node = .{ error_set, payload },
                });
            },
            inline .binary, .shift_left, .@"orelse", .@"catch" => |operands, kind| {
                const is_unwrap = kind == .@"orelse" or kind == .@"catch";
                const parent_tier = expression.precedence();
                const token_tag: Token.Tag, const node_tag: Ast.Node.Tag = switch (kind) {
                    .@"orelse" => .{ .keyword_orelse, .@"orelse" },
                    .@"catch" => .{ .keyword_catch, .@"catch" },
                    else => bin_blk: {
                        const bin_op = expression.binaryOperator().?;
                        break :bin_blk .{ bin_op.tokenTag(), bin_op.nodeTag() };
                    },
                };
                const left_node = try emitWithGrouping(
                    operands.left.*,
                    allocator,
                    context,
                    expression.binaryLeftNeedsParens(operands.left.*),
                );
                const operator_token = try context.token(allocator, token_tag, null);
                if (kind == .@"catch") {
                    if (operands.capture) |capture| {
                        _ = try context.token(allocator, .pipe, null);
                        _ = try context.token(allocator, .identifier, capture);
                        _ = try context.token(allocator, .pipe, null);
                    }
                }
                const right_tier = operands.right.precedence();
                const right_needs_parens = !(is_unwrap and right_tier == .control_flow) and
                    @backingInt(right_tier) <= @backingInt(parent_tier);
                const right_node = try emitWithGrouping(
                    operands.right.*,
                    allocator,
                    context,
                    right_needs_parens,
                );
                return context.addNode(allocator, node_tag, operator_token, .{
                    .node_and_node = .{ left_node, right_node },
                });
            },
            inline .field_access, .unwrap_optional => |payload, kind| {
                const base = if (kind == .field_access) payload.base.* else payload.*;
                const base_node = try emitAtPrecedence(base, allocator, context, .suffix);
                const period_token = try context.token(allocator, .period, null);
                const trailing = try context.token(
                    allocator,
                    if (kind == .field_access) .identifier else .question_mark,
                    if (kind == .field_access) payload.name else null,
                );
                const tag = @field(Ast.Node.Tag, @tagName(kind));
                return context.addNode(allocator, tag, period_token, .{
                    .node_and_token = .{ base_node, trailing },
                });
            },
            inline .array_access, .slice => |access, kind| {
                const base_node = try emitAtPrecedence(access.base.*, allocator, context, .suffix);
                const opening_token = try context.token(allocator, .l_bracket, null);
                const first = if (kind == .array_access) access.index else access.start;
                const first_node = try first.emit(allocator, context);
                if (kind == .array_access) {
                    _ = try context.token(allocator, .r_bracket, null);
                    return context.addNode(allocator, .array_access, opening_token, .{
                        .node_and_node = .{ base_node, first_node },
                    });
                }
                _ = try context.token(allocator, .ellipsis2, null);
                const end_node: Ast.Node.OptionalIndex = if (access.end) |end|
                    (try emitRangeBound(end.*, allocator, context)).toOptional()
                else
                    .none;
                const sent_node = try emitOptional(
                    access.sentinel,
                    allocator,
                    context,
                    &.{.colon},
                    &.{},
                );
                _ = try context.token(allocator, .r_bracket, null);
                // Slice stores (start, end); SliceSentinel stores (start, opt_end, sentinel).
                const extra_words: []const u32 = if (sent_node.unwrap()) |sentinel|
                    &.{ @backingInt(first_node), @backingInt(end_node), @backingInt(sentinel) }
                else if (end_node.unwrap()) |end|
                    &.{ @backingInt(first_node), @backingInt(end) }
                else
                    return context.addNode(allocator, .slice_open, opening_token, .{
                        .node_and_node = .{ base_node, first_node },
                    });
                const extra_index = try context.addExtra(allocator, extra_words);
                const tag: Ast.Node.Tag = if (sent_node != .none) .slice_sentinel else .slice;
                return context.addNode(allocator, tag, opening_token, .{
                    .node_and_extra = .{ base_node, extra_index },
                });
            },
            .deref => |operand| {
                const base_node = try emitAtPrecedence(operand.*, allocator, context, .suffix);
                const deref_token = try context.token(allocator, .period_asterisk, null);
                return context.addNode(allocator, .deref, deref_token, .{ .node = base_node });
            },
            inline .struct_init, .array_init => |initializer, kind| {
                const type_node: ?std.zig.Ast.Node.Index = if (initializer.type_expression) |type_expression|
                    try type_expression.emitTypeExpression(allocator, context)
                else
                    null;
                if (type_node == null) _ = try context.token(allocator, .period, null);
                const opening_token = try context.token(allocator, .l_brace, null);
                const entries = if (kind == .struct_init) initializer.fields else initializer.elements;
                // Reserve before recursion; children may append or reallocate extra_data.
                var children = try ChildNodes.init(allocator, context, entries.len, if (type_node != null) 1 else 2);
                for (entries, 0..) |entry, entry_index| {
                    if (entry_index != 0) _ = try context.token(allocator, .comma, null);
                    if (kind == .struct_init) {
                        _ = try context.token(allocator, .period, null);
                        _ = try context.token(allocator, .identifier, entry.name);
                        _ = try context.token(allocator, .equal, null);
                    }
                    const value = if (kind == .struct_init) entry.value else entry;
                    children.appendAssumeCapacity(context, try value.emit(allocator, context));
                }
                const trailing = initializer.trailing_comma and entries.len != 0;
                if (trailing) _ = try context.token(allocator, .comma, null);
                _ = try context.token(allocator, .r_brace, null);
                const node_tag: std.zig.Ast.Node.Tag = if (entries.len == 0)
                    (if (type_node != null) .struct_init_one else .struct_init_dot_two)
                else if (type_node != null)
                    (if (children.uses_extra) initializerTag(kind, "", trailing) else initializerTag(kind, "_one", trailing))
                else if (children.uses_extra)
                    initializerTag(kind, "_dot", trailing)
                else
                    initializerTag(kind, "_dot_two", trailing);
                if (!children.uses_extra) {
                    const node_data: std.zig.Ast.Node.Data = if (type_node) |explicit_type|
                        (if (kind == .array_init and entries.len != 0)
                            .{ .node_and_node = .{
                                explicit_type,
                                children.inline_nodes[0].unwrap().?,
                            } }
                        else
                            .{ .node_and_opt_node = .{ explicit_type, children.inline_nodes[0] } })
                    else
                        .{ .opt_node_and_opt_node = .{
                            children.inline_nodes[0],
                            children.inline_nodes[1],
                        } };
                    return context.addNode(allocator, node_tag, opening_token, node_data);
                }
                if (type_node) |explicit_type| {
                    const range_index = try children.appendRange(allocator, context);
                    return context.addNode(allocator, node_tag, opening_token, .{
                        .node_and_extra = .{ explicit_type, range_index },
                    });
                }
                return context.addNode(allocator, node_tag, opening_token, .{
                    .extra_range = children.range,
                });
            },
            inline .call, .builtin_call => |invocation, kind| {
                const is_builtin = kind == .builtin_call;
                const callee_node: ?std.zig.Ast.Node.Index = if (is_builtin) null else try emitAtPrecedence(invocation.callee.*, allocator, context, .suffix);
                const builtin_token: ?std.zig.Ast.TokenIndex = if (is_builtin) try context.token(allocator, .builtin, invocation.name) else null;
                const opening_token = try context.token(allocator, .l_paren, null);
                const main_token = builtin_token orelse opening_token;
                // Reserve first: nested arguments may append extra data or reallocate.
                var children = try ChildNodes.init(allocator, context, invocation.arguments.len, if (is_builtin) 2 else 1);
                for (invocation.arguments, 0..) |argument, argument_index| {
                    if (argument_index != 0) _ = try context.token(allocator, .comma, null);
                    children.appendAssumeCapacity(context, try argument.emit(allocator, context));
                }
                _ = try context.token(allocator, .r_paren, null);
                if (!children.uses_extra) return context.addNode(
                    allocator,
                    if (is_builtin) .builtin_call_two else .call_one,
                    main_token,
                    if (is_builtin)
                        .{ .opt_node_and_opt_node = .{
                            children.inline_nodes[0],
                            children.inline_nodes[1],
                        } }
                    else
                        .{ .node_and_opt_node = .{ callee_node.?, children.inline_nodes[0] } },
                );
                if (is_builtin) return context.addNode(allocator, .builtin_call, main_token, .{
                    .extra_range = children.range,
                });
                // Ordinary calls need a SubRange because the callee occupies one slot.
                const range_index = try children.appendRange(allocator, context);
                return context.addNode(allocator, .call, main_token, .{
                    .node_and_extra = .{ callee_node.?, range_index },
                });
            },
            inline .@"if", .@"switch", .block => |node_ptr| {
                return node_ptr.emit(allocator, context);
            },
            .@"return" => |opt_val| return emitJump(
                allocator,
                context,
                .@"return",
                null,
                if (opt_val) |val| val.* else null,
            ),
            inline .@"break", .@"continue" => |jmp, kind| return emitJump(
                allocator,
                context,
                if (kind == .@"break") .@"break" else .@"continue",
                jmp.label,
                jmp.value,
            ),
            .grouped => unreachable, // Handled before the switch.
        }
    }
};
