//! Borrowed function description with separate type, member, and root emission.
//!
//! ## Ownership
//!
//! Descriptions borrow their strings, parameter slices, return type, and body
//! until emission finishes; no per-function `deinit` is needed. Parameter names,
//! expression spellings, statements, and recursive children must remain valid,
//! and borrowed parameter descriptors must remain unchanged during emission.
//! `ParameterCountMismatch` is reported during emission if the number of emitted
//! typed parameters differs from the reserved count; partial output may remain.
//! Value literals such as `const function: FunctionDeclaration = .{};` need no
//! descriptor allocation; arena-backed descriptors can be created with
//! `arena.create(FunctionDeclaration)` or `Builder`. The allocator passed to
//! emitters owns the AST buffers and may differ from any descriptor arena.
//!
//! ## Usage
//!
//! - `AstContext.emitChecked` / `AstContext.emitRoot(.decl, ...)` register a
//!   complete named function (or `extern` prototype) at the file root.
//! - `AstContext.emitChild(.member, ...)` returns a named function node for a
//!   container to attach as a member.
//! - `AstContext.emitChild(.type_expr, ...)` (or `emitType`) returns an anonymous
//!   function type prototype, omitting the body.
//!
//! All three build source tokens and AST nodes directly; they do not parse, render,
//! or compile.
//!
//! This descriptor emits ordinary functions, `///` doc comments (`doc_comment`),
//! `inline`/`noinline`/`export`/`extern` modifiers (`Modifier`), `comptime`,
//! `noalias`, and `anytype` parameters, trailing variadic (`...`) parameters
//! (`is_var_args`), `align(...)`/`addrspace(...)`/`linksection(...)`/
//! `callconv(...)` clauses, inferred error-set return types (`!T`), and bare
//! function types. On bare function types (`emitType` / `emit(out, null)`),
//! `doc_comment`, `modifier`, `alignment`, `@"addrspace"`, `@"linksection"`, and
//! `inferred_error_set` are rejected with `error.InvalidFunctionModifier`.
//! Parameter name requirements (`MissingParameterName`) are validated at emission
//! time (and during enclosing `Container` validation) because mutable descriptors
//! or borrowed parameter slices may change between construction and emission.
//!
//! ## Example
//!
//! Examples assume imports of `std`, `AstContext`, `Expression`, `Block`, and
//! `FunctionDeclaration`, an `allocator`, and a context initialized with
//! `AstContext.init(allocator)`.
//! Import generator types through `@import("zast")`, for example
//! `const FunctionDeclaration = @import("zast").FunctionDeclaration;`.
//! Import `Expression` as `@import("zast").Expression`; `Block` is
//! `@import("zast").Block` and exposes the `Statement` union as `Block.Statement`.
//! Emission examples are alternatives in fresh contexts; references to
//! `function_decl` reuse the descriptor setup below, before its first emission.
//! `AstContext` shows the complete initialization, rendering, and cleanup.
//!
//! ```zig
//! const value_ident: Expression = .{ .identifier = "value" };
//! const parameters = [_]FunctionDeclaration.Parameter{
//!     .{ .name = "value", .type_spec = .{ .explicit = .{ .identifier = "u32" } } },
//! };
//! const statements = [_]Block.Statement{
//!     .{ .expression = .{ .@"return" = &value_ident } },
//! };
//! const function_decl: FunctionDeclaration = .{
//!     .parameters = &parameters,
//!     .return_type = .{ .identifier = "u32" },
//!     .body = .{ .statements = &statements },
//! };
//! try context.emitChecked(allocator, function_decl, "identity", .public);
//! ```
//!
//! ## Expected output
//!
//! ```zig
//! pub fn identity(value: u32) u32 {
//!     return value;
//! }
//! ```
//!
//! ## Function pointers
//!
//! `emitType` describes a bare function type. Wrap it in a const pointer type
//! for a callback stored in a runtime value. In a fresh context:
//!
//! ```zig
//! const Declaration = @import("zast").Declaration;
//! const signature: FunctionDeclaration = .{
//!     .parameters = &.{.{ .type_spec = .{ .explicit = .{ .identifier = "u32" } } }},
//!     .return_type = .{ .identifier = "u32" },
//! };
//! const function_type: Expression = .{ .function_type = &signature };
//! const callback_ptr: Expression.PointerType = .{
//!     .child_type = &function_type,
//!     .is_const = true,
//! };
//! const callback: Expression = .{ .pointer_type = &callback_ptr };
//! try context.emitChecked(allocator, Declaration{ .value = callback }, "Callback", .public);
//! ```
//!
//! ### Expected output
//!
//! ```zig
//! pub const Callback = *const fn (u32) u32;
//! ```
//!
//! ## Type factories
//!
//! Type factories return borrowed container descriptions through `Expression.container`
//! (or `Expression.fromType`). In a fresh context with the imports and allocator above:
//!
//! ```zig
//! const Container = @import("zast").Container;
//! const capacity: Expression = .{ .identifier = "capacity" };
//! const byte_type: Expression = .{ .identifier = "u8" };
//! const storage_type: Container = .{ .kind = .{ .@"struct" = .{} }, .members = &.{.{ .field = .{
//!     .name = "buffer",
//!     .type_expression = .{ .array_type = .{ .length = &capacity, .child_type = &byte_type } },
//!     .value = .{ .identifier = "undefined" },
//! } }} };
//! const storage_expr: Expression = .{ .container = &storage_type };
//! const storage: FunctionDeclaration = .{
//!     .parameters = &.{.{
//!         .name = "capacity",
//!         .qualifier = .@"comptime",
//!         .type_spec = .{ .explicit = .{ .identifier = "usize" } },
//!     }},
//!     .return_type = .{ .identifier = "type" },
//!     .body = .{ .statements = &.{.{ .expression = .{ .@"return" = &storage_expr } }} },
//! };
//! try context.emitChecked(allocator, storage, "Storage", .public);
//! ```
//!
//! ## Expected type factory output
//!
//! ```zig
//! pub fn Storage(comptime capacity: usize) type {
//!     return struct {
//!         buffer: [capacity]u8 = undefined,
//!     };
//! }
//! ```
//!
//! The generated `Storage(64)` is a type with a 64-byte buffer. The generator
//! only writes this definition; Zig evaluates the factory when output is compiled.
//!
//! ## Error propagation and mutation
//!
//! Error propagation and mutation compose through `Expression` and `Block.Statement`.
//! In a fresh context with the same imports and allocator:
//!
//! ```zig
//! const value_type: Expression = .{ .identifier = "Value" };
//! const error_type: Expression = .{ .identifier = "anyerror" };
//! const decode_function: Expression = .{ .identifier = "decode" };
//! const result_ident: Expression = .{ .identifier = "result" };
//! const undef_ident: Expression = .{ .identifier = "undefined" };
//! const decode_call: Expression = .{ .call = .{
//!     .callee = &decode_function, .arguments = &.{value_type},
//! } };
//! const reader: FunctionDeclaration = .{
//!     .parameters = &.{.{
//!         .name = "Value",
//!         .qualifier = .@"comptime",
//!         .type_spec = .{ .explicit = .{ .identifier = "type" } },
//!     }},
//!     .return_type = .{ .error_union_type = .{
//!         .error_set = &error_type, .payload_type = &value_type,
//!     } },
//!     .body = .{ .statements = &.{
//!         .{ .declaration = .{
//!             .name = "result",
//!             .kind = .variable,
//!             .type_expression = &value_type,
//!             .value = &undef_ident,
//!         } },
//!         .{ .assignment = .{
//!             .target = result_ident,
//!             .value = .{ .unary = .{ .operator = .@"try", .operand = &decode_call } },
//!         } },
//!         .{ .expression = .{ .@"return" = &result_ident } },
//!     } },
//! };
//! try context.emitChecked(allocator, reader, "read", .public);
//! ```
//!
//! ## Expected error propagation output
//!
//! Provide `decode(comptime Value: type) anyerror!Value` in the generated file;
//! the generator does not call it.
//!
//! ```zig
//! pub fn read(comptime Value: type) anyerror!Value {
//!     var result: Value = undefined;
//!     result = try decode(Value);
//!     return result;
//! }
//! ```
//!
//! On failure, `try` returns the operand's error from the generated function.
//! Emission failures still propagate from `emit`. See `examples/rich_functions.zig`
//! for a standalone generic function combining a local variable, assignment, and `try`.
//!
//! ## Generic `anytype` parameters
//!
//! Set `.type_spec = .@"anytype"` to emit `anytype` parameters, optionally
//! combined with `.qualifier = .@"comptime"` or `.@"noalias"`. In a fresh context:
//!
//! ```zig
//! const value_ident: Expression = .{ .identifier = "value" };
//! const generic_fn: FunctionDeclaration = .{
//!     .parameters = &.{
//!         .{
//!             .name = "T",
//!             .qualifier = .@"comptime",
//!             .type_spec = .{ .explicit = .{ .identifier = "type" } },
//!         },
//!         .{ .name = "value", .type_spec = .@"anytype" },
//!     },
//!     .return_type = .{ .identifier = "T" },
//!     .body = .{ .statements = &.{.{ .expression = .{ .@"return" = &value_ident } }} },
//! };
//! try context.emitChecked(allocator, generic_fn, "passThrough", .public);
//! ```
//!
//! ### Expected output
//!
//! ```zig
//! pub fn passThrough(comptime T: type, value: anytype) T {
//!     return value;
//! }
//! ```
//!
//! ## Modifiers, calling conventions, and inferred errors
//!
//! Combine `Modifier`, `Parameter.qualifier` (`.@"noalias"`), `is_var_args`,
//! `alignment`, `@"addrspace"`, `@"linksection"`, `calling_convention`, and
//! `inferred_error_set` on named declarations. `extern` functions emit a
//! prototype terminated by `;` and require an empty, unlabeled `body`. In a
//! fresh context:
//!
//! ```zig
//! const byte_type: Expression = .{ .identifier = "u8" };
//! const mut_many: Expression.PointerType = .{
//!     .child_type = &byte_type,
//!     .kind = .{ .many = null },
//! };
//! const const_many: Expression.PointerType = .{
//!     .child_type = &byte_type,
//!     .kind = .{ .many = null },
//!     .is_const = true,
//! };
//! const zero_lit: Expression = .{ .integer_literal = "0" };
//! const copy_extern: FunctionDeclaration = .{
//!     .modifier = .{ .@"extern" = "\"c\"" },
//!     .parameters = &.{
//!         .{
//!             .name = "dest",
//!             .qualifier = .@"noalias",
//!             .type_spec = .{ .explicit = .{ .pointer_type = &mut_many } },
//!         },
//!         .{
//!             .name = "src",
//!             .qualifier = .@"noalias",
//!             .type_spec = .{ .explicit = .{ .pointer_type = &const_many } },
//!         },
//!     },
//!     .calling_convention = Expression.tagPtr("c"),
//! };
//! try context.emitChecked(allocator, copy_extern, "copyBytes", .public);
//! const read_byte: FunctionDeclaration = .{
//!     .modifier = .@"inline",
//!     .alignment = Expression.intPtr(16),
//!     .inferred_error_set = true,
//!     .return_type = .{ .identifier = "u8" },
//!     .body = .{ .statements = &.{.{ .expression = .{ .@"return" = &zero_lit } }} },
//! };
//! try context.emitChecked(allocator, read_byte, "readByte", .private);
//! ```
//!
//! ### Expected output
//!
//! ```zig
//! pub extern "c" fn copyBytes(noalias dest: [*]u8, noalias src: [*]const u8) callconv(.c) void;
//! inline fn readByte() align(16) !u8 {
//!     return 0;
//! }
//! ```
//!
//! ## Variadic parameters, doc comments, and placement clauses
//!
//! Named declarations also support `doc_comment`, trailing variadic `...`
//! (`is_var_args`), `@"addrspace"`, and `@"linksection"`. In a fresh context:
//!
//! ```zig
//! const byte_type: Expression = .{ .identifier = "u8" };
//! const zero_sentinel: Expression = .{ .integer_literal = "0" };
//! const fmt_ptr: Expression.PointerType = .{
//!     .child_type = &byte_type,
//!     .kind = .{ .many = &zero_sentinel },
//!     .is_const = true,
//! };
//! const log_fn: FunctionDeclaration = .{
//!     .doc_comment = "External C variadic logger.",
//!     .modifier = .{ .@"extern" = "\"c\"" },
//!     .parameters = &.{.{
//!         .name = "format",
//!         .type_spec = .{ .explicit = .{ .pointer_type = &fmt_ptr } },
//!     }},
//!     .is_var_args = true,
//!     .@"linksection" = Expression.strPtr(".text.log"),
//!     .calling_convention = Expression.tagPtr("c"),
//! };
//! try context.emitChecked(allocator, log_fn, "logLine", .public);
//! ```
//!
//! ### Expected output
//!
//! ```zig
//! /// External C variadic logger.
//! pub extern "c" fn logLine(format: [*:0]const u8, ...) linksection(".text.log") callconv(.c) void;
//! ```

