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
//! - `AstContext.emitChecked` / `AstContext.emitDecl` register a complete named
//!   function at the file root.
//! - `AstContext.emitMember` returns a named function for a container to attach
//!   as a member.
//! - `AstContext.emitType` returns an anonymous prototype, omitting the body.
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
//! Emission examples are alternatives in fresh contexts; references to
//! `function_decl` reuse the descriptor setup below, before its first emission.
//! `AstContext` shows the complete initialization, rendering, and cleanup.
//!
//! ```zig
//! const parameters = [_]FunctionDeclaration.Parameter{
//!     .{ .name = "value", .type_spec = .{ .explicit = .{ .identifier = "u32" } } },
//! };
//! const statements = [_]Block.Statement{
//!     .{ .return_value = .{ .identifier = "value" } },
//! };
//! const function_decl: FunctionDeclaration = .{
//!     .parameters = &parameters,
//!     .return_type = .{ .identifier = "u32" },
//!     .body = .{ .statements = &statements },
//! };
//! try context.emitDecl(allocator, function_decl, "identity", .public);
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
//! const function_type = Expression.fromType(&signature);
//! const callback: Expression = .{ .pointer_type = .{
//!     .child_type = &function_type, .is_const = true,
//! } };
//! try context.emitDecl(allocator, Declaration{ .value = callback }, "Callback", .public);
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
//! const Container = @import("zast").Container;
//! const capacity: Expression = .{ .identifier = "capacity" };
//! const byte_type: Expression = .{ .identifier = "u8" };
//! const storage_type: Container = .{ .kind = .{ .@"struct" = .{} }, .members = &.{.{ .field = .{
//!     .name = "buffer",
//!     .type_expression = .{ .array_type = .{ .length = &capacity, .child_type = &byte_type } },
//!     .value = .{ .identifier = "undefined" },
//! } }} };
//! const storage: FunctionDeclaration = .{
//!     .parameters = &.{.{
//!         .name = "capacity",
//!         .qualifier = .@"comptime",
//!         .type_spec = .{ .explicit = .{ .identifier = "usize" } },
//!     }},
//!     .return_type = .{ .identifier = "type" },
//!     .body = .{ .statements = &.{.{ .return_value = Expression.fromType(&storage_type) }} },
//! };
//! try context.emitDecl(allocator, storage, "Storage", .public);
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
//!     .parameters = &.{.{
//!         .name = "Value",
//!         .qualifier = .@"comptime",
//!         .type_spec = .{ .explicit = .{ .identifier = "type" } },
//!     }},
//!     .return_type = .{ .error_union_type = .{
//!         .error_set = &error_type, .payload_type = &value_type,
//!     } },
//!     .body = .{ .statements = &.{
//!         .{ .declaration = .{ .name = "result", .declaration = .{
//!             .kind = .variable, .type_expression = value_type,
//!             .value = .{ .identifier = "undefined" },
//!         } } },
//!         .{ .assignment = .{
//!             .target = .{ .identifier = "result" },
//!             .value = .{ .unary = .{ .operator = .@"try", .operand = &decode_call } },
//!         } },
//!         .{ .return_value = .{ .identifier = "result" } },
//!     } },
//! };
//! try context.emitDecl(allocator, reader, "read", .public);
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
//!     .body = .{ .statements = &.{.{ .return_value = .{ .identifier = "value" } }} },
//! };
//! try context.emitDecl(allocator, generic_fn, "passThrough", .public);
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
//! Combine `Modifier`, `Parameter.qualifier` (`.@"noalias"`), `alignment`,
//! `calling_convention`, and `inferred_error_set` on named declarations.
//! `extern` functions emit a prototype terminated by `;` and require an empty,
//! unlabeled `body`. In a fresh context:
//!
//! ```zig
//! const byte_type: Expression = .{ .identifier = "u8" };
//! const copy_extern: FunctionDeclaration = .{
//!     .modifier = .{ .@"extern" = "\"c\"" },
//!     .parameters = &.{
//!         .{
//!             .name = "dest",
//!             .qualifier = .@"noalias",
//!             .type_spec = .{ .explicit = .{ .pointer_type = .{
//!                 .child_type = &byte_type,
//!                 .kind = .{ .many = null },
//!             } } },
//!         },
//!         .{
//!             .name = "src",
//!             .qualifier = .@"noalias",
//!             .type_spec = .{ .explicit = .{ .pointer_type = .{
//!                 .child_type = &byte_type,
//!                 .kind = .{ .many = null },
//!                 .is_const = true,
//!             } } },
//!         },
//!     },
//!     .calling_convention = .{ .enum_literal = "c" },
//! };
//! try context.emitDecl(allocator, copy_extern, "copyBytes", .public);
//! const read_byte: FunctionDeclaration = .{
//!     .modifier = .@"inline",
//!     .alignment = .{ .integer_literal = "16" },
//!     .inferred_error_set = true,
//!     .return_type = .{ .identifier = "u8" },
//!     .body = .{ .statements = &.{.{ .return_value = .{ .integer_literal = "0" } }} },
//! };
//! try context.emitDecl(allocator, read_byte, "readByte", .private);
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
const expr_mod = @import("Expression.zig");
const Expression = expr_mod.Expression;
const Block = @import("Block.zig");
const Declaration = @import("Declaration.zig");
/// Standard AST node layouts used for function prototypes and declarations.
const Ast = std.zig.Ast;
const Emitter = AstContext.Emitter;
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

    /// Emit optional `comptime`/`noalias`, `name:`, and `anytype` or the type expression.
    ///
    /// Returns the emitted type expression node, or `.none` for an `anytype`
    /// parameter (Zig's AST omits `anytype` from prototype child node slices).
    pub fn emit(parameter: Parameter, out: Emitter) errors.EmitError!Ast.Node.OptionalIndex {
        switch (parameter.qualifier) {
            .none => {},
            .@"comptime" => try out.syntax(.keyword_comptime),
            .@"noalias" => try out.syntax(.keyword_noalias),
        }
        if (parameter.name) |name| {
            _ = try out.token(.identifier, name);
            try out.syntax(.colon);
        }
        return switch (parameter.type_spec) {
            .explicit => |expr| (try expr_mod.emitTypeExpression(expr, out)).toOptional(),
            .@"anytype" => anytype_blk: {
                try out.syntax(.keyword_anytype);
                break :anytype_blk .none;
            },
        };
    }
};

