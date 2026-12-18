//! Borrowed function description with separate type, member, and root emission.
//!
//! ## Ownership
//!
//! `init` allocates only the descriptor; parameter and statement slices are not
//! copied or owned by it. Use a parent arena, then release the arena after
//! emission. Parameter names, expression spellings, statements, and recursive
//! children must remain valid, and borrowed parameter descriptors must remain
//! unchanged during emission. `ParameterCountMismatch` is reported during
//! emission if the number of emitted typed parameters differs from the reserved
//! count; partial output may remain. There is no per-function `deinit`. The
//! allocator passed to emitters owns the AST buffers and may differ from the
//! arena allocator used by `init`.
//! A value literal such as `const function: FunctionDeclaration = .{};` needs no
//! descriptor allocation. If `init` uses a non-arena allocator, release its
//! descriptor with that allocator's `destroy` after emission.
//!
//! ## Usage
//!
//! - `emit` registers a complete named function at the file root.
//! - `emitNode` returns a named function for a container to attach as a member.
//! - `emitType` returns an anonymous prototype, omitting the function body.
//!
//! All three build source tokens and AST nodes directly; they do not parse, render,
//! or compile.
//!
//! This version emits ordinary functions, `inline`/`noinline`/`export`/`extern`
//! modifiers (`Modifier`), `comptime`, `noalias`, and `anytype` parameters,
//! `align(...)`/`callconv(...)` clauses, inferred error-set return types (`!T`),
//! and function types. Variadic (`...`) parameters, `addrspace(...)`, and
//! `linksection(...)` are not provided by this API.
//!
//! ## Example
//!
//! Examples assume imports of `std`, `AstContext`, `Expression`, `Block`, and
//! `FunctionDeclaration`, an `allocator`, and a context with its root reserved.
//! Import generator types through `@import("zast")`, for example
//! `const FunctionDeclaration = @import("zast").FunctionDeclaration;`.
//! Import `Expression` as `@import("zast").Expression`; `Block` is
//! `@import("zast").Block` and exposes the `Statement` union as `Block.Statement`.
//! Later examples also assume a parent arena's `builder_allocator`. Emission
//! examples are alternatives in fresh contexts; references to `function_decl`
//! reuse the descriptor setup below, before its first emission. `AstContext`
//! shows the complete initialization, rendering, and cleanup.
//!
//! ```zig
//! var arena = std.heap.ArenaAllocator.init(allocator);
//! defer arena.deinit();
//! const builder_allocator = arena.allocator();
//! const parameters = [_]FunctionDeclaration.Parameter{
//!     .{ .name = "value", .type_expression = .{ .identifier = "u32" } },
//! };
//! const statements = [_]Block.Statement{
//!     .{ .return_value = .{ .identifier = "value" } },
//! };
//! const function_decl = try FunctionDeclaration.init(
//!     builder_allocator,
//!     &parameters,
//!     .{ .identifier = "u32" },
//!     .{ .statements = &statements },
//! );
//! try function_decl.emit(allocator, &context, "identity", .public);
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
//!     .parameters = &.{.{ .type_expression = .{ .identifier = "u32" } }},
//!     .return_type = .{ .identifier = "u32" },
//! };
//! const function_type = Expression.fromType(&signature);
//! const callback: Expression = .{ .pointer_type = .{
//!     .child_type = &function_type, .is_const = true,
//! } };
//! try (Declaration{ .value = callback }).emit(allocator, &context, "Callback", .public);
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
//! Type factories return borrowed type descriptions through `Expression.fromType`.
//! In a fresh context with the imports and allocator described above:
//!
//! ```zig
//! const StructDeclaration = @import("zast").StructDeclaration;
//! const capacity: Expression = .{ .identifier = "capacity" };
//! const byte_type: Expression = .{ .identifier = "u8" };
//! const storage_type: StructDeclaration = .{ .members = &.{.{ .field = .{
//!     .name = "buffer",
//!     .type_expression = .{ .array_type = .{ .length = &capacity, .child_type = &byte_type } },
//!     .value = .{ .identifier = "undefined" },
//! } }} };
//! const storage: FunctionDeclaration = .{
//!     .parameters = &.{.{ .name = "capacity", .is_comptime = true,
//!         .type_expression = .{ .identifier = "usize" } }},
//!     .return_type = .{ .identifier = "type" },
//!     .body = .{ .statements = &.{.{ .return_value = Expression.fromType(&storage_type) }} },
//! };
//! try storage.emit(allocator, &context, "Storage", .public);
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
//! const decode_call: Expression = .{ .call = .{
//!     .callee = &decode_function, .arguments = &.{value_type},
//! } };
//! const reader: FunctionDeclaration = .{
//!     .parameters = &.{.{ .name = "Value", .is_comptime = true,
//!         .type_expression = .{ .identifier = "type" } }},
//!     .return_type = .{ .error_union_type = .{
//!         .error_set = &error_type, .payload_type = &value_type,
//!     } },
//!     .body = .{ .statements = &.{
//!         .{ .declaration = .{ .name = "result", .declaration = .{
//!             .kind = .variable, .type_expression = value_type,
//!             .value = .{ .identifier = "undefined" },
//!         } } },
//!         .{ .assignment = .{ .target = .{ .identifier = "result" },
//!             .value = .{ .@"try" = &decode_call } } },
//!         .{ .return_value = .{ .identifier = "result" } },
//!     } },
//! };
//! try reader.emit(allocator, &context, "read", .public);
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
//! Set `.is_anytype = true` with `.type_expression = null` to emit `anytype`
//! parameters, optionally combined with `.is_comptime = true`. In a fresh context:
//!
//! ```zig
//! const generic_fn: FunctionDeclaration = .{
//!     .parameters = &.{
//!         .{ .name = "T", .is_comptime = true, .type_expression = .{ .identifier = "type" } },
//!         .{ .name = "value", .is_anytype = true },
//!     },
//!     .return_type = .{ .identifier = "T" },
//!     .body = .{ .statements = &.{.{ .return_value = .{ .identifier = "value" } }} },
//! };
//! try generic_fn.emit(allocator, &context, "passThrough", .public);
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
//! Combine `Modifier`, `Parameter.is_noalias`, `alignment`, `calling_convention`,
//! and `inferred_error_set` on named declarations. `extern` functions emit a
//! prototype terminated by `;` and require an empty, unlabeled `body`. In a fresh
//! context:
//!
//! ```zig
//! const byte_type: Expression = .{ .identifier = "u8" };
//! const copy_extern: FunctionDeclaration = .{
//!     .modifier = .{ .@"extern" = "\"c\"" },
//!     .parameters = &.{
//!         .{
//!             .name = "dest",
//!             .is_noalias = true,
//!             .type_expression = .{ .pointer_type = .{
//!                 .child_type = &byte_type,
//!                 .kind = .{ .many = null },
//!             } },
//!         },
//!         .{
//!             .name = "src",
//!             .is_noalias = true,
//!             .type_expression = .{ .pointer_type = .{
//!                 .child_type = &byte_type,
//!                 .kind = .{ .many = null },
//!                 .is_const = true,
//!             } },
//!         },
//!     },
//!     .calling_convention = .{ .enum_literal = "c" },
//! };
//! try copy_extern.emit(allocator, &context, "copyBytes", .public);
//! const read_byte: FunctionDeclaration = .{
//!     .modifier = .@"inline",
//!     .alignment = .{ .integer_literal = "16" },
//!     .inferred_error_set = true,
//!     .return_type = .{ .identifier = "u8" },
//!     .body = .{ .statements = &.{.{ .return_value = .{ .integer_literal = "0" } }} },
//! };
//! try read_byte.emit(allocator, &context, "readByte", .private);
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