const std = @import("std");
const descriptor_check = @import("descriptor_check.zig");
const errors = @import("errors.zig");
const AstContext = @import("AstContext.zig");
const Block = @import("Block.zig");
const ChildNodes = @import("ChildNodes.zig");
const Declaration = @import("Declaration.zig");
const expr_mod = @import("Expression.zig");
const Ast = std.zig.Ast;
const EmitError = errors.EmitError;
const Emitter = AstContext.Emitter;
const Expression = expr_mod.Expression;
const NodeIndex = Ast.Node.Index;
const OptNode = Ast.Node.OptionalIndex;
const Self = @This();

/// Function descriptor validation error set (`errors.DescriptorError`).
pub const Error = errors.DescriptorError;

/// Prefix linkage or inlining modifier placed before `fn` on named declarations.
///
/// Rejected by `emitType` with `InvalidFunctionModifier` when not `.none`.
pub const Modifier = union(enum) {
    /// Ordinary function declaration (`fn name(...) ... { ... }`).
    none,
    /// Force compile-time inlining at call sites (`inline fn ...`).
    /// Cannot combine with `calling_convention` (`InvalidFunctionModifier`).
    @"inline",
    /// Prevent inlining at call sites (`noinline fn ...`).
    @"noinline",
    /// Export the function symbol with C ABI visibility (`export fn ...`).
    @"export",
    /// External prototype terminated by `;` without a body (`extern ["lib"] fn ...;`).
    ///
    /// When non-null, the payload is a complete Zig string literal token spelling
    /// including quotes (for example `"\"c\""`) whose decoded library name is non-empty
    /// and contains no NUL bytes (checked by `Validation` and `Builder` as `InvalidLiteral`);
    /// copied without escaping. Requires `inferred_error_set == false`
    /// (`InvalidFunctionModifier`) and an empty, unlabeled `body` (`UnexpectedFunctionBody`).
    @"extern": ?[]const u8,
};

