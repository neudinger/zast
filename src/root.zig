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
//! 3. Emit through the unified `AstContext` facade: `emitRoot` (`.decl`,
//!    `.@"test"`, `.doc`, with fail-closed preflight validation by default or
//!    `.{ .validation = null }` for unchecked emission), the `emitChecked`
//!    shorthand, or `emitChild` (`.node`, `.type_expr`, `.member`), passing the
//!    allocator.
//! 4. Finalize with `finishOwned` (returns single-owner `OwnedAst`) and `renderAlloc`.
//!    Legacy `.{}` setup with manual `.root` reservation via `AstContext.Emitter`
//!    and `finish` remains supported.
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
//! or single-item pointers: `emitRoot` and `emitChecked` emit and register
//! file-scope items (declarations, `test` blocks, and `//!` container docs);
//! `emitChild` emits child nodes (`.member`, `.type_expr`, `.node`) without root
//! registration. Their caller must attach returned child nodes to an enclosing
//! node in the same context and emit surrounding tokens in order.
//!
//! | Entry point | Purpose |
//! | --- | --- |
//! | `AstContext.emitRoot` | File-scope `.decl`, `.@"test"`, or `.doc` with `EmitOptions` |
//! | `AstContext.emitChecked` | Checked `.decl` shorthand using default `Validation.Options` |
//! | `AstContext.emitChild` | Unregistered `.node`, `.type_expr`, or `.member` child emission |
//! | `AstContext.emitComment` | Checked non-token `//` line comments in `source` |
//! | `AstContext.emitter` | Stack-local `Emitter` cursor for low-level token/node writes |
//! | `AstContext.finishOwned` | Invariant-checked finalization returning single-owner `OwnedAst` |
//! | `AstContext.finishRenderAlloc` | Finalize via `finishOwned` and render formatted Zig source |
//! | `AstContext.finish` | Legacy finalization returning `std.zig.Ast` (separate source free) |
//!
//! ## Choose a component
//!
//! | Component | Use it to describe |
//! | --- | --- |
//! | `Expression` | Values, operators, `.postfix`, `.initializer`, `typeOf`, comptime helpers |
//! | `Field` | A container field (`comptime`, `align`, `///` doc comments) and value |
//! | `Declaration` | `const`/`var` (`export`/`extern`/`threadlocal`/clauses) & `Test` |
//! | `Container` | Structs, unions, and enums with `//!` doc comments, fields, decls, `test` |
//! | `FunctionDeclaration` | Functions & function types (`...`, `align`/`addrspace`/`linksection`) |
//! | `Block` | Statement blocks (10 statement forms, including inline `//` comments) |
//! | `ControlFlow` | `if`, value `if`, `for`, `inline for`, `while`, `switch`, and labels |
//! | `Identifier` | Safe identifier escaping, validation, and deterministic `NameScope` |
//! | `Literal` | Wide/signed int, `float`, bigint, string, char, and primitive literal helpers |
//! | `Builder` | Arena-backed facade: combinators, scoped builders, `typeOf`, `create`/`make` |
//! | `FileBuilder` | Optional single-file facade unifying `Builder`, `AstContext`, and imports |
//! | `Validation` | Preflight `O(|V| + |E|)` DAG validation, `Diagnostics`, & AST invariants |
//! | `Diagnostics` | Re-export of `Validation.Diagnostics` (codes, graph paths, formatted errors) |
//! | `AstContext` | Unmanaged token, source, node, and extra-data storage for one file |
//!
//! `FunctionDeclaration` supports `FunctionDeclaration.Modifier` (`inline`,
//! `noinline`, `export`, `extern`), `...` varargs, `noalias` parameters,
//! `align`/`addrspace`/`linksection`/`callconv` clauses, and inferred error sets
//! (`!T`). `Container` supports `packed struct(T)` explicit backing types,
//! tagged/untagged unions, and enums. `Block.Statement` covers the 10 Zig block
//! statement forms (including inline `//` `.comment` lines); `return`, `break`,
//! `continue`, `block`, and `switch` live on `Expression` (and embed via
//! `Block.Statement.expression`).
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
//! and reacquire buffer views after recursive emission. Direct writes to public
//! context buffers can bypass checked `emitRoot` guarantees.
//!
//! ## Validation and errors
//!
//! | Component | Checks performed before its own syntax is written |
//! | --- | --- |
//! | `AstContext` (lifecycle) | `MissingRootNode`, `InvalidRootNode`, `InvalidLifecycle` |
//! | `AstContext` (storage) | `IndexOverflow`, `MissingTokenSpelling`, `InvalidAstInvariant` |
//! | `Validation` | Cycles, depth/node/byte budgets, spellings, pointer/enum rules, opaque policy |
//! | `Declaration` | `InvalidComptimeDeclaration`, `InvalidDeclaration` (clauses/tests) |
//! | `Container` | Struct/union/enum backing types, field types/qualifiers/contiguity, members |
//! | `FunctionDeclaration` | Modifiers, clauses, `extern` bodies, `noalias`/`comptime`, params |
//! | `ControlFlow` | `for` counts, invalid branches, and `switch` prongs |
//!
//! Borrowed descriptor literals neither allocate nor validate on construction;
//! `Builder` validates leaf spellings and `extern` library strings with zero
//! allocations before cloning into its arena. All public non-allocation error sets
//! live in `errors.zig` and are re-exported here (`IndexError`, `ContextError`,
//! `DescriptorError`, `IdentifierError`, `LiteralError`, `GraphError`,
//! `ValidationError`, `EmitError`, and `Error`). Unchecked `AstContext.emitRoot(..., .{ .validation =
//! null })` and `emitChild` recheck current borrowed inputs without walking the
//! full child graph first, so allocation, child validation, and mid-emission
//! `ParameterCountMismatch` errors can leave partial output.
//! Checked `AstContext.emitRoot` and `emitChecked` run preflight `Validation.validate`
//! before mutating the context (leaving `state` and buffers untouched on preflight
//! failure) and poison `state` to `.failed` on mid-emission failure. For pipelines
//! accepting untrusted descriptor graphs or external text, pass
//! `Validation.Options{ .opaque_policy = .reject, .strict_unicode = true }` via
//! `emitRoot` so custom opaque emitters, raw invalid UTF-8, and Trojan-Source Bidi
//! controls cannot bypass validation. `finishOwned` and `finish` run zero-allocation
//! `Validation.validateAstInvariants` before transferring buffers. `Field` supplies
//! syntax without additional emitter checks.
//!
//! Input formats such as JSON belong to the calling application. These
//! components accept Zig descriptions independently of how they were obtained.
//! Rendering formats syntax; compile the generated Zig to check its semantics.