const std = @import("std");
const descriptor_check = @import("descriptor_check.zig");
const errors = @import("errors.zig");
const AstContext = @import("AstContext.zig");
const ChildNodes = @import("ChildNodes.zig");
const InitResult = @import("InitResult.zig").InitResult;
const Expression = @import("Expression.zig").Expression;
const Block = @import("Block.zig");
const Declaration = @import("Declaration.zig");
/// Standard AST node layouts used for function prototypes and declarations.
const Ast = std.zig.Ast;
/// This file's struct type; descriptors may be arena-allocated with `init`.
const Self = @This();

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

/// A borrowed function parameter, reusable in a named definition or function type.
///
/// Names, colons, `comptime`, `noalias`, and `anytype` are token syntax. Zig's AST
/// stores a node only for parameters with an explicit `type_expression`; `anytype`
/// parameters emit `.keyword_anytype` with no AST node and are omitted from the
/// enclosing prototype's child node slice.
///
/// Use a name for function definitions, `_` for an unused argument, or `null` for
/// an unnamed parameter in a function type. Set `is_anytype = true` (leaving
/// `type_expression = null`) for `anytype` parameters. `is_comptime` and
/// `is_noalias` are mutually exclusive. Referenced type expressions and name
/// spellings remain borrowed until emission finishes. No allocator is stored.
pub const Parameter = struct {
    /// Complete Zig identifier spelling, including `_` for an unused argument.
    /// `null` omits `name:` for `emitType`; named definitions report
    /// `MissingParameterName`. Names are copied without escaping or validation.
    name: ?[]const u8 = null,
    /// Explicit type expression after `name:`, or alone for an unnamed argument.
    /// Required when `is_anytype == false` (`MissingParameterType` if `null`) and
    /// must be `null` when `is_anytype == true` (`ConflictingParameterType`).
    /// This is a borrowed description, not a previously emitted AST node index.
    type_expression: ?Expression = null,
    /// Require this argument at compile time, e.g. `comptime capacity: usize` or
    /// `comptime value: anytype`. Allows a type-returning factory to use the value
    /// in array lengths or types, and later parameter types to depend on it.
    /// Mutually exclusive with `is_noalias` (`ConflictingParameterModifier`).
    /// False preserves ordinary runtime parameters. Zig checks how it is used.
    is_comptime: bool = false,
    /// Emit `noalias` before the parameter name or type (e.g. `noalias dst: [*]u8`).
    /// Mutually exclusive with `is_comptime` (`ConflictingParameterModifier`).
    /// Can be combined with `is_anytype = true`.
    is_noalias: bool = false,
    /// Emit `anytype` instead of an explicit type expression (e.g. `value: anytype`).
    /// Requires `type_expression == null`; setting both reports
    /// `ConflictingParameterType`. Can be combined with `is_comptime` or `is_noalias`.
    is_anytype: bool = false,

    /// Check that this parameter's modifiers and type specification are consistent.
    fn validate(parameter: Parameter) errors.FunctionError!void {
        return descriptor_check.parameter(parameter, false);
    }

    /// Emit optional `comptime`/`noalias`, `name:`, and `anytype` or the type expression.
    ///
    /// Returns the emitted type expression node, or `.none` for an `anytype`
    /// parameter (Zig's AST omits `anytype` from prototype child node slices).
    ///
    /// ### Usage
    ///
    /// The prototype emitter supplies commas and parentheses and attaches non-`.none`
    /// indexes. This does not register a root declaration or require a name itself.
    /// Pass the context's buffer allocator.
    ///
    /// ### Errors
    ///
    /// Validates `is_comptime` vs `is_noalias` and `is_anytype` vs `type_expression`
    /// before writing tokens, returning `ConflictingParameterModifier`,
    /// `MissingParameterType`, or `ConflictingParameterType` without mutating context.
    /// Allocation and child type errors may leave partial output.
    /// Names and type semantics are left to the caller and Zig.
    ///
    /// ### Example
    ///
    /// ```zig
    /// const byte_type: Expression = .{ .identifier = "u8" };
    /// const parameter: FunctionDeclaration.Parameter = .{
    ///     .name = "bytes",
    ///     .type_expression = .{ .slice_type = .{
    ///         .child_type = &byte_type,
    ///         .is_const = true,
    ///     } },
    /// };
    /// const parameter_type_node = try parameter.emit(allocator, &context);
    /// // Attach parameter_type_node.unwrap() to the surrounding function prototype.
    /// ```
    ///
    /// ### Expected output
    ///
    /// Formatted parameter inside a completed prototype, without a comma:
    ///
    /// ```zig
    /// bytes: []const u8
    /// ```
    pub fn emit(
        parameter: Parameter,
        allocator: std.mem.Allocator,
        context: *AstContext,
    ) anyerror!Ast.Node.OptionalIndex {
        try parameter.validate();
        if (parameter.is_comptime) _ = try context.token(allocator, .keyword_comptime, null);
        if (parameter.is_noalias) _ = try context.token(allocator, .keyword_noalias, null);
        if (parameter.name) |name| {
            _ = try context.token(allocator, .identifier, name);
            _ = try context.token(allocator, .colon, null);
        }
        if (parameter.type_expression) |type_expr| {
            return (try type_expr.emitTypeExpression(allocator, context)).toOptional();
        }
        _ = try context.token(allocator, .keyword_anytype, null);
        return .none;
    }
};

