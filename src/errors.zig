//! Public error domains for `zast`.
//!
//! Define all library error sets here and reference them at each failure site.
//! The `zast` root module re-exports `IndexError`, `ContextError`,
//! `DescriptorError`, `IdentifierError`, `LiteralError`, `GraphError`,
//! `ValidationError`, `EmitError`, and `Error`, while `AstContext.Error` aliases `ContextError`,
//! `Declaration.Error`, `FunctionDeclaration.Error`, `Container.Error`, and
//! `ControlFlow.Error` alias `DescriptorError`, `Identifier.Error` aliases
//! `IdentifierError`, `Literal.Error` aliases `LiteralError`, and
//! `Validation.Error` aliases `ValidationError`.
//!
//! Descriptor validation errors (`DescriptorError`) are checked before a
//! component writes its own syntax, except
//! `DescriptorError.ParameterCountMismatch`, which is reported during emission
//! if the number of emitted typed parameters differs from the reserved count
//! (leaving partial output). `Validation` runs full preflight graph checks
//! (`ValidationError`, `DescriptorError`, `IdentifierError`, `LiteralError`,
//! and `IndexError`) before any AST mutation occurs. Checked `AstContext.emitRoot`
//! and `AstContext.emitChecked` run preflight before entering their fail-closed
//! emit guard, leaving `state` and buffers untouched on readiness or preflight
//! failure and poisoning `state` to `.failed` on mid-emission failure.
//! Allocating operations can additionally return `std.mem.Allocator.Error`.
//!
//! Every library error tag belongs to one of these centralized sets; `src/`
//! never defines ad-hoc inline `error{...}` literals outside this file, and
//! test-only errors live exclusively in `tests/`.

const std = @import("std");

/// Capacity and index-bound checks for `u32`-indexed AST buffers.
pub const IndexError = error{
    /// Node, token, source byte (with separator and NUL), or extra-data count exceeds bounds.
    IndexOverflow,
};

/// `AstContext` lifecycle, root-node, token-spelling, and buffer-capacity failures.
pub const ContextError = IndexError || error{
    /// Checked `emitRoot`, `emitChecked`, `finishOwned`, or `finish` ran with `nodes.len == 0`.
    MissingRootNode,
    /// Node zero is not `.root`, `.root` was added twice, or `.root` was added as a decl.
    InvalidRootNode,
    /// Operation was called when `state != .building`, after appending a `.eof` token,
    /// or when checked `emitRoot(.doc, ...)` runs after declarations or non-doc tokens.
    InvalidLifecycle,
    /// `null` spelling was passed to `Emitter.token` for a tag whose `lexeme()` is `null`.
    MissingTokenSpelling,
    /// Built AST buffers violate a structural invariant (invalid node, token,
    /// `extra_data`, or declaration index, non-monotonic or out-of-range token offsets,
    /// stray `.eof`/`.invalid` tokens, reachable node cycle or duplicate parent edge,
    /// mismatched main-token tag or neighbor bounds, child `firstToken` underflow,
    /// invalid root declaration tag, empty `multiline_string_literal`, or an unfilled
    /// `ChildNodes` sentinel slot).
    InvalidAstInvariant,
};