/// Optional prefix qualifier on a function parameter (`comptime` or `noalias`).
pub const Qualifier = enum { none, @"comptime", @"noalias" };

/// Algebraic type specification for a function parameter: an explicit type
/// expression or `anytype`.
pub const TypeSpec = union(enum) {
    /// Explicit type expression after `name:`, or alone for an unnamed argument.
    explicit: Expression,
    /// Generic `anytype` parameter (omits AST node in Zig's prototype child list).
    @"anytype",
};

/// A borrowed function parameter, reusable in a named definition or function type.
///
/// Names, colons, `comptime`, `noalias`, and `anytype` are token syntax. Zig's AST
/// stores a node only for `.explicit` parameters; `.@"anytype"` parameters emit
/// `.keyword_anytype` with no AST node and are omitted from the enclosing
/// prototype's child node slice.
pub const Parameter = struct {
    /// Complete Zig identifier spelling, including `_` for an unused argument.
    /// `null` omits `name:` for `emitType`; named definitions report
    /// `MissingParameterName`. Names are copied without escaping or validation.
    name: ?[]const u8 = null,
    /// Optional `comptime` or `noalias` prefix qualifier, defaulting to `.none`.
    qualifier: Qualifier = .none,
    /// Parameter type: `.{ .explicit = expr }` or `.@"anytype"`.
    type_spec: TypeSpec,

    /// Named parameter with an explicit type expression (`name: type_expr`).
    pub fn typed(name: []const u8, type_expr: Expression) Parameter {
        return .{ .name = name, .type_spec = .{ .explicit = type_expr } };
    }

    /// Named `comptime` parameter with an explicit type expression (`comptime name: type_expr`).
    pub fn comptimeTyped(name: []const u8, type_expr: Expression) Parameter {
        return .{
            .name = name,
            .qualifier = .@"comptime",
            .type_spec = .{ .explicit = type_expr },
        };
    }

    /// Named generic `anytype` parameter (`name: anytype`).
    pub fn anytypeParam(name: []const u8) Parameter {
        return .{ .name = name, .type_spec = .@"anytype" };
    }

    /// Emit optional `comptime`/`noalias`, `name:`, and `anytype` or the type expression.
    ///
    /// Returns the emitted type expression node, or `.none` for an `anytype`
    /// parameter (Zig's AST omits `anytype` from prototype child node slices).
    pub fn emit(parameter: Parameter, out: Emitter) EmitError!OptNode {
        if (parameter.qualifier != .none) try out.syntax(
            if (parameter.qualifier == .@"comptime") .keyword_comptime else .keyword_noalias,
        );
        if (parameter.name) |name| {
            _ = try out.token(.identifier, name);
            try out.syntax(.colon);
        }
        if (parameter.type_spec == .@"anytype") {
            try out.syntax(.keyword_anytype);
            return .none;
        }
        const type_expr = parameter.type_spec.explicit;
        const needs_group = type_expr.precedence().below(.type_prefix) or
            (parameter.name == null and expr_mod.startsWithLabeledBlockOrSwitch(type_expr));
        return (try expr_mod.emitGroupedIf(type_expr, out, needs_group)).toOptional();
    }
};