/// Borrowed parameters in source order, defaulting to an empty list.
/// Reassignable through a mutable descriptor; `init` neither copies nor owns the
/// slice. Every named definition parameter needs a name, including unused `_`.
parameters: []const Parameter = &.{},
/// Return type description, defaulting to `void`; not inferred from the body.
/// Child expressions and spellings are borrowed. Zig checks return compatibility.
return_type: Expression = .{ .identifier = "void" },
/// Borrowed statement block for named definitions, defaulting to `{}`.
/// No return is inserted automatically. `emitType` ignores this entire body.
/// Must remain empty and unlabeled when `modifier == .@"extern"`.
body: Block = .{},
/// Prefix modifier (`inline`, `noinline`, `export`, or `extern`), defaulting to `.none`.
/// Rejected by `emitType` (`InvalidFunctionModifier`) when not `.none`.
modifier: Modifier = .none,
/// Emit `!` before `return_type` for an inferred error set (for example `!u32`).
/// False preserves `return_type` verbatim. Rejected on `emitType` and `.@"extern"`
/// prototypes (`InvalidFunctionModifier`).
inferred_error_set: bool = false,
/// Optional function alignment expression emitted as `align(expr)` after `)`.
/// Null omits `align(...)`. Rejected on `emitType` (`InvalidFunctionModifier`).
/// Child expressions remain borrowed until emission ends.
alignment: ?Expression = null,
/// Optional calling-convention expression emitted as `callconv(expr)` after `align(...)`.
/// Null omits `callconv(...)`. Allowed on `emitType`; rejected with `.@"inline"`
/// (`InvalidFunctionModifier`). Child expressions remain borrowed until emission ends.
calling_convention: ?Expression = null,

