//! Public components for constructing Zig source tokens and AST nodes.
//!
//! ## Getting started
//!
//! Import the library with `const zast = @import("zast");`.
//! Start with the complete, runnable example in `AstContext`, which covers
//! declaration emission, finalization, formatted output, and cleanup.
//!
//! 1. Create an `AstContext` via `AstContext.init(allocator)` (reserving `.root`).
//! 2. Describe the desired types, values, fields, and declarations.
//! 3. Emit via `emitChecked` (fail-closed) or direct `emit`, passing the allocator.
//! 4. Finalize with `finishOwned` (returns single-owner `OwnedAst`) and `renderAlloc`.
//!    Legacy `.{}` setup with manual `.root` reservation and `finish` remains supported.
//!
//! Use exactly the Zig version required by `build.zig.zon` and checked by
//! `build.zig`; the emitters construct that compiler's AST layouts directly.
//!
//! ## Construct descriptions
//!
//! Descriptors can be ordinary values, for example
//! `const status: zast.EnumDeclaration = .{ .backing_type = null };`.
//! `init` is an optional convenience for arena-allocated descriptors. Passing
//! literal `null` for its list argument returns a mutable descriptor whose list
//! can be assigned later; passing a slice or array pointer returns a const
//! descriptor. Neither form copies the list or freezes its borrowed elements.
//!
//! Emit a complete named declaration with `emit`. Methods named `emitType` or
//! `emitNode`, and the emitters on `Expression`, `Field`, `Block`, and `Container`,
//! return child nodes without root registration. Their caller must attach them
//! to an enclosing node in the same context and emit surrounding tokens in order.
//!
//! ## Choose a component
//!
//! | Component | Use it to describe |
//! | --- | --- |
//! | `Expression` | Values, operators, types, calls, and initializers |
//! | `Field` | A container field and its optional value |
//! | `Declaration` | A named `const` or `var` binding |
//! | `EnumDeclaration` | An inferred or explicitly backed enum |
//! | `UnionDeclaration` | A tagged or untagged union |
//! | `StructDeclaration` | Structs (`extern`, `packed struct(T)`) with fields, methods, decls |
//! | `FunctionDeclaration` | Functions and function types (`noalias`, `align`/`callconv`, `!T`) |
//! | `Block` | Statement blocks, compound assign, `comptime`, `defer`/`errdefer`, labels |
//! | `ControlFlow` | `if`, value `if`, `for`, `inline for`, `while`, `switch`, and labels |
//! | `Container` | A type's member body and AST layout after its header |
//! | `Identifier` | Safe identifier escaping, validation, and deterministic `NameScope` |
//! | `Literal` | Wide/signed integer, bigint, string, char, and primitive literal helpers |
//! | `Builder` | Optional arena-backed owning convenience facade over standard descriptors |
//! | `Diagnostics` | Structured diagnostic codes, graph paths, and owned formatted messages |
//! | `Validation` | Preflight `O(|V| + |E|)` DAG validation and post-emission AST invariants |
//! | `AstContext` | Unmanaged token, source, node, and extra-data storage for one file |
//!
//! `FunctionDeclaration` supports `FunctionDeclaration.Modifier` (`inline`,
//! `noinline`, `export`, `extern`), `noalias` parameters, `align`/`callconv`
//! clauses, and inferred error sets (`!T`). `StructDeclaration` supports
//! `packed struct(T)` explicit backing types.
//!
//! ## Ownership and scope
//!
//! Descriptions borrow their inputs until emission finishes. Components receive
//! allocators explicitly; `AstContext` owns generated buffers. Prefer `finishOwned`,
//! which packages the `std.zig.Ast` and its separately allocated `source` into one
//! `OwnedAst` freed together by `OwnedAst.deinit`. On the legacy `finish` path, save
//! `tree.source` before `tree.deinit` and free both separately.
//! Keep borrowed inputs outside buffers that emission can grow. Reallocation
//! invalidates pointers and slices into context buffers; retain node/token indexes
//! and reacquire buffer views after recursive emission. Direct writes to public context
//! buffers can bypass `emitChecked` guarantees.
//!
//! ## Validation and errors
//!
//! | Component | Checks performed before its own syntax is written |
//! | --- | --- |
//! | `AstContext` (lifecycle) | `MissingRootNode`, `InvalidRootNode`, `InvalidLifecycle` |
//! | `AstContext` (storage) | `IndexOverflow`, `MissingTokenSpelling`, `InvalidAstInvariant` |
//! | `Validation` | Cycles, depth/node budgets, spellings, pointer/enum rules, opaque policy |
//! | `Declaration` | `InvalidComptimeDeclaration` for invalid `comptime var`/`const` |
//! | `EnumDeclaration` | `MissingBackingType` for explicit values or a catch-all without a backing type |
//! | `UnionDeclaration` | `MissingFieldType` for an untagged union field without a payload type |
//! | `StructDeclaration` | `packed` backing type, fields, `comptime` decls, and method checks |
//! | `FunctionDeclaration` | Modifiers, clauses, `extern` bodies, `noalias`/`comptime`, params |
//! | `ControlFlow` | `for` counts, stray `else_capture`, invalid branches, and `switch` prongs |
//!
//! Constructors allocate without validating. All public non-allocation error sets
//! live in `errors.zig` and are re-exported here (`IndexError`, `ContextError`,
//! `DeclarationError`, `EnumError`, `UnionError`, `FunctionError`, `StructError`,
//! `ControlFlowError`, `IdentifierError`, `LiteralError`, `ValidationError`,
//! `DescriptorError`, and `Error`). Raw `emit` methods recheck current borrowed
//! inputs without walking the full child graph first, so allocation, child
//! validation, and mid-emission `ParameterCountMismatch` errors can leave partial
//! output. `AstContext.emitChecked` and `emitCheckedWithOptions` run preflight
//! `Validation.validateDeclaration` before mutating the context (leaving `state`
//! and buffers untouched on preflight failure) and poison `state` to `.failed`
//! on mid-emission failure. `finishOwned` and `finish` run zero-allocation
//! `Validation.validateAstInvariants` before transferring buffers. `Field` and
//! `Container` supply syntax without additional emitter checks.
//!
//! Input formats such as JSON belong to the calling application. These
//! components accept Zig descriptions independently of how they were obtained.
//! Rendering formats syntax; compile the generated Zig to check its semantics.