/// Optional `///` doc-comment text (without leading `///`), emitted before named functions.
/// Rejected on `emitType` (`InvalidFunctionModifier`).
doc_comment: ?[]const u8 = null,
/// Borrowed parameters in source order, defaulting to an empty list.
/// The slice is borrowed until emission finishes. Every named definition
/// parameter needs a name, including unused `_`.
parameters: []const Parameter = &.{},
/// When `true`, emit a trailing variadic `...` parameter (C-ABI `extern` / variadic functions).
is_var_args: bool = false,
/// Return type description, defaulting to `void`; not inferred from the body.
/// Child expressions and spellings are borrowed. Zig checks return compatibility.
return_type: Expression = .{ .identifier = "void" },
/// Borrowed statement block for named definitions, defaulting to `{}`.
/// No return is inserted automatically. `emitType` ignores this entire body.
/// Must be unlabeled (`InvalidDeclaration`); must also remain empty when
/// `modifier == .@"extern"` (`UnexpectedFunctionBody`).
body: Block = .{},
/// Prefix modifier (`inline`, `noinline`, `export`, or `extern`), defaulting to `.none`.
/// Rejected by `emitType` (`InvalidFunctionModifier`) when not `.none`.
modifier: Modifier = .none,
/// Emit `!` before `return_type` for an inferred error set (for example `!u32`).
/// False preserves `return_type` verbatim. Rejected on `emitType` and `.@"extern"`
/// prototypes (`InvalidFunctionModifier`).
inferred_error_set: bool = false,
/// Optional borrowed function alignment expression emitted as `align(expr)` after `)`.
/// Null omits `align(...)`. Rejected on `emitType` (`InvalidFunctionModifier`).
/// Child expressions remain borrowed until emission ends.
alignment: ?*const Expression = null,
/// Optional borrowed address-space expression emitted as `addrspace(expr)` after `align(...)`.
/// Null omits `addrspace(...)`. Rejected on `emitType` (`InvalidFunctionModifier`).
/// Child expressions remain borrowed until emission ends.
@"addrspace": ?*const Expression = null,
/// Optional borrowed link-section expression emitted as `linksection(expr)` after `addrspace(...)`.
/// Null omits `linksection(...)`. Rejected on `emitType` (`InvalidFunctionModifier`).
/// Child expressions remain borrowed until emission ends.
@"linksection": ?*const Expression = null,
/// Optional borrowed calling-convention expression emitted as `callconv(expr)` after
/// `linksection(...)`. Null omits `callconv(...)`. Allowed on `emitType`; rejected with
/// `.@"inline"` (`InvalidFunctionModifier`). Child expressions remain borrowed until emission ends.
calling_convention: ?*const Expression = null,

