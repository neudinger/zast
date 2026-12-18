//! Public error domains for `zast`.
//!
//! Define all library error sets here and reference them at each failure site.
//! The `zast` root module re-exports `IndexError`, `ContextError`, `DeclarationError`,
//! `EnumError`, `UnionError`, `FunctionError`, `StructError`, `ControlFlowError`,
//! `IdentifierError`, `LiteralError`, `ValidationError`, `DescriptorError`, and
//! `Error`, while `AstContext.Error` aliases `ContextError`, `Declaration.Error`
//! aliases `DeclarationError`, `ControlFlow.Error` aliases `ControlFlowError`,
//! `Identifier.Error` aliases `IdentifierError`, `Literal.Error` aliases
//! `LiteralError`, and `Validation.Error` aliases `ValidationError`.
//!
//! Descriptor validation errors (`DeclarationError`, `EnumError`, `UnionError`,
//! `FunctionError`, `StructError`, `ControlFlowError`) are checked before a
//! component writes its own syntax, except `FunctionError.ParameterCountMismatch`,
//! which is reported during emission if the number of emitted typed parameters
//! differs from the reserved count (leaving partial output).
//! `Validation` runs full preflight graph checks (`ValidationError`,
//! `DescriptorError`, `IdentifierError`, `LiteralError`, and `IndexError`) before
//! any AST mutation occurs. `AstContext.emitChecked` runs preflight before
//! entering its fail-closed emit guard, leaving `state` and buffers untouched on
//! readiness or preflight failure and poisoning `state` to `.failed` on
//! mid-emission failure. Allocating operations can additionally return
//! `std.mem.Allocator.Error`.

/// Capacity and index-bound checks for `u32`-indexed AST buffers.
pub const IndexError = error{
    /// Node, token, source byte (with separator and NUL), or extra-data count exceeds bounds.
    IndexOverflow,
};

/// `AstContext` lifecycle, root-node, token-spelling, and buffer-capacity failures.
pub const ContextError = IndexError || error{
    /// `emitChecked`, `finishOwned`, or `finish` ran with `nodes.len == 0` (no `.root`).
    MissingRootNode,
    /// Node zero is not `.root`, `.root` was added twice, or `.root` was added as a decl.
    InvalidRootNode,
    /// Operation was called when `state != .building` or after appending a `.eof` token.
    InvalidLifecycle,
    /// `null` spelling was passed to `token` for a tag whose `lexeme()` is `null`.
    MissingTokenSpelling,
    /// Built AST buffers violate a structural invariant (invalid node, token,
    /// `extra_data`, or declaration index, non-monotonic token offsets, stray `.eof`,
    /// or an unfilled `ChildNodes` sentinel slot).
    InvalidAstInvariant,
};

/// Declaration descriptor validation failures reported before declaration syntax is emitted.
pub const DeclarationError = error{
    /// `is_comptime = true` was used on a `const` binding or outside a private local `var`.
    InvalidComptimeDeclaration,
};

/// Enum descriptor validation failures reported before enum syntax is emitted.
pub const EnumError = error{
    /// Explicit enum values or a non-exhaustive `_` require an explicit backing type.
    MissingBackingType,
};

/// Union descriptor validation failures reported before union syntax is emitted.
pub const UnionError = error{
    /// An untagged union field has `type_expression == null`.
    MissingFieldType,
};

/// Function descriptor validation and parameter-count consistency errors.
pub const FunctionError = error{
    /// A named function or method definition contains a parameter with `name == null`.
    MissingParameterName,
    /// A parameter has `is_anytype == false` and `type_expression == null`.
    MissingParameterType,
    /// A parameter sets both `is_anytype == true` and a non-null `type_expression`.
    ConflictingParameterType,
    /// A parameter sets both `is_comptime == true` and `is_noalias == true`.
    ConflictingParameterModifier,
    /// A function or function type uses an incompatible modifier or prototype clause:
    /// `emitType` with `modifier != .none`, `alignment != null`, or `inferred_error_set`;
    /// `.@"inline"` with `calling_convention != null`; or `.@"extern"` with `inferred_error_set`.
    InvalidFunctionModifier,
    /// An `extern` function specifies a non-empty or labeled `body`.
    UnexpectedFunctionBody,
    /// The number of emitted typed parameters diverged from the reserved count during emission
    /// (for example, a custom type emitter mutated a later parameter through a mutable alias).
    ParameterCountMismatch,
};