const errors = @import("errors.zig");

/// Owned AST buffers with checked lifecycle, `OwnedAst` cleanup, and bounds guards.
pub const AstContext = @import("AstContext.zig");
/// Borrowed value, operator, and type expressions with automatic precedence grouping.
pub const Expression = @import("Expression.zig").Expression;
/// Zig binary operators for `Expression.binary` (`Expression.BinaryOperator`),
/// matching `std.zig.Ast.Node.Tag` names 1:1; `.mod` emits `%` verbatim.
pub const BinaryOperator = Expression.BinaryOperator;
/// Zig prefix unary operators for `Expression.unary` (`Expression.UnaryOperator`),
/// matching `std.zig.Ast.Node.Tag` names 1:1.
pub const UnaryOperator = Expression.UnaryOperator;
/// Borrowed field name, optional type, and optional default or enum value.
pub const Field = @import("Field.zig");
/// Named const/var bindings, visibility, and shared type declaration emission.
pub const Declaration = @import("Declaration.zig");
/// Statement lists for function bodies and nested scopes; exposes `Block.Statement`
/// and `Block.CompoundAssignOperator`.
pub const Block = @import("Block.zig");
/// Zig compound assignment operators (`Block.CompoundAssignOperator`), matching
/// `std.zig.Ast.Node.Tag.assign_<name>` one-to-one.
pub const CompoundAssignOperator = Block.CompoundAssignOperator;
/// Control-flow descriptors for `if`, `for`, `while`, `switch`, and value expressions.
pub const ControlFlow = @import("ControlFlow.zig");
/// Shared member emission and container node layouts, separate from statement blocks.
pub const Container = @import("Container.zig");
/// Enum descriptions with anonymous type and named declaration emission.
pub const EnumDeclaration = @import("EnumDeclaration.zig");
/// Tagged and untagged union descriptions with borrowed fields.
pub const UnionDeclaration = @import("UnionDeclaration.zig");
/// Function descriptions with `FunctionDeclaration.Modifier`, `noalias`, `align`/`callconv`,
/// inferred error sets (`!T`), and prototype, container member, and root emission.
pub const FunctionDeclaration = @import("FunctionDeclaration.zig");
/// Struct descriptions (`struct`, `extern`, `packed struct(T)`) with fields and members.
pub const StructDeclaration = @import("StructDeclaration.zig");
/// Safe Zig identifier escaping, single-token validation, and `NameScope`.
pub const Identifier = @import("Identifier.zig");
/// Deterministic, collision-free fresh-name scope (`Identifier.NameScope`).
pub const NameScope = Identifier.NameScope;
/// Safe typed literal constructors and single-token validators for `Expression`.
pub const Literal = @import("Literal.zig");
/// Optional arena-backed owning convenience facade building standard `zast` descriptors.
pub const Builder = @import("Builder.zig");
/// Structured validation diagnostic codes, graph paths, and owned formatted diagnostics.
pub const Diagnostics = @import("Diagnostics.zig");
/// Preflight `O(|V| + |E|)` descriptor-graph validator and post-emission AST invariant checks.
pub const Validation = @import("Validation.zig");