/// Flat descriptor validation error set across declarations, functions,
/// containers, control flow, and builder combinators (all 16 structural error tags).
pub const DescriptorError = error{
    /// `is_comptime = true` was used on a `const` binding or outside a private local `var`.
    InvalidComptimeDeclaration,
    /// A declaration uses an invalid modifier, clause, initializer, local/global qualifier,
    /// doc comment on a local binding, labeled `test` or function block, or misplaced or
    /// duplicate non-exhaustive enum `_` wildcard.
    InvalidDeclaration,
    /// A named function or method definition contains a parameter with `name == null`.
    MissingParameterName,
    /// A function or function type uses an incompatible modifier or prototype clause:
    /// `emitType` with `doc_comment != null`, `modifier != .none`, `alignment != null`,
    /// `addrspace != null`, `linksection != null`, or `inferred_error_set`; `.@"inline"`
    /// with `calling_convention != null`; or `.@"extern"` with `inferred_error_set`.
    InvalidFunctionModifier,
    /// An `extern` function specifies a non-empty or labeled `body`.
    UnexpectedFunctionBody,
    /// The number of emitted typed parameters diverged from the reserved count during emission
    /// (for example, a custom type emitter mutated a later parameter through a mutable alias).
    ParameterCountMismatch,
    /// Explicit enum values or a non-exhaustive `_` require an explicit backing type.
    MissingBackingType,
    /// A struct field or untagged union field has `type_expression == null`.
    MissingFieldType,
    /// A container (`struct`, `union`, or `enum`) field appeared after a non-field member
    /// (declaration, function, or `test`).
    NonContiguousFields,
    /// A struct specifies a non-null `backing_type` when `layout != .@"packed"`.
    UnexpectedBackingType,
    /// A container field uses `comptime` outside an automatic `struct` or without a default
    /// value, uses `align` on an `enum`, `packed struct`, or untyped field, assigns a value
    /// to an enum `_` wildcard, or assigns a value on a union other than `union(enum(T))`.
    InvalidFieldQualifier,
    /// A `for` loop has zero inputs (`inputs.len == 0`).
    EmptyForInputs,
    /// A `for` loop's capture count does not match its input count (`captures.len != inputs.len`).
    CaptureCountMismatch,
    /// A control-flow branch uses a statement kind rejected in that slot: a local declaration,
    /// `defer`, or `errdefer` outside a block (forbidden by Zig), or an unbraced control-flow
    /// statement directly in a `then`, loop, `comptime`, `defer`, `errdefer`, or `switch`
    /// prong body (a deliberate `zast` restriction against ambiguous termination).
    InvalidBranchStatement,
    /// A `switch` prong has a non-null empty `items` slice (`items = &.{}`).
    InvalidSwitchProng,
    /// A runtime operand slice passed to a non-empty combinator (such as `Builder.foldBinary`)
    /// contained zero elements.
    EmptyOperandList,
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
    /// A number, integer, string, character, doc-comment (`///`/`//!`), or `\\` multiline
    /// string literal spelling or value was invalid under Zig's literal grammar (for example,
    /// `codepoint > 0x10ffff`, bad digits, control bytes in doc comments or `\\` lines,
    /// or an empty or NUL-containing `extern` library or `test` string name).
    InvalidLiteral,
};

/// Descriptor pointer-graph traversal failures shared by `Validation` and `Builder`.
pub const GraphError = error{
    /// A descriptor pointer or slice graph contains a cycle.
    CycleDetected,
    /// Descriptor nesting exceeds the allowed depth limit (`Validation.Options.max_depth`
    /// or `Builder`'s clone depth limit).
    DepthLimitExceeded,
};

/// Preflight descriptor graph validation failures reported before AST mutation.
pub const ValidationError = GraphError || error{
    /// Estimated emitted AST node count exceeds `Validation.Options.max_emitted_nodes`.
    NodeBudgetExceeded,
    /// Estimated emitted source byte count exceeds `Validation.Options.max_emitted_bytes`.
    ByteBudgetExceeded,
    /// An opaque custom descriptor (`Expression.fromType` or custom root emitter) was
    /// rejected under `Validation.OpaquePolicy.reject`.
    OpaqueDescriptorUnchecked,
    /// A pointer type uses a qualifier rejected by Zig (such as `allowzero` on `[*c]T`).
    UnsupportedPointerQualifier,
    /// An enum field specifies a non-null `type_expression` (enum fields have no types in Zig).
    UnexpectedEnumFieldType,
};

/// Combined error set returned by standard `zast` descriptor emitters, covering
/// allocation, `AstContext` bounds/lifecycle, and descriptor validation errors.
pub const EmitError = std.mem.Allocator.Error || ContextError || DescriptorError;

/// Combined non-allocation errors reported across `zast` context, descriptor,
/// identifier, literal, and validation operations.
///
/// Allocating operations can additionally return `std.mem.Allocator.Error`.
pub const Error =
    ContextError || DescriptorError || IdentifierError || LiteralError || ValidationError;