/// Struct descriptor validation failures reported before struct syntax is emitted.
pub const StructError = DeclarationError || FunctionError || error{
    /// A struct field has `type_expression == null`.
    MissingFieldType,
    /// A struct field appeared after a non-field member (declaration or function).
    NonContiguousFields,
    /// A struct specifies a non-null `backing_type` when `layout != .@"packed"`.
    UnexpectedBackingType,
};

/// Control-flow descriptor validation failures reported before control-flow syntax is emitted.
pub const ControlFlowError = error{
    /// A `for` loop has zero inputs (`inputs.len == 0`).
    EmptyForInputs,
    /// A `for` loop's capture count does not match its input count (`captures.len != inputs.len`).
    CaptureCountMismatch,
    /// An `if` or `while` specifies `else_capture` when `else_body` is `null`.
    UnexpectedElseCapture,
    /// A control-flow branch uses a statement kind rejected in that slot: a local declaration,
    /// `defer`, or `errdefer` outside a block (forbidden by Zig), or an unbraced control-flow
    /// statement directly in a `then`, loop, `comptime`, `defer`, `errdefer`, or `switch`
    /// prong body (a deliberate `zast` restriction against ambiguous termination).
    InvalidBranchStatement,
    /// A `switch` prong mixes `is_else = true` with case `items`, or omits both `is_else`
    /// and case `items`.
    InvalidSwitchProng,
};

/// Identifier escaping, validation, and deterministic fresh-name scope failures.
pub const IdentifierError = error{
    /// An identifier name, spelling, builtin name, or fresh-name prefix was empty.
    EmptyIdentifier,
    /// A spelling was not a single valid Zig identifier or builtin token, contained an
    /// embedded NUL byte, or used malformed `@"..."` syntax.
    InvalidIdentifier,
};

/// Typed literal formatting and single-token validation failures.
pub const LiteralError = error{
    /// A number, integer, string, or character literal spelling or value was invalid
    /// under Zig's literal grammar (for example, `codepoint > 0x10ffff`, bad digits,
    /// or an empty or NUL-containing `extern` library name).
    InvalidLiteral,
};

/// Preflight descriptor graph validation failures reported before AST mutation.
pub const ValidationError = error{
    /// A descriptor pointer or slice graph contains a cycle.
    CycleDetected,
    /// Descriptor nesting exceeds `Validation.Options.max_depth`.
    DepthLimitExceeded,
    /// Estimated emitted AST node count exceeds `Validation.Options.max_emitted_nodes`.
    NodeBudgetExceeded,
    /// An opaque custom descriptor (`Expression.fromType` or custom root emitter) was
    /// rejected under `Validation.OpaquePolicy.reject`.
    OpaqueDescriptorUnchecked,
    /// A pointer type uses a qualifier rejected by Zig (such as `allowzero` on `[*c]T`).
    UnsupportedPointerQualifier,
    /// An enum field specifies a non-null `type_expression` (enum fields have no types in Zig).
    UnexpectedEnumFieldType,
};

/// Combined descriptor validation errors across declaration, enum, union, function,
/// struct, and control flow.
pub const DescriptorError =
    DeclarationError || EnumError || UnionError || FunctionError || StructError || ControlFlowError;

/// Combined non-allocation errors reported across `zast` context, descriptor,
/// identifier, literal, and validation operations.
///
/// Allocating operations can additionally return `std.mem.Allocator.Error`.
pub const Error =
    ContextError || DescriptorError || IdentifierError || LiteralError || ValidationError;