comptime {
    if (@sizeOf(usize) == 8) std.debug.assert(@sizeOf(Self) <= 168);
}

/// Emit `fn (parameters[, ...]) [callconv(expr)] ReturnType` and return its node.
///
/// ### Usage
///
/// Shorthand for `self.emit(out, null)`. Prefer `AstContext.emitChild(.type_expr, ...)`
/// or `Expression{ .function_type = &desc }`. Parameter names may be `null`; supplied
/// names are preserved as prototype syntax. This emits no doc comment, `pub`, modifier,
/// function name, `align(...)`, `addrspace(...)`, `linksection(...)`, inferred error `!`,
/// body, semicolon, or root declaration. The caller attaches the node in the same
/// context and supplies surrounding tokens in source order.
///
/// ### Errors
///
/// Reports `InvalidFunctionModifier` before writing tokens when `doc_comment != null`,
/// `modifier != .none`, `alignment != null`, `@"addrspace" != null`,
/// `@"linksection" != null`, or `inferred_error_set` is `true`.
/// `ParameterCountMismatch` is reported during emission if the number of emitted
/// typed parameters differs from the reserved count; partial output may remain.
/// Allocation and child type errors propagate and may leave partial output.
/// Zig checks type validity when the generated source is compiled.
///
/// ### Example
///
/// ```zig
/// const parameters = [_]FunctionDeclaration.Parameter{
///     .{ .type_spec = .{ .explicit = .{ .identifier = "u32" } } },
/// };
/// const function_type: FunctionDeclaration = .{
///     .parameters = &parameters,
///     .return_type = .{ .identifier = "u32" },
/// };
/// const type_node = try context.emitChild(allocator, .type_expr, function_type);
/// // Attach type_node as a declaration's initializer or another type's child.
/// ```
///
/// ### Expected output
///
/// Formatted type expression inside a completed AST, without a semicolon:
///
/// ```zig
/// fn (u32) u32
/// ```
pub fn emitType(self: *const Self, out: Emitter) EmitError!NodeIndex {
    return self.emit(out, null);
}