const errors = @import("errors.zig");

/// Owned AST buffers with checked lifecycle, `OwnedAst` cleanup, and bounds guards.
pub const AstContext = @import("AstContext.zig");
/// Borrowed value, operator, postfix, initializer, and type expressions with grouping.
pub const Expression = @import("Expression.zig").Expression;
/// Borrowed field name, optional type, qualifiers (`comptime`, `align`), and value.
pub const Field = @import("Field.zig");
/// Named `const`/`var` declarations (`export`/`extern`/`threadlocal`/clauses),
/// `Kind`, `Visibility`, `Target`, `Declaration.Local`, and `Declaration.Test`.
pub const Declaration = @import("Declaration.zig");
/// Statement lists for function bodies and nested scopes; exposes `Block.Statement`
/// (including inline `//` `.comment` lines), `Block.Jump`, `Block.Assignment`, and
/// `Block.CompoundAssignOperator`.
pub const Block = @import("Block.zig");
/// Control-flow descriptors for `if`, `for`, `while`, `switch`, and value expressions.
pub const ControlFlow = @import("ControlFlow.zig");
/// Unified `struct`, `union`, and `enum` container descriptions with members.
pub const Container = @import("Container.zig");
/// Function descriptions with `FunctionDeclaration.Modifier`, `...` varargs, `noalias`,
/// `align`/`addrspace`/`linksection`/`callconv`, inferred error sets (`!T`), and emission.
pub const FunctionDeclaration = @import("FunctionDeclaration.zig");
/// Safe Zig identifier escaping, single-token validation, and deterministic `NameScope`.
pub const Identifier = @import("Identifier.zig");
/// Safe typed literal constructors and single-token validators for `Expression`.
pub const Literal = @import("Literal.zig");
/// Optional arena-backed owning facade with combinators, scoped builders, `typeOf`,
/// and concrete `expr`/`stmt`/`create`/`make`.
pub const Builder = @import("Builder.zig");
/// Optional single-file facade unifying `Builder`, `AstContext`, and deduplicated imports.
pub const FileBuilder = @import("FileBuilder.zig");
/// Preflight `O(|V| + |E|)` descriptor-graph validator, `Diagnostics`, and AST invariants.
pub const Validation = @import("Validation.zig");
/// Structured validation diagnostic codes, graph paths, and owned formatted diagnostics
/// (re-exported from `Validation.Diagnostics`).
pub const Diagnostics = Validation.Diagnostics;

/// Capacity and index-bound error set (`IndexOverflow`).
pub const IndexError = errors.IndexError;
/// `AstContext` lifecycle, root-node, spelling, invariant, and bounds error set
/// (`IndexOverflow`, `MissingRootNode`, `InvalidRootNode`, `InvalidLifecycle`,
/// `MissingTokenSpelling`, `InvalidAstInvariant`).
pub const ContextError = errors.ContextError;
/// Identifier escaping, validation, and scope error set (`EmptyIdentifier`,
/// `InvalidIdentifier`).
pub const IdentifierError = errors.IdentifierError;
/// Literal formatting and validation error set (`InvalidLiteral`).
pub const LiteralError = errors.LiteralError;
/// Descriptor pointer-graph traversal error set (`CycleDetected`, `DepthLimitExceeded`).
pub const GraphError = errors.GraphError;
/// Preflight descriptor graph validation error set (`CycleDetected`,
/// `DepthLimitExceeded`, `NodeBudgetExceeded`, `ByteBudgetExceeded`,
/// `OpaqueDescriptorUnchecked`, `UnsupportedPointerQualifier`, `UnexpectedEnumFieldType`).
pub const ValidationError = errors.ValidationError;
/// Flat descriptor validation and emission error set across declarations, functions,
/// containers, control flow, and builder combinators (`InvalidComptimeDeclaration`,
/// `InvalidDeclaration`, `MissingParameterName`, `InvalidFunctionModifier`,
/// `UnexpectedFunctionBody`, `ParameterCountMismatch`, `MissingBackingType`,
/// `MissingFieldType`, `NonContiguousFields`, `UnexpectedBackingType`,
/// `InvalidFieldQualifier`, `EmptyForInputs`, `CaptureCountMismatch`,
/// `InvalidBranchStatement`, `InvalidSwitchProng`, `EmptyOperandList`).
pub const DescriptorError = errors.DescriptorError;
/// Combined error set returned by standard `zast` descriptor emitters
/// (`std.mem.Allocator.Error || ContextError || DescriptorError`).
pub const EmitError = errors.EmitError;
/// Combined non-allocation error set (`ContextError || DescriptorError ||
/// IdentifierError || LiteralError || ValidationError`).
pub const Error = errors.Error;