/// Allocate a function descriptor without emitting or validating any Zig syntax.
///
/// ### Ownership
///
/// Supply a parent arena's allocator; only the descriptor is allocated here.
/// `parameters` accepts literal `null` or a value coercible to `[]const Parameter`,
/// such as `&parameter_array`, `parameter_slice`, or `parameter_list.items`.
/// Declare supplied arrays as `[_]FunctionDeclaration.Parameter`; `anytype` does
/// not infer that element type for a nonempty anonymous `&.{ ... }` argument.
///
/// - Literal `null` creates an empty mutable `*FunctionDeclaration`; assign
///   `.parameters`, `.return_type`, `.body`, `.modifier`, `.inferred_error_set`,
///   `.alignment`, or `.calling_convention` later.
/// - A parameter slice or array pointer, even empty, returns `*const FunctionDeclaration`.
///
/// Constness is shallow: another alias can still change the borrowed data. Do not
/// free or reallocate borrowed storage before emission finishes. No `deinit` is
/// needed on the descriptor; release its parent arena when the descriptions are finished.
///
/// `return_type` and `body` are descriptions copied by value; their slices,
/// string spellings, and recursive children remain borrowed.
///
/// ### Errors
///
/// A body must contain the statements required by its return type; this API does
/// not infer a return. `init` reports only allocation failure. Named emitters report
/// `InvalidFunctionModifier`, `UnexpectedFunctionBody`, `MissingParameterName`,
/// `ConflictingParameterModifier`, `MissingParameterType`, or `ConflictingParameterType`
/// before any AST writes.
/// Other validity checks, including return types and unused arguments, remain with Zig.
///
/// ### Example
///
/// ```zig
/// const statements = [_]Block.Statement{
///     .{ .return_value = .{ .identifier = "value" } },
/// };
/// const deferred_function = try FunctionDeclaration.init(
///     builder_allocator,
///     null,
///     .{ .identifier = "u32" },
///     .{ .statements = &statements },
/// ); // *FunctionDeclaration, even though the pointer binding is const
/// deferred_function.parameters = &.{
///     .{ .name = "value", .type_expression = .{ .identifier = "u32" } },
/// };
/// try deferred_function.emit(allocator, &context, "deferredIdentity", .private);
/// ```
///
/// ### Expected output
///
/// ```zig
/// fn deferredIdentity(value: u32) u32 {
///     return value;
/// }
/// ```
pub fn init(
    allocator: std.mem.Allocator,
    parameters: anytype,
    return_type: Expression,
    body: Block,
) !InitResult(Self, @TypeOf(parameters)) {
    const declaration = try allocator.create(Self);
    declaration.* = .{
        .return_type = return_type,
        .body = body,
        .parameters = if (@TypeOf(parameters) == @TypeOf(null)) &.{} else parameters,
    };
    return declaration;
}

