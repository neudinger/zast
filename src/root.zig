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
//! 3. Emit through the unified `AstContext` facade: `emitChecked` / `emitCheckedWithOptions`
//!    (fail-closed preflight validation) or unchecked `emitDecl`, `emitNode`, `emitType`,
//!    and `emitMember`, passing the allocator.
//! 4. Finalize with `finishOwned` (returns single-owner `OwnedAst`) and `renderAlloc`.
//!    Legacy `.{}` setup with manual `.root` reservation and `finish` remains supported.
//!
//! Use exactly the Zig version required by `build.zig.zon` and checked by
//! `build.zig`; the emitters construct that compiler's AST layouts directly.
//!
//! ## Construct descriptions
//!
//! Descriptors are ordinary Zig values, for example
//! `const status: zast.Container = .{ .kind = .{ .@"enum" = .{} } };`.
//! Arena-allocated descriptors can be created directly with `arena.create(T)`
//! or through `Builder`.
//!
//! `AstContext` is the single public emission facade, accepting descriptor values
//! or single-item pointers: `emitChecked` / `emitCheckedWithOptions` and `emitDecl`
//! emit and register named root declarations; `emitMember`, `emitType`, and
//! `emitNode` emit child nodes without root registration. Their caller must attach
//! returned child nodes to an enclosing node in the same context and emit
//! surrounding tokens in order.
//!
//! ## Choose a component
//!
//! | Component | Use it to describe |
//! | --- | --- |
//! | `Expression` | Values, operators, types, calls, initializers, `\\`, `error.E`, `unreachable` |
//! | `Field` | A container field (`comptime`, `align`, `///` doc comments) and value |
//! | `Declaration` | Named `const`/`var` (`export`/`extern`/`threadlocal`/clauses) & `Test` |
//! | `Container` | Structs, unions, and enums with `//!` doc comments, fields, decls, and `test` |
//! | `FunctionDeclaration` | Functions & function types (`...`, `align`/`addrspace`/`linksection`) |
//! | `Block` | Statement blocks, compound assign, `comptime`, `defer`/`errdefer`, labels |
//! | `ControlFlow` | `if`, value `if`, `for`, `inline for`, `while`, `switch`, and labels |
//! | `Identifier` | Safe identifier escaping, validation, and deterministic `NameScope` |
//! | `Literal` | Wide/signed integer, bigint, string, char, and primitive literal helpers |
//! | `Builder` | Optional arena-backed owning convenience facade over standard descriptors |
//! | `Diagnostics` | Structured diagnostic codes, graph paths, and owned formatted messages |
//! | `Validation` | Preflight `O(|V| + |E|)` DAG validation and post-emission AST invariants |
//! | `AstContext` | Unmanaged token, source, node, and extra-data storage for one file |
//!
//! `FunctionDeclaration` supports `FunctionDeclaration.Modifier` (`inline`,
//! `noinline`, `export`, `extern`), `noalias` parameters, `align`/`callconv`
//! clauses, and inferred error sets (`!T`). `Container` supports
//! `packed struct(T)` explicit backing types, tagged/untagged unions, and enums.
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
//! | `Container` | Struct/union/enum backing types, field types/contiguity, decls, and methods |
//! | `FunctionDeclaration` | Modifiers, clauses, `extern` bodies, `noalias`/`comptime`, params |
//! | `ControlFlow` | `for` counts, invalid branches, and `switch` prongs |
//!
//! Borrowed descriptor literals neither allocate nor validate on construction;
//! `Builder` validates token spellings (and function headers in `Builder.func`)
//! while cloning into its arena. All public non-allocation error sets
//! live in `errors.zig` and are re-exported here (`IndexError`, `ContextError`,
//! `DeclarationError`, `ContainerError`, `FunctionError`, `ControlFlowError`,
//! `IdentifierError`, `LiteralError`, `ValidationError`, `DescriptorError`,
//! `EmitError`, and `Error`). Unchecked `AstContext.emitDecl`, `emitMember`,
//! `emitType`, and `emitNode` recheck current borrowed inputs without walking
//! the full child graph first, so allocation, child validation, and mid-emission
//! `ParameterCountMismatch` errors can leave partial output.
//! `AstContext.emitChecked` and `emitCheckedWithOptions` run preflight
//! `Validation.validate` before mutating the context (leaving `state`
//! and buffers untouched on preflight failure) and poison `state` to `.failed`
//! on mid-emission failure. `finishOwned` and `finish` run zero-allocation
//! `Validation.validateAstInvariants` before transferring buffers. `Field`
//! supplies syntax without additional emitter checks.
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
/// Unified `struct`, `union`, and `enum` container descriptions with members.
pub const Container = @import("Container.zig");
/// Function descriptions with `FunctionDeclaration.Modifier`, `noalias`, `align`/`callconv`,
/// inferred error sets (`!T`), and prototype, container member, and root emission.
pub const FunctionDeclaration = @import("FunctionDeclaration.zig");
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
/// Declaration descriptor validation error set (`InvalidComptimeDeclaration`,
/// `InvalidDeclaration`).
pub const DeclarationError = errors.DeclarationError;
/// Function descriptor validation and emission error set (`MissingParameterName`,
/// `InvalidFunctionModifier`, `UnexpectedFunctionBody`, `ParameterCountMismatch`).
pub const FunctionError = errors.FunctionError;
/// Container descriptor validation and emission error set (`InvalidComptimeDeclaration`,
/// `InvalidDeclaration`, `MissingBackingType`, `MissingFieldType`,
/// `NonContiguousFields`, `UnexpectedBackingType`, `InvalidFieldQualifier`,
/// `MissingParameterName`, `InvalidFunctionModifier`, `UnexpectedFunctionBody`,
/// `ParameterCountMismatch`).
pub const ContainerError = errors.ContainerError;
/// Control-flow descriptor validation error set (`EmptyForInputs`, `CaptureCountMismatch`,
/// `InvalidBranchStatement`, `InvalidSwitchProng`).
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
/// `UnexpectedBackingType`, `MissingParameterName`, `InvalidFunctionModifier`,
/// `UnexpectedFunctionBody`, `ParameterCountMismatch`, `EmptyForInputs`,
/// `CaptureCountMismatch`, `InvalidBranchStatement`, `InvalidSwitchProng`).
pub const DescriptorError = errors.DescriptorError;
/// Combined error set returned by standard `zast` descriptor emitters
/// (`std.mem.Allocator.Error || ContextError || DescriptorError`).
pub const EmitError = errors.EmitError;
/// Combined non-allocation error set (`ContextError || DescriptorError ||
/// IdentifierError || LiteralError || ValidationError`).
pub const Error = errors.Error;