/// Capacity and index-bound error set (`IndexOverflow`).
pub const IndexError = errors.IndexError;
/// `AstContext` lifecycle, root-node, spelling, invariant, and bounds error set
/// (`IndexOverflow`, `MissingRootNode`, `InvalidRootNode`, `InvalidLifecycle`,
/// `MissingTokenSpelling`, `InvalidAstInvariant`).
pub const ContextError = errors.ContextError;
/// Declaration descriptor validation error set (`InvalidComptimeDeclaration`).
pub const DeclarationError = errors.DeclarationError;
/// Enum descriptor validation error set (`MissingBackingType`).
pub const EnumError = errors.EnumError;
/// Union descriptor validation error set (`MissingFieldType`).
pub const UnionError = errors.UnionError;
/// Function descriptor validation and emission error set (`MissingParameterName`,
/// `MissingParameterType`, `ConflictingParameterType`, `ConflictingParameterModifier`,
/// `InvalidFunctionModifier`, `UnexpectedFunctionBody`, `ParameterCountMismatch`).
pub const FunctionError = errors.FunctionError;
/// Struct descriptor validation and emission error set (`InvalidComptimeDeclaration`,
/// `MissingFieldType`, `NonContiguousFields`, `UnexpectedBackingType`,
/// `MissingParameterName`, `MissingParameterType`, `ConflictingParameterType`,
/// `ConflictingParameterModifier`, `InvalidFunctionModifier`, `UnexpectedFunctionBody`,
/// `ParameterCountMismatch`).
pub const StructError = errors.StructError;
/// Control-flow descriptor validation error set (`EmptyForInputs`, `CaptureCountMismatch`,
/// `UnexpectedElseCapture`, `InvalidBranchStatement`, `InvalidSwitchProng`).
pub const ControlFlowError = errors.ControlFlowError;
/// Identifier escaping, validation, and scope error set (`EmptyIdentifier`, `InvalidIdentifier`).
pub const IdentifierError = errors.IdentifierError;
/// Literal formatting and validation error set (`InvalidLiteral`).
pub const LiteralError = errors.LiteralError;
/// Preflight descriptor graph validation error set (`CycleDetected`,
/// `DepthLimitExceeded`, `NodeBudgetExceeded`, `OpaqueDescriptorUnchecked`,
/// `UnsupportedPointerQualifier`, `UnexpectedEnumFieldType`).
pub const ValidationError = errors.ValidationError;
/// Combined descriptor validation and emission error set (`InvalidComptimeDeclaration`,
/// `MissingBackingType`, `MissingFieldType`, `NonContiguousFields`,
/// `UnexpectedBackingType`, `MissingParameterName`, `MissingParameterType`,
/// `ConflictingParameterType`, `ConflictingParameterModifier`,
/// `InvalidFunctionModifier`, `UnexpectedFunctionBody`, `ParameterCountMismatch`,
/// `EmptyForInputs`, `CaptureCountMismatch`, `UnexpectedElseCapture`,
/// `InvalidBranchStatement`, `InvalidSwitchProng`).
pub const DescriptorError = errors.DescriptorError;
/// Combined non-allocation error set (`ContextError || DescriptorError ||
/// IdentifierError || LiteralError || ValidationError`).
pub const Error = errors.Error;