/// Validate every parameter in a named definition before writing tokens.
///
/// Checks `MissingParameterName`, `ConflictingParameterModifier`,
/// `MissingParameterType`, and `ConflictingParameterType` in parameter order.
/// Repeat this check at emission because a mutable descriptor or borrowed alias
/// can change parameters after `init`. Unnamed parameters remain valid for
/// `emitType`, which still validates parameter modifiers and type specifications.
/// Enclosing containers call this before writing headers.
pub fn validateParameters(self: *const Self) errors.FunctionError!void {
    for (self.parameters) |parameter| try descriptor_check.parameter(parameter, true);
}

/// Emit `fn (parameters) [callconv(expr)] ReturnType` and return its node.
///
/// ### Usage
///
/// Parameter names may be `null`; supplied names are preserved as prototype syntax.
/// This emits no function name, `pub`, modifier, `align(...)`, inferred error `!`,
/// body, semicolon, or root declaration. The caller attaches the node in the same
/// context and supplies surrounding tokens in source order. Use `emit` for a named
/// definition or `extern` declaration.
///
/// Pass the context's buffer allocator. Parameter names may be omitted, while
/// `InvalidFunctionModifier`, `ConflictingParameterModifier`,
/// `MissingParameterType`, and `ConflictingParameterType` are checked before writes.
///
/// ### Errors
///
/// Reports `InvalidFunctionModifier` when `modifier != .none`, `alignment != null`,
/// or `inferred_error_set` is `true`, and `ConflictingParameterModifier`,
/// `MissingParameterType`, or `ConflictingParameterType` before writing tokens.
/// `ParameterCountMismatch` is reported during emission if the number of emitted
/// typed parameters differs from the reserved count; partial output may remain.
/// Allocation and child type errors propagate and may leave partial output.
/// Zig checks type validity when the generated source is compiled.
///
/// ### Example
///
/// ```zig
/// const parameters = [_]FunctionDeclaration.Parameter{
///     .{ .type_expression = .{ .identifier = "u32" } },
/// };
/// const function_type: FunctionDeclaration = .{
///     .parameters = &parameters,
///     .return_type = .{ .identifier = "u32" },
/// };
/// const type_node = try function_type.emitType(allocator, &context);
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
pub fn emitType(
    self: *const Self,
    allocator: std.mem.Allocator,
    context: *AstContext,
) !Ast.Node.Index {
    try descriptor_check.functionHeader(self, false);
    return self.emitPrototype(allocator, context, null, .private);
}