/// Emit either an anonymous function type (`target == null`) or a named function
/// definition / `extern` prototype (`target != null`) and return its node without
/// registering it at file root.
///
/// ### Usage
///
/// - When `target` is `null`, emits `fn (params[, ...]) [callconv(expr)] ReturnType`
///   and ignores `body` (equivalent to `emitType`).
/// - When `target` is non-null, emits:
///   `[/// doc] [pub] [modifier] fn name(params[, ...]) [align(expr)] [addrspace(expr)] [linksection(expr)] [callconv(expr)] [!]ReturnType`
///   followed by `;` for `.@"extern"` (returning the prototype node directly without
///   `.fn_decl`), or by `{ ... }` wrapped in `.fn_decl` otherwise.
///
/// Prefer `AstContext.emitChecked` / `AstContext.emitRoot(.decl, ...)` for root
/// functions and `AstContext.emitChild(.member, ...)` (or `Container.Member.function`)
/// for container methods. Reserve any enclosing container's member range before
/// emitting children, since prototypes and bodies can grow `context.extra_data`.
/// `target.name` must already be a complete Zig identifier spelling; no escaping
/// is performed.
///
/// ### Errors
///
/// Header and parameter specifications are checked before AST writes
/// (`InvalidFunctionModifier`, `InvalidDeclaration` for a labeled `body`,
/// `UnexpectedFunctionBody`, `MissingParameterName`);
/// `ParameterCountMismatch` is reported during emission if the number of emitted
/// typed parameters differs from the reserved count. Mid-emission, allocation, or
/// child type errors may leave partial output, with no rollback.
///
/// ### Example (container member)
///
/// Uses the descriptor setup from the module example.
///
/// ```zig
/// const member_node = try context.emitChild(allocator, .member, .{
///     .descriptor = &function_decl,
///     .name = "identity",
///     .visibility = .public,
/// });
/// // Store member_node in the surrounding container's member range.
/// // It is not automatically added to context.declarations.
/// ```
///
/// ### Example (file root)
///
/// Uses the same descriptor setup in a fresh context initialized with
/// `AstContext.init(allocator)`. `emitChecked` validates and registers the
/// returned node (`.fn_decl`, or `.fn_proto*` for `.@"extern"`) in
/// `context.declarations`; finalization connects that list to `.root`.
///
/// ```zig
/// try context.emitChecked(allocator, function_decl, "identity", .public);
/// ```
///
/// ### Expected output
///
/// Formatted function declaration (shown without enclosing container indentation
/// for the member example):
///
/// ```zig
/// pub fn identity(value: u32) u32 {
///     return value;
/// }
/// ```
pub fn emit(self: *const Self, out: Emitter, target: ?Declaration.Target) EmitError!NodeIndex {
    const is_named = target != null;
    try descriptor_check.functionHeader(self, is_named, null);
    const typed_count = try descriptor_check.functionParams(self.parameters, is_named, null);
    var children = try ChildNodes.init(out, typed_count, 1);

    const visibility: Declaration.Visibility = if (target) |tgt| tgt.visibility else .private;
    try Declaration.emitPrefix(out, self.doc_comment, visibility, self.modifier);
    const func_token = try out.token(.keyword_fn, null);
    if (target) |tgt| _ = try out.token(.identifier, tgt.name);
    try out.syntax(.l_paren);
    for (self.parameters, 0..) |parameter, index| {
        if (index != 0) try out.syntax(.comma);
        if ((try parameter.emit(out)).unwrap()) |type_node| {
            if (children.len >= children.count) return error.ParameterCountMismatch;
            children.appendAssumeCapacity(out, type_node);
        }
    }
    if (children.len != children.count) return error.ParameterCountMismatch;
    if (self.is_var_args) {
        if (self.parameters.len != 0) try out.syntax(.comma);
        try out.syntax(.ellipsis3);
    }
    try out.syntax(.r_paren);

    const clauses = [4]OptNode{
        try expr_mod.emitClause(out, self.alignment, .keyword_align),
        try expr_mod.emitClause(out, self.@"addrspace", .keyword_addrspace),
        try expr_mod.emitClause(out, self.@"linksection", .keyword_linksection),
        try expr_mod.emitClause(out, self.calling_convention, .keyword_callconv),
    };
    if (self.inferred_error_set) try out.syntax(.bang);
    const return_node = (try expr_mod.emitTypeExpression(self.return_type, out)).toOptional();

    const has_clauses = !std.mem.allEqual(OptNode, &clauses, .none);
    const proto_node = if (!has_clauses and !children.uses_extra)
        try out.addNode(.fn_proto_simple, func_token, .{
            .opt_node_and_opt_node = .{ children.inline_nodes[0], return_node },
        })
    else proto_blk: {
        var words: [6]u32 = undefined;
        words[0] = @backingInt(children.range.start);
        words[1] = if (children.uses_extra)
            @backingInt(children.range.end)
        else
            @backingInt(children.inline_nodes[0]);
        words[2..6].* = @bitCast(clauses);
        const slice = words[@intFromBool(!children.uses_extra)..if (has_clauses) 6 else 2];
        const tag: Ast.Node.Tag = if (has_clauses)
            (if (children.uses_extra) .fn_proto else .fn_proto_one)
        else
            .fn_proto_multi;
        break :proto_blk try out.addNode(tag, func_token, .{
            .extra_and_opt_node = .{ try out.addExtra(slice), return_node },
        });
    };

    if (!is_named) return proto_node;
    if (self.modifier == .@"extern") {
        try out.syntax(.semicolon);
        return proto_node;
    }
    const body_node = try self.body.emit(out);
    return out.addNode(.fn_decl, func_token, .{ .node_and_node = .{ proto_node, body_node } });
}