/// Optional `///` doc-comment text (without leading `///`), emitted before named functions.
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
/// Optional address-space expression emitted as `addrspace(expr)` after `align(...)`.
/// Null omits `addrspace(...)`. Child expressions remain borrowed until emission ends.
@"addrspace": ?Expression = null,
/// Optional link-section expression emitted as `linksection(expr)` after `addrspace(...)`.
/// Null omits `linksection(...)`. Rejected on `emitType` (`InvalidFunctionModifier`).
/// Child expressions remain borrowed until emission ends.
@"linksection": ?Expression = null,
/// Optional calling-convention expression emitted as `callconv(expr)` after `linksection(...)`.
/// Null omits `callconv(...)`. Allowed on `emitType`; rejected with `.@"inline"`
/// (`InvalidFunctionModifier`). Child expressions remain borrowed until emission ends.
calling_convention: ?Expression = null,

/// Validate every parameter in a named definition before writing tokens.
///
/// Checks `MissingParameterName` in parameter order (`qualifier` and `type_spec`
/// validity is enforced statically by Zig's type system). Repeated at emission
/// because a mutable descriptor or borrowed alias can change parameters between
/// construction and emission. Unnamed parameters remain valid for `emitType`.
/// Enclosing containers call this before writing headers.
pub fn validateParameters(self: *const Self) errors.FunctionError!void {
    for (self.parameters) |param| {
        try descriptor_check.parameter(param, true, descriptor_check.fast_sink);
    }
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
/// `InvalidFunctionModifier` is checked before writes.
///
/// ### Errors
///
/// Reports `InvalidFunctionModifier` when `modifier != .none`, `alignment != null`,
/// or `inferred_error_set` is `true` before writing tokens.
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
/// const type_node = try context.emitType(allocator, function_type);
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
pub fn emitType(self: *const Self, out: Emitter) errors.EmitError!Ast.Node.Index {
    return self.emitPrototype(out, null, .private);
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
/// `Container.Member` and `Container.emitType` perform this attachment.
///
/// `name` must be a complete Zig identifier spelling; no escaping is performed.
/// `.public` includes `pub`; `.private` omits it. Pass the context's buffer
/// allocator.
///
/// ### Errors
///
/// Header and parameter specifications are checked before AST writes
/// (`InvalidFunctionModifier`, `UnexpectedFunctionBody`, `MissingParameterName`);
/// `ParameterCountMismatch` is reported during emission if the number of emitted typed
/// parameters differs from the reserved count. Mid-emission, allocation, or child type
/// errors may leave partial output, with no rollback.
///
/// ### Example
///
/// Uses the descriptor setup from the module example.
///
/// ```zig
/// const member_node = try context.emitMember(
///     allocator, function_decl, "identity", .public,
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
    out: Emitter,
    name: []const u8,
    visibility: Declaration.Visibility,
) errors.EmitError!Ast.Node.Index {
    const proto_node = try self.emitPrototype(out, name, visibility);
    if (self.modifier == .@"extern") {
        try out.syntax(.semicolon);
        return proto_node;
    }
    const body_node = try self.body.emit(out);
    const main_tok = out.context.nodes.items(.main_token)[@backingInt(proto_node)];
    return out.addNode(.fn_decl, main_tok, .{ .node_and_node = .{ proto_node, body_node } });
}

/// Emit a named function definition or `extern` prototype and register it at root.
///
/// ### Usage
///
/// Prefer `AstContext.emitChecked` or `AstContext.emitDecl`. `.public` includes
/// `pub`; `.private` omits it. `name` must be a complete Zig identifier
/// spelling; no escaping is performed. Reserve the root before use. This
/// appends the declaration's index (`.fn_decl`, or the `.fn_proto*` node for
/// `.@"extern"`) to `context.declarations`; finalization must still connect that
/// list to the root and terminate the source.
///
/// ### Errors
///
/// Header and parameter specifications are checked before AST writes
/// (`InvalidFunctionModifier`, `UnexpectedFunctionBody`, `MissingParameterName`).
/// `ParameterCountMismatch` is reported during emission if the number of emitted typed
/// parameters differs from the reserved count; mid-emission, allocation, or child type
/// errors may leave partial output.
///
/// ### Example
///
/// Uses the descriptor setup from the module example.
///
/// ```zig
/// try context.emitDecl(allocator, function_decl, "identity", .public);
/// ```
///
/// ### Expected output
///
/// ```zig
/// pub fn identity(value: u32) u32 {
///     return value;
/// }
/// ```
pub fn emitRoot(
    self: *const Self,
    out: Emitter,
    name: []const u8,
    visibility: Declaration.Visibility,
) errors.EmitError!void {
    const declaration_node = try self.emitNode(out, name, visibility);
    try out.addDeclaration(declaration_node);
}

/// Share prototype construction between anonymous types and named definitions.
/// Validate parameter specs and reserve only typed-parameter slots before child
/// emission so `anytype` parameters omit AST nodes per Zig 0.17.0.
/// Without `align`/`callconv`, uses `fn_proto_simple` (0–1 typed params) or
/// `fn_proto_multi` (2+); with either clause, uses `fn_proto_one` or `fn_proto`.
fn emitPrototype(
    self: *const Self,
    out: Emitter,
    name: ?[]const u8,
    visibility: Declaration.Visibility,
) errors.EmitError!Ast.Node.Index {
    const is_named = name != null;
    try descriptor_check.functionHeader(self, is_named, descriptor_check.fast_sink);
    var typed_count: usize = 0;
    for (self.parameters) |parameter| {
        try descriptor_check.parameter(parameter, is_named, descriptor_check.fast_sink);
        if (parameter.type_spec == .explicit) typed_count += 1;
    }
    var children = try ChildNodes.init(out, typed_count, 1);

    try out.docComment(.doc_comment, self.doc_comment);
    if (visibility == .public) try out.syntax(.keyword_pub);
    switch (self.modifier) {
        .none => {},
        inline else => |payload, tag| {
            try out.syntax(@field(std.zig.Token.Tag, "keyword_" ++ @tagName(tag)));
            if (tag == .@"extern") {
                if (payload) |spelling| _ = try out.token(.string_literal, spelling);
            }
        },
    }
    const function_token = try out.token(.keyword_fn, null);
    if (name) |function_name| _ = try out.token(.identifier, function_name);
    try out.syntax(.l_paren);
    for (self.parameters, 0..) |parameter, parameter_index| {
        if (parameter_index != 0) try out.syntax(.comma);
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

    const none_word = @backingInt(Ast.Node.OptionalIndex.none);
    const second_word = if (children.uses_extra)
        @backingInt(children.range.end)
    else
        @backingInt(children.inline_nodes[0]);
    var extra_words = [6]u32{
        @backingInt(children.range.start), second_word, none_word, none_word, none_word, none_word,
    };
    inline for (.{
        .{ self.alignment, std.zig.Token.Tag.keyword_align, 2 },
        .{ self.@"addrspace", std.zig.Token.Tag.keyword_addrspace, 3 },
        .{ self.@"linksection", std.zig.Token.Tag.keyword_linksection, 4 },
        .{ self.calling_convention, std.zig.Token.Tag.keyword_callconv, 5 },
    }) |clause| {
        const node = try expr_mod.emitClause(out, clause[0], clause[1]);
        extra_words[clause[2]] = @backingInt(node);
    }
    if (self.inferred_error_set) try out.syntax(.bang);
    const return_node = try expr_mod.emitTypeExpression(self.return_type, out);

    const has_clauses = extra_words[2] != none_word or extra_words[3] != none_word or
        extra_words[4] != none_word or extra_words[5] != none_word;
    if (!has_clauses and !children.uses_extra) {
        return out.addNode(.fn_proto_simple, function_token, .{
            .opt_node_and_opt_node = .{ children.inline_nodes[0], return_node.toOptional() },
        });
    }
    const extra_slice = extra_words[@intFromBool(!children.uses_extra)..if (has_clauses) 6 else 2];
    const extra_index = try out.addExtra(extra_slice);
    const proto_tag: Ast.Node.Tag = if (has_clauses)
        (if (children.uses_extra) .fn_proto else .fn_proto_one)
    else
        .fn_proto_multi;
    return out.addNode(proto_tag, function_token, .{
        .extra_and_opt_node = .{ extra_index, return_node.toOptional() },
    });
}