/// Emit a named function definition or `extern` prototype and return its node.
///
/// ### Usage
///
/// Emits `[pub] [modifier] fn name(params) [align(expr)] [callconv(expr)] [!]ReturnType`
/// followed by `;` for `.@"extern"` (returning the prototype node directly without
/// `.fn_decl`), or by `{ ... }` wrapped in `.fn_decl` otherwise, without registering
/// a root member. Use it when an enclosing declaration attaches the function as a
/// member. The caller supplies the container header and closing syntax.
/// Reserve that container's member range before emitting children, since a
/// prototype or body can append its own data to `context.extra_data`.
/// `StructDeclaration.Member` and `Container.emitMembers` perform this
/// attachment; `Container.fields` remains a list of fields only.
///
/// `name` must be a complete Zig identifier spelling; no escaping is performed.
/// `.public` includes `pub`; `.private` omits it. Pass the context's buffer
/// allocator.
///
/// ### Errors
///
/// Header and parameter specifications are checked before AST writes
/// (`InvalidFunctionModifier`, `UnexpectedFunctionBody`, `MissingParameterName`,
/// `ConflictingParameterModifier`, `MissingParameterType`, `ConflictingParameterType`);
/// `ParameterCountMismatch` is reported during emission if the number of emitted typed
/// parameters differs from the reserved count. Mid-emission, allocation, or child type
/// errors may leave partial output, with no rollback.
///
/// ### Example
///
/// Uses the descriptor setup from the module example.
///
/// ```zig
/// const member_node = try function_decl.emitNode(
///     allocator, &context, "identity", .public,
/// );
/// // Store member_node in the surrounding container's member range.
/// // It is not automatically added to context.declarations.
/// ```
///
/// ### Expected output
///
/// Formatted member, shown without its container's indentation:
///
/// ```zig
/// pub fn identity(value: u32) u32 {
///     return value;
/// }
/// ```
pub fn emitNode(
    self: *const Self,
    allocator: std.mem.Allocator,
    context: *AstContext,
    name: []const u8,
    visibility: Declaration.Visibility,
) !Ast.Node.Index {
    try descriptor_check.functionHeader(self, true);
    try self.validateParameters();
    const prototype_node = try self.emitPrototype(allocator, context, name, visibility);
    if (self.modifier == .@"extern") {
        _ = try context.token(allocator, .semicolon, null);
        return prototype_node;
    }
    const body_node = try self.body.emit(allocator, context);
    return context.addNode(
        allocator,
        .fn_decl,
        context.nodes.items(.main_token)[@backingInt(prototype_node)],
        .{ .node_and_node = .{ prototype_node, body_node } },
    );
}

/// Emit a named function definition or `extern` prototype and register it at root.
///
/// ### Usage
///
/// `.public` includes `pub`; `.private` omits it. `name` must be a complete Zig
/// identifier spelling; no escaping is performed. Reserve the root before use.
/// This appends the declaration's index (`.fn_decl`, or the `.fn_proto*` node for
/// `.@"extern"`) to `context.declarations`; finalization must still connect that
/// list to the root and terminate the source.
///
/// Pass the context's buffer allocator. Finalize and render the context; this
/// method does not compile it.
///
/// ### Errors
///
/// Header and parameter specifications are checked before AST writes
/// (`InvalidFunctionModifier`, `UnexpectedFunctionBody`, `MissingParameterName`,
/// `ConflictingParameterModifier`, `MissingParameterType`, `ConflictingParameterType`).
/// `ParameterCountMismatch` is reported during emission if the number of emitted typed
/// parameters differs from the reserved count; mid-emission, allocation, or child type
/// errors may leave partial output.
///
/// ### Example
///
/// Uses the descriptor setup from the module example.
///
/// ```zig
/// try function_decl.emit(allocator, &context, "identity", .public);
/// ```
///
/// ### Expected output
///
/// ```zig
/// pub fn identity(value: u32) u32 {
///     return value;
/// }
/// ```
pub fn emit(
    self: *const Self,
    allocator: std.mem.Allocator,
    context: *AstContext,
    name: []const u8,
    visibility: Declaration.Visibility,
) !void {
    const declaration_node = try self.emitNode(allocator, context, name, visibility);
    try context.addDeclaration(allocator, declaration_node);
}

/// Share prototype construction between anonymous types and named definitions.
/// Validate parameter specs and reserve only typed-parameter slots before child
/// emission so `anytype` parameters omit AST nodes per Zig 0.17.0.
/// Without `align`/`callconv`, uses `fn_proto_simple` (0–1 typed params) or
/// `fn_proto_multi` (2+); with either clause, uses `fn_proto_one` or `fn_proto`.
fn emitPrototype(
    self: *const Self,
    allocator: std.mem.Allocator,
    context: *AstContext,
    name: ?[]const u8,
    visibility: Declaration.Visibility,
) !Ast.Node.Index {
    var typed_count: usize = 0;
    for (self.parameters) |parameter| {
        try parameter.validate();
        if (!parameter.is_anytype) typed_count += 1;
    }
    var children = try ChildNodes.init(allocator, context, typed_count, 1);

    if (visibility == .public) _ = try context.token(allocator, .keyword_pub, null);
    switch (self.modifier) {
        .none => {},
        inline .@"inline", .@"noinline", .@"export" => |_, tag| _ = try context.token(
            allocator,
            @field(std.zig.Token.Tag, "keyword_" ++ @tagName(tag)),
            null,
        ),
        .@"extern" => |library_name| {
            _ = try context.token(allocator, .keyword_extern, null);
            if (library_name) |spelling| {
                _ = try context.token(allocator, .string_literal, spelling);
            }
        },
    }
    const function_token = try context.token(allocator, .keyword_fn, null);
    if (name) |function_name| _ = try context.token(allocator, .identifier, function_name);
    _ = try context.token(allocator, .l_paren, null);
    for (self.parameters, 0..) |parameter, parameter_index| {
        if (parameter_index != 0) _ = try context.token(allocator, .comma, null);
        if ((try parameter.emit(allocator, context)).unwrap()) |type_node| {
            if (children.len >= children.count) return error.ParameterCountMismatch;
            children.appendAssumeCapacity(context, type_node);
        }
    }
    if (children.len != children.count) return error.ParameterCountMismatch;
    _ = try context.token(allocator, .r_paren, null);
    const align_node = try Expression.emitOptional(
        self.alignment,
        allocator,
        context,
        &.{ .keyword_align, .l_paren },
        &.{.r_paren},
    );
    const callconv_node = try Expression.emitOptional(
        self.calling_convention,
        allocator,
        context,
        &.{ .keyword_callconv, .l_paren },
        &.{.r_paren},
    );
    if (self.inferred_error_set) _ = try context.token(allocator, .bang, null);
    const return_node = try self.return_type.emitTypeExpression(allocator, context);
    if (align_node == .none and callconv_node == .none) {
        if (!children.uses_extra) {
            return context.addNode(allocator, .fn_proto_simple, function_token, .{
                .opt_node_and_opt_node = .{ children.inline_nodes[0], return_node.toOptional() },
            });
        }
        const range_index = try children.appendRange(allocator, context);
        return context.addNode(allocator, .fn_proto_multi, function_token, .{
            .extra_and_opt_node = .{ range_index, return_node.toOptional() },
        });
    }
    const none_word = @backingInt(Ast.Node.OptionalIndex.none);
    const extra_words = [6]u32{
        @backingInt(children.range.start),
        if (children.uses_extra)
            @backingInt(children.range.end)
        else
            @backingInt(children.inline_nodes[0]),
        @backingInt(align_node),
        none_word,
        none_word,
        @backingInt(callconv_node),
    };
    const extra_index = try context.addExtra(
        allocator,
        if (children.uses_extra) &extra_words else extra_words[1..],
    );
    return context.addNode(
        allocator,
        if (children.uses_extra) .fn_proto else .fn_proto_one,
        function_token,
        .{ .extra_and_opt_node = .{ extra_index, return_node.toOptional() } },
    );
}
