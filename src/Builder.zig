//! Optional arena-backed owning convenience facade that constructs ordinary `zast` descriptors.
//!
//! `Builder` does not introduce a second AST or emitter system: every method returns standard
//! `zast` descriptors (`*const Expression`, `*const FunctionDeclaration`, `Block.Statement`,
//! `*const Container`, etc.) that emit directly through `AstContext.emitChecked` or `emitRoot`.
//!
//! ## Ownership and lifetimes
//!
//! `Builder` is a single-owner, non-copyable-by-convention wrapper around a
//! `std.heap.ArenaAllocator` and an arena-backed `Identifier.NameScope`.
//!
//! - Every owning constructor deeply copies strings, slices, nested expressions, statements,
//!   blocks, parameters, fields, members, and declarations into the arena so mutating or popping
//!   caller stack buffers afterward never alters built descriptors.
//! - Every descriptor and slice allocated by `Builder` is tracked in an internal ownership set,
//!   keeping pointers address-stable and reusing already-owned subtrees, shared slices, and DAG
//!   expressions in `O(1)` without exponential re-cloning. Shared pointers and slices inside
//!   externally supplied DAGs are memoized within each call.
//! - Scoped builders (`blockBuilder`, `containerBuilder`, `switchBuilder`) are stack-local
//!   cursors backed by the parent arena and require no separate `deinit`. Passing `&block_builder`
//!   to `body` or `func` on the same `Builder` freezes its accumulated slice cleanly. Note that
//!   `containerBuilder` borrows its initial `kind` and `doc_comment` until `finish()` validates
//!   and clones them into the arena; likewise, `BlockBuilder.label` and `SwitchBuilder.label`
//!   are borrowed until `finish()` or `body()` validates and clones them.
//! - Opaque `Expression.type_description` payloads (from `Expression.fromType`) retain their
//!   descriptor pointer; pass descriptors allocated by this `Builder` or keep custom descriptors
//!   alive until emission completes.
//! - `boolean`, `nullExpr`, and `undefExpr` return static, address-stable `*const Expression`
//!   pointers with zero allocation and cannot fail.
//! - `deinit` and `reset` invalidate every arena-backed pointer, slice, and fresh name
//!   previously returned by the builder (and `reset` clears the embedded `NameScope`).
//!
//! ## Combinators, scoped builders, `typeOf`, and universal constructors
//!
//! - **Combinators:**
//!   - Types: `ptr`, `slice`, `manyPtr`, `cPtr`, `array`, `arraySentinel`, `opt`, `errSet`,
//!     `errUnion`, `fnType`, `typeOf`.
//!   - Expressions & access: `binary`, `unary`, `field`, `fieldPath`, `index`, `deref`,
//!     `unwrap`, `subslice`, `call`, `builtinCall`, `callField`, `path`, `foldBinary`,
//!     `structInit`, `arrayInit`, `ifExpr`, `tryExpr`, `orelseExpr`, `catchExpr`, `breakExpr`,
//!     `continueExpr`, `errorVal`, `unreachableExpr`, `comptimeExpr`, `blockExpr`,
//!     `importExpr`, `thisExpr`.
//!   - Statements & declarations: `stmtExpr`, `stmtDecl`, `stmtDeclRaw`,
//!     `stmtDeclWithOptions`, `stmtAssign`, `stmtOpAssign`, `stmtReturn`, `stmtIf`,
//!     `stmtWhile`, `stmtFor`, `stmtDefer`, `stmtErrdefer`, `stmtComptime`, `stmtBreak`,
//!     `stmtContinue`, `stmtBlock`, `body`, `cap`, `contAssign`, `contOpAssign`, `forExpr`,
//!     `forRange`, `switchRange`, `param`, `decl`, `func`, `testDecl`, `testDeclIdent`,
//!     `externLib`.
//!   Operands normalize `Expression`, `*const Expression`, `*Expression`, `*const Container`,
//!   `*Container`, `*const FunctionDeclaration`, `*FunctionDeclaration`, `bool`, integer, and
//!   finite float values automatically while rejecting ambiguous raw strings and bare enum
//!   literals at compile time. Note: passing a `*const FunctionDeclaration` in operand position
//!   coerces it to a bare function type (`Expression.function_type`, ignoring `body` and
//!   requiring type-legal clauses); prefer `fnType` when building function types directly.
//! - **Scoped builders** (`blockBuilder`, `containerBuilder`, `switchBuilder`) build
//!   multi-statement blocks (including `if`/`while`/`for`/`defer`/`errdefer`/`comptime`/
//!   `break`/`continue`/`block`), `struct`/`enum`/`union` containers, and `switch` expressions
//!   ergonomically with frozen immutable output slices. `BlockBuilder.let`, `letTyped`,
//!   `varDecl`, and `localDecl` escape names directly without reserving in `NameScope`; use
//!   `letFresh` or `reserveName` for deterministic collision avoidance.
//! - **Identifier escaping note:** `Builder.ident("u32")` escapes Zig primitive type names to
//!   `@"u32"` (for safe user-supplied variable names). For Zig primitive types (`"u32"`,
//!   `"usize"`, `"bool"`, `"void"`, `"type"`) or the discard `"_"`, use `Expression.ident("u32")`,
//!   `Builder.identRaw("u32")`, or `Builder.typeOf(u32)`.
//! - **Type reflection & literals:** `typeOf` reflects concrete portable Zig types into type
//!   expressions; `ident`/`enumLit`/`errorVal` escape raw names explicitly; `identRaw` validates
//!   pre-formatted spellings verbatim; `uint`/`uintHex`/`int`/`float`/`bigUint*`/`string`/`char`
//!   format typed literals safely.
//! - **Concrete universal constructors** (`expr`, `stmt`, `create`, `make`) accept exact `zast`
//!   descriptor and variant payload types directly for full ZLS/IDE field completion. They
//!   pre-check flat leaf spellings before allocating child slices or boxing pointers, and
//!   validate nested fields in one cloning pass without auto-escaping or double-escaping. On a
//!   nested failure, the failing descriptor is never registered in `owned_ptrs` and no memory
//!   leaks, though valid sibling subtrees already cloned in the same call remain in the arena
//!   until `reset` or `deinit` (avoid looping over invalid external inputs without `reset`).
//!
//! ## Example
//!
//! Inside a function with `allocator` and `const zast = @import("zast");`:
//!
//! ```zig
//! var builder = zast.Builder.init(allocator);
//! defer builder.deinit();
//!
//! const field_ty = try builder.ident("Field");
//! const state = try builder.ident("state");
//! const next_val = try builder.ident("next_value");
//! var block = builder.blockBuilder(null);
//! const mul_expr = try builder.callField(field_ty, "mul", .{ state, state });
//! const square = try block.let("square", mul_expr);
//! try block.ret(try builder.callField(field_ty, "sub", .{ next_val, square }));
//! const eval_fn = try builder.func(&.{
//!     try builder.param("state", field_ty, .{}),
//!     try builder.param("next_value", field_ty, .{}),
//! }, field_ty, &block, .{});
//! // eval_fn describes:
//! // fn eval(state: Field, next_value: Field) Field {
//! //     const square = Field.mul(state, state);
//! //     return Field.sub(next_value, square);
//! // }
//! ```

const std = @import("std");
const descriptor_check = @import("descriptor_check.zig");
const errors = @import("errors.zig");
const Block = @import("Block.zig");
const Container = @import("Container.zig");
const ControlFlow = @import("ControlFlow.zig");
const Declaration = @import("Declaration.zig");
const expr_mod = @import("Expression.zig");
const FunctionDeclaration = @import("FunctionDeclaration.zig");
const Identifier = @import("Identifier.zig");
const Literal = @import("Literal.zig");
const Validation = @import("Validation.zig");
const Allocator = std.mem.Allocator;
const Expression = expr_mod.Expression;

const Builder = @This();

/// Combined error set for descriptor construction, deep cloning, and validation.
pub const BuildError =
    Allocator.Error || errors.IdentifierError || errors.LiteralError || errors.GraphError;

const max_clone_depth = (Validation.Options{}).max_depth;

const AllocError = Allocator.Error;
const ExprPtr = *const Expression;
const Stmt = Block.Statement;
const BinOp = Expression.BinaryOperator;
const UnaryOp = Expression.UnaryOperator;
const AssignOp = Block.CompoundAssignOperator;
const PostfixOp = Expression.Postfix.Operation;
const InitField = Expression.InitializerField;
const InitEntries = @FieldType(Expression.Initializer, "entries");
const Param = FunctionDeclaration.Parameter;
const Member = Container.Member;
const BindingKind = Declaration.Kind;
const IdentError = AllocError || errors.IdentifierError;
const LitError = AllocError || errors.LiteralError;
const FreshError = IdentError || errors.IndexError;
const FuncError = BuildError || errors.DescriptorError;
const ForStmtError = FuncError || errors.IndexError;
const FreshBuildError = BuildError || errors.IndexError;
const NodeKey = descriptor_check.NodeKey;
const CloneMemo = NodeKey.Map(usize);
const true_expr: Expression = Literal.boolean(true);
const false_expr: Expression = Literal.boolean(false);
const unreachable_expr: Expression = .unreachable_literal;

/// Options for `Builder.ptr` (`*T` with optional qualifiers).
pub const PtrOptions = struct {
    /// Whether the pointee is `const` (`*const T`).
    is_const: bool = false,
    /// Whether the pointer carries the `volatile` qualifier.
    is_volatile: bool = false,
    /// Whether the pointer permits address zero (`allowzero`).
    is_allowzero: bool = false,
    /// Optional explicit alignment expression emitted as `align(expr)`.
    alignment: ?ExprPtr = null,
    /// Optional address-space expression emitted as `addrspace(expr)`.
    @"addrspace": ?ExprPtr = null,
};

/// Options for `Builder.cPtr` (`[*c]T`; omits `allowzero`, which Zig forbids on C pointers).
pub const CPtrOptions = struct {
    /// Whether the pointee is `const` (`[*c]const T`).
    is_const: bool = false,
    /// Whether the pointer carries the `volatile` qualifier.
    is_volatile: bool = false,
    /// Optional explicit alignment expression emitted as `align(expr)`.
    alignment: ?ExprPtr = null,
    /// Optional address-space expression emitted as `addrspace(expr)`.
    @"addrspace": ?ExprPtr = null,
};

/// Options for `Builder.slice` and `Builder.manyPtr` (`[]T`, `[*]T`, `[:sentinel]const T`,
/// with optional `volatile`, `allowzero`, `align`, and `addrspace` qualifiers).
pub const SliceOptions = struct {
    /// Whether pointee elements are `const`.
    is_const: bool = false,
    /// Whether the pointer/slice carries the `volatile` qualifier.
    is_volatile: bool = false,
    /// Whether the pointer/slice permits address zero (`allowzero`).
    is_allowzero: bool = false,
    /// Optional explicit alignment expression emitted as `align(expr)`.
    alignment: ?ExprPtr = null,
    /// Optional address-space expression emitted as `addrspace(expr)`.
    @"addrspace": ?ExprPtr = null,
    /// Optional sentinel expression emitted as `[:sentinel]T` or `[*:sentinel]T`.
    sentinel: ?ExprPtr = null,
};

/// Alias of `SliceOptions` for `Builder.manyPtr` (`[*]T` / `[*:sentinel]T` with qualifiers).
pub const ManyPtrOptions = SliceOptions;

/// Options for `Builder.fnType` (`fn (...) [callconv(...)] ReturnType`).
pub const FnTypeOptions = struct {
    /// Whether the parameter list ends with C-style `...` varargs.
    is_var_args: bool = false,
    /// Optional calling-convention clause expression (`callconv(expr)`).
    calling_convention: ?ExprPtr = null,
};

/// Options for `Builder.stmtDeclWithOptions` and `BlockBuilder.localDecl`.
pub const LocalDeclOptions = struct {
    /// When `true`, emit `comptime var` (valid only on local `.variable` bindings).
    is_comptime: bool = false,
    /// Optional explicit alignment clause expression (`align(expr)`).
    alignment: ?ExprPtr = null,
};

/// Options for `Builder.ifExpr`, `Builder.stmtIf`, and `BlockBuilder.ifStmt`.
pub const IfOptions = struct {
    /// Optional `|val|` or `|*val|` payload capture (build via `Builder.cap` for raw names).
    payload_capture: ?ControlFlow.Capture = null,
    /// Optional `|err|` capture on the `else` branch (pre-escaped capture spelling; use
    /// `escapeCapture` for raw names). Rejected with `error.InvalidDeclaration` when
    /// `else_body` is `null` in `stmtIf`/`ifStmt`.
    else_capture: ?[]const u8 = null,
};

/// Options for `Builder.stmtWhile` and `BlockBuilder.whileStmt`.
pub const WhileOptions = struct {
    /// Optional loop label (`label: while (...)`; pre-escaped binding spelling).
    label: ?[]const u8 = null,
    /// When `true`, emit `inline while`.
    is_inline: bool = false,
    /// Optional `|val|` or `|*val|` payload capture.
    payload_capture: ?ControlFlow.Capture = null,
    /// Optional `: (continue_expression)` step (build via `contAssign`/`contOpAssign`).
    continue_expression: ?*const ControlFlow.ContinueExpression = null,
    /// Optional `|err|` capture on `else_body` (pre-escaped capture spelling; rejected with
    /// `error.InvalidDeclaration` when `else_body` is `null`).
    else_capture: ?[]const u8 = null,
    /// Optional `else` branch executed when the loop terminates via `null`/error or normally.
    else_body: ?ControlFlow.Body = null,
};

/// Options for `Builder.stmtFor` and `BlockBuilder.forStmt`.
pub const ForOptions = struct {
    /// Optional loop label (`label: for (...)`; pre-escaped binding spelling).
    label: ?[]const u8 = null,
    /// When `true`, emit `inline for`.
    is_inline: bool = false,
    /// Optional `else` branch executed when the loop completes without `break`.
    else_body: ?ControlFlow.Body = null,
};

/// Options for `Builder.param` (`comptime` or `noalias` parameter qualifier).
pub const ParamOptions = struct {
    /// Optional `comptime` or `noalias` parameter qualifier (`.none` by default).
    qualifier: FunctionDeclaration.Qualifier = .none,
};

/// Options for `Builder.func` (doc comment, linkage/inline modifier, varargs, and clauses).
pub const FuncOptions = struct {
    /// Optional `///` doc-comment text attached to the function declaration.
    doc_comment: ?[]const u8 = null,
    /// Function linkage or inline modifier (`.none`, `.@"inline"`, `.@"noinline"`, `.@"export"`,
    /// or `.@"extern"`).
    modifier: FunctionDeclaration.Modifier = .none,
    /// Whether the parameter list ends with C-style `...` varargs.
    is_var_args: bool = false,
    /// Optional alignment clause expression (`align(expr)`).
    alignment: ?ExprPtr = null,
    /// Optional address-space clause expression (`addrspace(expr)`).
    @"addrspace": ?ExprPtr = null,
    /// Optional link-section clause expression (`linksection(expr)`).
    @"linksection": ?ExprPtr = null,
    /// Optional calling-convention clause expression (`callconv(expr)`).
    calling_convention: ?ExprPtr = null,
    /// Whether the return type uses an inferred error set (`!ReturnType`).
    inferred_error_set: bool = false,
};

/// Options for `Builder.decl` (doc comment, mutability, linkage modifier, `threadlocal`,
/// and alignment/address-space/link-section clauses).
pub const DeclOptions = struct {
    /// Optional `///` doc-comment text attached to the declaration.
    doc_comment: ?[]const u8 = null,
    /// `.constant` (`const`, default) or `.variable` (`var`).
    kind: BindingKind = .constant,
    /// Global linkage modifier (`.none`, `.@"export"`, or `.@"extern"`).
    modifier: Declaration.Modifier = .none,
    /// When `true`, emit `threadlocal` before `var` (global `.variable` bindings only).
    is_threadlocal: bool = false,
    /// Optional alignment clause expression (`align(expr)`).
    alignment: ?ExprPtr = null,
    /// Optional address-space clause expression (`addrspace(expr)`).
    @"addrspace": ?ExprPtr = null,
    /// Optional link-section clause expression (`linksection(expr)`).
    @"linksection": ?ExprPtr = null,
};

/// Options for `Builder.structInit` and `Builder.arrayInit`.
pub const InitOptions = struct {
    /// Append a trailing comma after the final non-empty entry (multiline formatting).
    trailing_comma: bool = false,
};

/// Internal backing arena owning every string, slice, and descriptor allocated by this builder.
/// Prefer `Builder` methods (`reset`, `deinit`, `allocator`) over mutating directly.
arena: std.heap.ArenaAllocator,
/// Internal arena-backed deterministic fresh-name scope cleared automatically by `reset` and
/// `deinit`; do not mutate with an external allocator.
scope: Identifier.NameScope = .empty,
/// Internal set of immutable arena-owned descriptors and slices already validated and owned.
owned_ptrs: NodeKey.Map(void) = .empty,
/// Internal reusable arena-backed per-call memoization table for shared external pointers.
clone_memo: CloneMemo = .empty,
/// Monotonically incremented on every `reset`/`deinit` so facades (such as `FileBuilder`) can
/// detect invalidated arena handles without dangling.
reset_epoch: usize = 0,

/// Stack-allocated statement accumulator backed by a parent `Builder`'s arena.
///
/// Requires no separate `deinit`: all appended statements and expressions live in `builder`'s
/// arena and are released when `builder.deinit()` or `builder.reset(...)` runs. `let` and
/// `varDecl` escape names directly without reserving them in `builder.scope` (matching
/// `Builder.stmtDecl`); use `letFresh` or `builder.reserveName` for collision-free names.
pub const BlockBuilder = struct {
    const Self = @This();

    /// Parent `Builder` whose arena owns all accumulated statements and expressions.
    builder: *Builder,
    /// Optional borrowed block label validated and arena-cloned by `finish()` (null if unlabeled).
    label: ?[]const u8 = null,
    /// Internal arena-backed statement buffer accumulated until `finish()` or `body()`.
    /// Prefer `BlockBuilder` methods; `finish()` freezes a snapshot copy.
    list: std.ArrayList(Stmt) = .empty,

    fn push(self: *Self, statement: Stmt) AllocError!void {
        try self.list.append(self.builder.allocator(), statement);
    }

    fn pushLocal(
        self: *Self,
        kind: BindingKind,
        escaped_name: []const u8,
        type_expr: anytype,
        value: anytype,
        options: anytype,
    ) (if (@TypeOf(options) == void) BuildError else FuncError)!ExprPtr {
        const decl_stmt = try self.builder.makeLocalDecl(
            kind,
            escaped_name,
            type_expr,
            value,
            options,
        );
        const ident_ref = try self.builder.box(Expression{ .identifier = escaped_name });
        try self.push(decl_stmt);
        return ident_ref;
    }

    /// Emit `const <escaped raw_name> = <value>;` and return `*const Expression` referencing it.
    /// Does not reserve in `builder.scope`; use `letFresh` for automatic fresh names.
    pub fn let(self: *Self, raw_name: []const u8, value: anytype) BuildError!ExprPtr {
        return self.pushLocal(.constant, try self.builder.escape(raw_name), null, value, {});
    }

    /// Allocate a fresh `{raw_prefix}_{n}` name, emit `const {name} = <value>;`, and return its
    /// `*const Expression` handle.
    pub fn letFresh(self: *Self, raw_prefix: []const u8, value: anytype) FreshBuildError!ExprPtr {
        return self.pushLocal(.constant, try self.builder.freshName(raw_prefix), null, value, {});
    }

    /// Emit `var <escaped raw_name>[: type_expr] = <value>;` and return its `*const Expression`.
    /// Does not reserve in `builder.scope`.
    pub fn varDecl(
        self: *Self,
        raw_name: []const u8,
        type_expr: anytype,
        value: anytype,
    ) BuildError!ExprPtr {
        return self.pushLocal(.variable, try self.builder.escape(raw_name), type_expr, value, {});
    }

    /// Emit `const <escaped raw_name>: <type_expr> = <value>;` and return its identifier handle.
    /// Does not reserve in `builder.scope`.
    pub fn letTyped(
        self: *Self,
        raw_name: []const u8,
        type_expr: anytype,
        value: anytype,
    ) BuildError!ExprPtr {
        return self.pushLocal(.constant, try self.builder.escape(raw_name), type_expr, value, {});
    }

    /// Emit a local `const`/`var` declaration with `LocalDeclOptions` (`is_comptime`, `alignment`)
    /// and return its `*const Expression` identifier handle.
    pub fn localDecl(
        self: *Self,
        kind: BindingKind,
        raw_name: []const u8,
        type_expr: anytype,
        value: anytype,
        options: LocalDeclOptions,
    ) FuncError!ExprPtr {
        return self.pushLocal(kind, try self.builder.escape(raw_name), type_expr, value, options);
    }

    /// Append a standalone expression statement (`value;`), accepting expression operands,
    /// `Block`, or `BlockBuilder`.
    pub fn expr(self: *Self, value: anytype) BuildError!void {
        return self.push(try self.builder.stmtExpr(value));
    }

    /// Append a plain assignment statement (`target = value;`).
    pub fn assign(self: *Self, target: anytype, value: anytype) BuildError!void {
        return self.push(try self.builder.stmtAssign(target, value));
    }

    /// Append a compound assignment statement (`target <operator>= value;`).
    pub fn opAssign(
        self: *Self,
        operator: AssignOp,
        target: anytype,
        value: anytype,
    ) BuildError!void {
        return self.push(try self.builder.stmtOpAssign(operator, target, value));
    }

    /// Append a `return;` or `return value;` statement.
    pub fn ret(self: *Self, value: anytype) BuildError!void {
        return self.push(try self.builder.stmtReturn(value));
    }

    /// Append a bare `return;` statement.
    pub fn retVoid(self: *Self) BuildError!void {
        return self.ret(null);
    }

    /// Append an `if (condition) [|cap|] then_body [else [|err|] else_body]` statement.
    pub fn ifStmt(
        self: *Self,
        condition: anytype,
        then_body: anytype,
        else_body: anytype,
        options: IfOptions,
    ) FuncError!void {
        return self.push(try self.builder.stmtIf(condition, then_body, else_body, options));
    }

    /// Append a `[label:] [inline] while (condition) [|cap|] [: (cont)] body [else ...]` statement.
    pub fn whileStmt(
        self: *Self,
        condition: anytype,
        loop_body: anytype,
        options: WhileOptions,
    ) FuncError!void {
        return self.push(try self.builder.stmtWhile(condition, loop_body, options));
    }

    /// Append a `[label:] [inline] for (inputs...) |captures...| body [else ...]` statement.
    pub fn forStmt(
        self: *Self,
        inputs: anytype,
        captures: []const ControlFlow.Capture,
        loop_body: anytype,
        options: ForOptions,
    ) ForStmtError!void {
        return self.push(try self.builder.stmtFor(inputs, captures, loop_body, options));
    }

    /// Append a `defer <body|stmt|expr>` statement.
    pub fn deferStmt(self: *Self, deferred_body: anytype) FuncError!void {
        return self.push(try self.builder.stmtDefer(deferred_body));
    }

    /// Append an `errdefer <body|stmt|expr>` statement (payload-less per Zig `0.17.0`).
    pub fn errdeferStmt(self: *Self, deferred_body: anytype) FuncError!void {
        return self.push(try self.builder.stmtErrdefer(deferred_body));
    }

    /// Append a `comptime <body|stmt|expr>` statement.
    pub fn comptimeStmt(self: *Self, comptime_body: anytype) FuncError!void {
        return self.push(try self.builder.stmtComptime(comptime_body));
    }

    /// Append a `break [:label] [value];` statement (`label` is a pre-escaped binding spelling).
    pub fn breakStmt(self: *Self, label: ?[]const u8, value: anytype) BuildError!void {
        return self.push(try self.builder.stmtBreak(label, value));
    }

    /// Append a `continue [:label] [value];` statement (`label` is a pre-escaped binding spelling).
    pub fn continueStmt(self: *Self, label: ?[]const u8, value: anytype) BuildError!void {
        return self.push(try self.builder.stmtContinue(label, value));
    }

    /// Append a nested `[label:] { ... }` block statement from a `Block` or `BlockBuilder`.
    pub fn blockStmt(self: *Self, block_or_builder: anytype) BuildError!void {
        return self.push(try self.builder.stmtBlock(block_or_builder));
    }

    /// Append one or more checked `//` inline comment lines inside this block.
    pub fn comment(self: *Self, text: []const u8) BuildError!void {
        return self.push(try self.builder.stmtComment(text));
    }

    /// Append a discard assignment statement (`_ = value;`).
    ///
    /// Normalizes `value` using standard `Builder` operand rules (`Expression`,
    /// `*const Expression`, `*Expression`, `*const Container`, `*const FunctionDeclaration`,
    /// `bool`, integer, or finite float) and deep-clones it into the parent builder's arena.
    pub fn discard(self: *Self, value: anytype) BuildError!void {
        return self.push(.{ .assignment = .{
            .target = Expression.ident("_"),
            .value = try self.builder.toExpr(value),
        } });
    }

    /// Validate, deep-clone, and append any `Block.Statement` to this block.
    pub fn append(self: *Self, statement: Stmt) BuildError!void {
        return self.push(try self.builder.cloneAs(Stmt, statement));
    }

    /// Return the accumulated arena-owned statement slice.
    pub fn statements(self: *const Self) []const Stmt {
        return self.list.items;
    }

    /// Validate and clone any `label`, freeze accumulated statements into an immutable
    /// arena-owned slice tracked in `builder`, and build an arena-owned `Block`.
    ///
    /// Subsequent mutations to this `BlockBuilder` cannot affect previously finished blocks.
    pub fn finish(self: *const Self) BuildError!Block {
        const label = try self.builder.cloneLabel(self.label);
        const frozen = try self.builder.freezeSlice(Stmt, self.list.items);
        return .{ .label = label, .statements = frozen };
    }

    /// Wrap `finish()` as a `ControlFlow.Body` (`.block`).
    pub fn body(self: *const Self) BuildError!ControlFlow.Body {
        return .{ .block = try self.finish() };
    }
};

/// Stack-allocated container member accumulator backed by a parent `Builder`'s arena.
///
/// Requires no separate `deinit`: call `finish()` to validate and arena-box the `*const Container`.
/// `kind` and `doc_comment` remain borrowed until `finish()` clones them into `builder`'s arena.
pub const ContainerBuilder = struct {
    const Self = @This();

    /// Parent `Builder` whose arena owns all accumulated members and the finished container.
    builder: *Builder,
    /// Target container kind (`struct`, `enum`, or `union`), borrowed until `finish()`.
    kind: Container.Kind,
    /// Optional `//!` container doc-comment text, borrowed until validated and cloned by `finish()`.
    doc_comment: ?[]const u8 = null,
    /// Internal arena-backed member buffer accumulated until `finish()`.
    /// Prefer `ContainerBuilder` methods; `finish()` freezes a snapshot copy.
    members: std.ArrayList(Member) = .empty,

    /// Optional field metadata (`doc_comment`, `is_comptime`, `alignment`).
    pub const FieldOptions = struct {
        /// Optional `///` doc-comment text attached to the field.
        doc_comment: ?[]const u8 = null,
        /// Whether the field is marked `comptime` (requires an auto struct and a default value).
        is_comptime: bool = false,
        /// Optional explicit field alignment expression (`align(expr)`).
        alignment: ?ExprPtr = null,
    };

    fn push(self: *Self, member: Member) AllocError!void {
        try self.members.append(self.builder.allocator(), member);
    }

    /// Append a container field, escaping `raw_name`.
    pub fn field(
        self: *Self,
        raw_name: []const u8,
        type_expr: anytype,
        default_val: anytype,
        options: FieldOptions,
    ) BuildError!void {
        return self.push(.{ .field = .{
            .doc_comment = try self.builder.cloneOptDoc(options.doc_comment),
            .is_comptime = options.is_comptime,
            .name = try self.builder.escape(raw_name),
            .type_expression = try self.builder.toOpt(Expression, type_expr),
            .alignment = try self.builder.toOpt(ExprPtr, options.alignment),
            .value = try self.builder.toOpt(Expression, default_val),
        } });
    }

    /// Append an enum tag field (`<escaped raw_name>[ = value],`).
    pub fn enumTag(self: *Self, raw_name: []const u8, value: anytype) BuildError!void {
        return self.field(raw_name, null, value, .{});
    }

    /// Append a `[pub] const <escaped raw_name>[: type_expr] = <value>;` member.
    pub fn constDecl(
        self: *Self,
        visibility: Declaration.Visibility,
        raw_name: []const u8,
        type_expr: anytype,
        value: anytype,
    ) BuildError!void {
        return self.push(.{ .declaration = .{
            .name = try self.builder.escape(raw_name),
            .declaration = try self.builder.box(Declaration{
                .type_expression = try self.builder.toOpt(Expression, type_expr),
                .value = try self.builder.toExpr(value),
            }),
            .visibility = visibility,
        } });
    }

    /// Append a `[pub] const`/`var` member with full `DeclOptions` (doc comments, linkage,
    /// `threadlocal`, and clauses).
    pub fn decl(
        self: *Self,
        visibility: Declaration.Visibility,
        raw_name: []const u8,
        type_expr: anytype,
        value: anytype,
        options: DeclOptions,
    ) FuncError!void {
        const escaped = try self.builder.escape(raw_name);
        return self.push(.{ .declaration = .{
            .name = escaped,
            .declaration = try self.builder.decl(type_expr, value, options),
            .visibility = visibility,
        } });
    }

    /// Append a `[pub] var <escaped raw_name>[: type_expr] = <value>;` member.
    pub fn varDecl(
        self: *Self,
        visibility: Declaration.Visibility,
        raw_name: []const u8,
        type_expr: anytype,
        value: anytype,
    ) FuncError!void {
        return self.decl(visibility, raw_name, type_expr, value, .{ .kind = .variable });
    }

    /// Append a nested `test ["name"] { ... }` member, auto-quoting non-null `raw_name`.
    pub fn testDecl(self: *Self, raw_name: ?[]const u8, statements: anytype) FuncError!void {
        return self.push(.{ .@"test" = try self.builder.testDecl(raw_name, statements) });
    }

    /// Append a nested `test <escaped raw_ident> { ... }` member.
    pub fn testDeclIdent(self: *Self, raw_ident: []const u8, statements: anytype) FuncError!void {
        return self.push(.{ .@"test" = try self.builder.testDeclIdent(raw_ident, statements) });
    }

    /// Append a `[pub] fn <escaped raw_name>(...)` member.
    pub fn method(
        self: *Self,
        visibility: Declaration.Visibility,
        raw_name: []const u8,
        params: []const Param,
        return_type: anytype,
        statements: anytype,
        options: FuncOptions,
    ) FuncError!void {
        return self.push(.{ .function = .{
            .name = try self.builder.escape(raw_name),
            .declaration = try self.builder.func(params, return_type, statements, options),
            .visibility = visibility,
        } });
    }

    /// Validate, deep-clone, and append any `Container.Member` (`field`, `declaration`,
    /// `function`, or `.@"test"`).
    pub fn addMember(self: *Self, member: Member) BuildError!void {
        return self.push(try self.builder.cloneAs(Member, member));
    }

    /// Finalize, validate, freeze accumulated members into an immutable arena-owned slice,
    /// and arena-box the accumulated `Container`.
    ///
    /// Subsequent mutations to this `ContainerBuilder` cannot affect previously finished
    /// containers.
    pub fn finish(self: *const Self) BuildError!*const Container {
        try descriptor_check.docComment(self.doc_comment);
        const kind = try self.builder.cloneAs(Container.Kind, self.kind);
        return self.builder.box(Container{
            .doc_comment = try self.builder.cloneOptDoc(self.doc_comment),
            .kind = kind,
            .members = try self.builder.freezeSlice(Member, self.members.items),
        });
    }
};

/// Stack-allocated `switch` prong accumulator backed by a parent `Builder`'s arena.
///
/// Requires no separate `deinit`: call `finish()` to validate `label`, freeze accumulated
/// prongs into an immutable arena-owned slice, and box the resulting `*const Expression`.
pub const SwitchBuilder = struct {
    const Self = @This();

    /// Options for `caseItems` and `elseCaseWith`.
    pub const ProngOptions = struct {
        /// When `true`, emit an `inline` switch prong.
        is_inline: bool = false,
    };

    /// Parent `Builder` whose arena owns all accumulated prongs and the finished switch.
    builder: *Builder,
    /// Optional borrowed switch label validated and cloned by `finish()`.
    label: ?[]const u8 = null,
    /// Normalized condition expression pointer.
    condition: ExprPtr,
    /// Internal arena-backed prong buffer accumulated until `finish()`.
    /// Prefer `SwitchBuilder` methods; `finish()` freezes a snapshot copy.
    prongs: std.ArrayList(ControlFlow.SwitchProng) = .empty,

    fn pushProng(
        self: *Self,
        items: ?[]const ControlFlow.SwitchCaseItem,
        capture: ?ControlFlow.Capture,
        body_val: anytype,
        options: ProngOptions,
    ) FuncError!void {
        const cloned_cap = try self.builder.cloneAs(?ControlFlow.Capture, capture);
        const norm_body = try self.builder.body(body_val);
        try descriptor_check.branchStatement(norm_body, false);
        try self.prongs.append(self.builder.allocator(), .{
            .is_inline = options.is_inline,
            .items = items,
            .capture = cloned_cap,
            .body = norm_body,
        });
    }

    /// Append a single-value prong (`value => body_val`).
    pub fn case(self: *Self, value: anytype, body_val: anytype) FuncError!void {
        return self.caseItems(.{value}, null, body_val, .{});
    }

    /// Append a multi-item prong (`[inline] item0, item1 => [|capture|] body_val`).
    ///
    /// `items` accepts a non-empty tuple, array, or slice of `ControlFlow.SwitchCaseItem`
    /// (for example from `Builder.switchRange`) or expression operands; empty `items` fails
    /// with `error.InvalidSwitchProng`.
    pub fn caseItems(
        self: *Self,
        items: anytype,
        capture: ?ControlFlow.Capture,
        body_val: anytype,
        options: ProngOptions,
    ) FuncError!void {
        const item_slice = try self.builder.toOwnedSlice(ControlFlow.SwitchCaseItem, items);
        if (item_slice.len == 0) return error.InvalidSwitchProng;
        return self.pushProng(item_slice, capture, body_val, options);
    }

    /// Append an inclusive range prong (`[inline] start...end => [|capture|] body_val`).
    pub fn caseRange(
        self: *Self,
        start: anytype,
        end: anytype,
        capture: ?ControlFlow.Capture,
        body_val: anytype,
        options: ProngOptions,
    ) FuncError!void {
        const range_item = try self.builder.switchRange(start, end);
        const owned = try self.builder.freezeSlice(ControlFlow.SwitchCaseItem, &.{range_item});
        return self.pushProng(owned, capture, body_val, options);
    }

    /// Append an `else => body_val` prong.
    pub fn elseCase(self: *Self, body_val: anytype) FuncError!void {
        return self.pushProng(null, null, body_val, .{});
    }

    /// Append an `[inline] else => [|capture|] body_val` prong.
    pub fn elseCaseWith(
        self: *Self,
        capture: ?ControlFlow.Capture,
        body_val: anytype,
        options: ProngOptions,
    ) FuncError!void {
        return self.pushProng(null, capture, body_val, options);
    }

    /// Validate and clone any `label`, freeze accumulated prongs into an immutable arena-owned
    /// slice, and return the boxed `Expression` (`.@"switch"`).
    ///
    /// Subsequent mutations to this `SwitchBuilder` cannot affect previously finished switches.
    pub fn finish(self: *const Self) BuildError!ExprPtr {
        const label = try self.builder.cloneLabel(self.label);
        const frozen = try self.builder.freezeSlice(ControlFlow.SwitchProng, self.prongs.items);
        const sw_ptr = try self.builder.box(ControlFlow.Switch{
            .label = label,
            .condition = self.condition,
            .prongs = frozen,
        });
        return self.builder.box(Expression{ .@"switch" = sw_ptr });
    }
};

/// Create a stack-local `BlockBuilder` accumulating statements into this builder's arena.
///
/// `label` is borrowed until `finish()` or `body()` validates and clones it into the arena.
pub fn blockBuilder(self: *Builder, label: ?[]const u8) BlockBuilder {
    return .{ .builder = self, .label = label };
}

/// Create a stack-local `ContainerBuilder` for any `struct`, `enum`, or `union` container.
///
/// `kind` and `doc_comment` are borrowed until `finish()` validates and clones them into the
/// arena.
pub fn containerBuilder(
    self: *Builder,
    kind: Container.Kind,
    doc_comment: ?[]const u8,
) ContainerBuilder {
    return .{ .builder = self, .kind = kind, .doc_comment = doc_comment };
}

/// Create a stack-local `SwitchBuilder` targeting normalized `condition`.
///
/// `label` is borrowed until `finish()` validates and clones it into the arena.
pub fn switchBuilder(
    self: *Builder,
    label: ?[]const u8,
    condition: anytype,
) BuildError!SwitchBuilder {
    return .{ .builder = self, .label = label, .condition = try self.toExprPtr(condition) };
}

/// Create a new owning builder backed by `backing_allocator`.
pub fn init(backing_allocator: Allocator) Builder {
    return .{ .arena = std.heap.ArenaAllocator.init(backing_allocator) };
}

/// Release every allocation owned by this builder, including its embedded `NameScope`.
///
/// Invalidates all arena-backed pointers, slices, and names previously returned by this builder.
/// Reinitializes the arena with its original backing allocator so repeated `deinit()` calls are
/// safe no-ops and the builder remains reusable.
pub fn deinit(self: *Builder) void {
    _ = self.reset(.free_all);
}

/// Reset the arena according to `mode` and clear the embedded `NameScope` and ownership set.
///
/// Invalidates all arena-backed pointers, slices, and names previously returned by this builder.
/// Returns `true` on success or `false` if shrinking memory failed (see `ArenaAllocator.reset`).
pub fn reset(self: *Builder, mode: std.heap.ArenaAllocator.ResetMode) bool {
    self.scope = .empty;
    self.owned_ptrs = .empty;
    self.clone_memo = .empty;
    self.reset_epoch +%= 1;
    return self.arena.reset(mode);
}

/// Return the builder's arena allocator for advanced callers constructing custom descriptors.
pub fn allocator(self: *Builder) Allocator {
    return self.arena.allocator();
}

/// Escape `raw_name` and reserve it in the builder's deterministic `NameScope`.
///
/// Returns an already-escaped spelling; pass it to `identRaw`, `expr`, `stmt`, `create`, or
/// `make` without double-escaping.
pub fn reserveName(self: *Builder, raw_name: []const u8) IdentError![]const u8 {
    return self.track(try self.scope.reserve(self.allocator(), raw_name));
}

/// Generate the next deterministic unused identifier `{raw_prefix}_{counter}` in this builder.
///
/// Returns an already-escaped spelling (for example `"tmp_0"` or `@"a-b_0"`); pass it to
/// `identRaw` or universal constructors without double-escaping.
pub fn freshName(self: *Builder, raw_prefix: []const u8) FreshError![]const u8 {
    return self.track(try self.scope.fresh(self.allocator(), raw_prefix));
}

/// Escape `raw_name` via `Identifier.escape` into the builder arena and register ownership.
pub fn escape(self: *Builder, raw_name: []const u8) IdentError![]const u8 {
    return self.track(try Identifier.escape(self.allocator(), raw_name, .{}));
}

/// Escape `raw_name` via `Identifier.escape` (preserving `"_"`) into the builder arena.
pub fn escapeCapture(self: *Builder, raw_name: []const u8) IdentError![]const u8 {
    const flags: std.zig.FormatId.Flags = .{ .allow_underscore = true };
    return self.track(try Identifier.escape(self.allocator(), raw_name, flags));
}

/// Allocate an escaped identifier expression from `raw_name` (`"const"` → `@"const"`).
///
/// Note: `Builder.ident` escapes Zig primitive names too (`Builder.ident("u32")` emits
/// `@"u32"`). For Zig primitive types (`"u32"`, `"usize"`, `"bool"`, `"void"`, `"type"`),
/// the discard `"_"`, or already-escaped names from `freshName`/`reserveName`, use
/// `Expression.ident("u32")`, `Builder.identRaw("u32")`, or `Builder.typeOf(u32)`.
pub fn ident(self: *Builder, raw_name: []const u8) IdentError!ExprPtr {
    return self.box(Expression{ .identifier = try self.escape(raw_name) });
}

/// Validate an already-formatted identifier `spelling` and allocate its `Expression`.
///
/// Preserves primitives (`"u32"`, `"type"`, `"bool"`, `"void"`, `"usize"`), discard `"_"`,
/// and pre-escaped `@"..."` spellings while rejecting keywords and multi-token input.
pub fn identRaw(self: *Builder, spelling: []const u8) IdentError!ExprPtr {
    try Identifier.validate(.identifier, spelling);
    return self.box(Expression{ .identifier = try self.dupeOwned(spelling) });
}

/// Allocate an enum literal `.name` expression, escaping `raw_name` into the arena.
pub fn enumLit(self: *Builder, raw_name: []const u8) IdentError!ExprPtr {
    return self.box(Expression{ .enum_literal = try self.escape(raw_name) });
}

/// Allocate a decimal nonnegative integer literal expression via `Literal.uint`.
pub fn uint(self: *Builder, value: anytype) AllocError!ExprPtr {
    return self.boxLiteral(try Literal.uint(self.allocator(), .decimal, value));
}

/// Allocate a `0x`-prefixed hexadecimal integer literal expression via `Literal.uint`.
pub fn uintHex(self: *Builder, value: anytype) AllocError!ExprPtr {
    return self.boxLiteral(try Literal.uint(self.allocator(), .hex, value));
}

/// Allocate a signed or unsigned integer literal expression via `Literal.int`.
pub fn int(self: *Builder, value: anytype) AllocError!ExprPtr {
    return self.boxLiteral(try Literal.int(self.allocator(), value));
}

/// Allocate a finite floating-point literal expression via `Literal.float`.
pub fn float(self: *Builder, value: anytype) LitError!ExprPtr {
    return self.boxLiteral(try Literal.float(self.allocator(), value));
}

/// Validate and allocate an arbitrary-width decimal unsigned literal via `Literal.bigUint`.
pub fn bigUintDecimal(self: *Builder, digits: []const u8) LitError!ExprPtr {
    return self.boxLiteral(try Literal.bigUint(self.allocator(), .decimal, digits));
}

/// Validate and allocate an arbitrary-width hex unsigned literal via `Literal.bigUint`.
pub fn bigUintHex(self: *Builder, hex_digits: []const u8) LitError!ExprPtr {
    return self.boxLiteral(try Literal.bigUint(self.allocator(), .hex, hex_digits));
}

/// Allocate a quoted, escaped Zig string literal expression via `Literal.string`.
pub fn string(self: *Builder, raw_bytes: []const u8) AllocError!ExprPtr {
    return self.boxLiteral(try Literal.string(self.allocator(), raw_bytes));
}

/// Allocate a quoted, escaped Zig character literal expression via `Literal.char`.
pub fn char(self: *Builder, codepoint: u21) LitError!ExprPtr {
    return self.boxLiteral(try Literal.char(self.allocator(), codepoint));
}

/// Return a static, zero-allocation `true` or `false` expression pointer.
pub fn boolean(value: bool) ExprPtr {
    return if (value) &true_expr else &false_expr;
}

/// Return a static, zero-allocation `null` expression pointer.
pub fn nullExpr() ExprPtr {
    return &Literal.null_value;
}

/// Return a static, zero-allocation `undefined` expression pointer.
pub fn undefExpr() ExprPtr {
    return &Literal.undefined_value;
}

/// Return a static, zero-allocation `unreachable` expression pointer.
pub fn unreachableExpr() ExprPtr {
    return &unreachable_expr;
}

/// Allocate an `error.<escaped raw_name>` expression.
pub fn errorVal(self: *Builder, raw_name: []const u8) IdentError!ExprPtr {
    return self.box(Expression{ .error_value = try self.escape(raw_name) });
}

fn quotedNonEmpty(self: *Builder, raw: []const u8) LitError![]const u8 {
    if (raw.len == 0 or std.mem.indexOfScalar(u8, raw, 0) != null)
        return error.InvalidLiteral;
    return (try self.string(raw)).string_literal;
}

/// Allocate an `@import("<escaped module_name>")` builtin call expression.
///
/// Returns `error.InvalidLiteral` if `module_name` is empty or contains a NUL byte.
pub fn importExpr(self: *Builder, module_name: []const u8) BuildError!ExprPtr {
    const quoted = try self.quotedNonEmpty(module_name);
    return self.builtinCall("@import", .{Expression{ .string_literal = quoted }});
}

/// Allocate a `@This()` builtin call expression.
pub fn thisExpr(self: *Builder) BuildError!ExprPtr {
    return self.builtinCall("@This", .{});
}

/// Quote and escape `raw_lib` into an arena-owned Zig string literal suitable for
/// `Declaration.Modifier.@"extern"` or `FunctionDeclaration.Modifier.@"extern"`.
///
/// Returns `error.InvalidLiteral` if `raw_lib` is empty or contains a NUL byte.
pub fn externLib(self: *Builder, raw_lib: []const u8) LitError![]const u8 {
    return self.quotedNonEmpty(raw_lib);
}

/// Allocate any `Expression` variant by `tag`, validating and cloning concrete `payload` into
/// the builder arena.
///
/// `payload` has the exact concrete type `@FieldType(Expression, @tagName(tag))` so ZLS and
/// the compiler provide full field completion and type checking. Invalid leaf payloads fail
/// before any arena allocation.
pub fn expr(
    self: *Builder,
    comptime tag: std.meta.Tag(Expression),
    payload: @FieldType(Expression, @tagName(tag)),
) BuildError!ExprPtr {
    const Payload = @FieldType(Expression, @tagName(tag));
    if (comptime @typeInfo(Payload) == .pointer and @typeInfo(Payload).pointer.size == .slice)
        try descriptor_check.exprLeaf(@unionInit(Expression, @tagName(tag), payload), null);
    return self.box(@unionInit(Expression, @tagName(tag), try self.cloneAs(Payload, payload)));
}

/// Construct any `Block.Statement` variant by `tag`, validating and cloning concrete `payload`
/// into the builder arena.
///
/// `payload` has the exact concrete type `@FieldType(Block.Statement, @tagName(tag))` for full
/// ZLS/IDE completion. Invalid leaf payloads fail before any arena allocation.
pub fn stmt(
    self: *Builder,
    comptime tag: std.meta.Tag(Stmt),
    payload: @FieldType(Stmt, @tagName(tag)),
) BuildError!Stmt {
    if (tag == .comment) try descriptor_check.docComment(payload);
    const cloned = try self.cloneAs(@FieldType(Stmt, @tagName(tag)), payload);
    return @unionInit(Stmt, @tagName(tag), cloned);
}

/// Validate, deep-clone, and arena-box any concrete descriptor `Target` (`Container`,
/// `Declaration`, `FunctionDeclaration`, `Expression`, etc.).
///
/// Shared arena-owned pointers and slices are reused in `O(1)`; shared external DAG pointers
/// and slices are memoized per call.
pub fn create(self: *Builder, comptime Target: type, desc: Target) BuildError!*const Target {
    return self.box(try self.cloneAs(Target, desc));
}

/// Validate and deep-clone any concrete value descriptor `Target` (`Block`, `Field`,
/// `Declaration.Test`, `ControlFlow.SwitchProng`, etc.) into the builder arena.
pub fn make(self: *Builder, comptime Target: type, desc: Target) BuildError!Target {
    return self.cloneAs(Target, desc);
}

/// Reflect a concrete, portable Zig type `TargetType` into an arena-boxed `zast` type
/// `Expression` tracked in this builder's ownership set.
///
/// Delegates pure-comptime type construction to `Expression.typeOf` and boxes only the outer
/// `Expression` (one arena allocation and one `owned_ptrs` entry), keeping subsequent reuse of
/// the returned `*const Expression` inside this `Builder` `O(1)`. Use `Expression.typeOf` or
/// `Expression.typeOfPtr` directly when zero-allocation static descriptors suffice.
///
/// Supports primitives (`void`, `bool`, `noreturn`, `type`, `anyopaque`, integers, floats),
/// optionals, arrays (with sentinels), pointers and slices (`const`, `volatile`, `allowzero`,
/// non-natural `align`, non-generic `addrspace`, sentinels, and `[*c]`), `anyerror` and
/// explicit `error{ ... }` sets, error unions, and non-generic function types (`callconv`,
/// `noalias`, `varargs`).
///
/// Rejects named structs, enums, unions, custom opaques, `comptime_int`, `comptime_float`,
/// generic function types, packed bit-range pointers (`*align(N:bit:size) T`), and
/// non-default calling-convention option payloads at compile time via `@compileError`.
pub fn typeOf(self: *Builder, comptime TargetType: type) AllocError!ExprPtr {
    return self.box(comptime expr_mod.reflectType("Builder.typeOf", TargetType));
}

/// Allocate a single-item pointer type (`*child` with optional qualifiers in `options`).
pub fn ptr(self: *Builder, child: anytype, options: PtrOptions) BuildError!ExprPtr {
    return self.ptrExpr(child, .single, options);
}

/// Allocate a slice type (`[]child`, `[]const child`, `[:sentinel]align(N) const child`, etc.).
pub fn slice(self: *Builder, child: anytype, options: SliceOptions) BuildError!ExprPtr {
    return self.ptrExpr(child, .{ .slice = try self.toOpt(ExprPtr, options.sentinel) }, options);
}

/// Allocate a many-item pointer type (`[*]child`, `[*]const child`, `[*:sentinel]child`, etc.).
pub fn manyPtr(self: *Builder, child: anytype, options: ManyPtrOptions) BuildError!ExprPtr {
    return self.ptrExpr(child, .{ .many = try self.toOpt(ExprPtr, options.sentinel) }, options);
}

/// Allocate a C pointer type (`[*c]child` with optional qualifiers in `options`).
pub fn cPtr(self: *Builder, child: anytype, options: CPtrOptions) BuildError!ExprPtr {
    return self.ptrExpr(child, .c, options);
}

fn arrayExpr(
    self: *Builder,
    length: anytype,
    sentinel: anytype,
    child: anytype,
) BuildError!ExprPtr {
    return self.box(Expression{ .array_type = .{
        .length = try self.toExprPtr(length),
        .sentinel = try self.toOpt(ExprPtr, sentinel),
        .child_type = try self.toExprPtr(child),
    } });
}

/// Allocate a fixed-length array type (`[length]child`).
pub fn array(self: *Builder, length: anytype, child: anytype) BuildError!ExprPtr {
    return self.arrayExpr(length, null, child);
}

/// Allocate a sentinel-terminated fixed-length array type (`[length:sentinel]child`).
pub fn arraySentinel(
    self: *Builder,
    length: anytype,
    sentinel: anytype,
    child: anytype,
) BuildError!ExprPtr {
    return self.arrayExpr(length, try self.toExprPtr(sentinel), child);
}

/// Allocate an optional type (`?child`).
pub fn opt(self: *Builder, child: anytype) BuildError!ExprPtr {
    return self.box(Expression{ .optional_type = try self.toExprPtr(child) });
}

/// Allocate an explicit error-set type (`error{ A, B }`), escaping each raw error name.
pub fn errSet(self: *Builder, raw_names: []const []const u8) BuildError!ExprPtr {
    if (raw_names.len == 0) return self.box(Expression{ .error_set_type = &.{} });
    const escaped = try self.allocator().alloc([]const u8, raw_names.len);
    for (raw_names, escaped) |raw, *slot| slot.* = try self.escape(raw);
    return self.box(Expression{
        .error_set_type = try self.track(@as([]const []const u8, escaped)),
    });
}

/// Allocate an error-union type (`error_set!payload_type`).
pub fn errUnion(self: *Builder, error_set: anytype, payload_type: anytype) BuildError!ExprPtr {
    return self.box(Expression{ .error_union_type = .{
        .error_set = try self.toExprPtr(error_set),
        .payload_type = try self.toExprPtr(payload_type),
    } });
}

/// Allocate a function type (`fn (...) [callconv(...)] ReturnType`).
///
/// Pass `null` for `return_type` to default to `void`. Validates `options` against Zig `0.17.0`
/// function-type rules via `descriptor_check.functionHeader`.
pub fn fnType(
    self: *Builder,
    params: []const Param,
    return_type: anytype,
    options: FnTypeOptions,
) FuncError!ExprPtr {
    var desc: FunctionDeclaration = .{
        .parameters = params,
        .is_var_args = options.is_var_args,
        .calling_convention = options.calling_convention,
        .return_type = Expression.ident("void"),
    };
    try descriptor_check.functionHeader(&desc, false, null);
    desc.return_type = (try self.toOpt(Expression, return_type)) orelse Expression.ident("void");
    return self.box(Expression{ .function_type = try self.create(FunctionDeclaration, desc) });
}

/// Allocate a binary expression (`left <operator> right`).
pub fn binary(self: *Builder, operator: BinOp, left: anytype, right: anytype) BuildError!ExprPtr {
    const lhs = try self.toExprPtr(left);
    const rhs = try self.toExprPtr(right);
    return self.box(Expression{ .binary = .{ .operator = operator, .left = lhs, .right = rhs } });
}

/// Allocate a prefix unary expression (`<operator>operand`).
pub fn unary(self: *Builder, operator: UnaryOp, operand: anytype) BuildError!ExprPtr {
    const operand_ptr = try self.toExprPtr(operand);
    return self.box(Expression{ .unary = .{ .operator = operator, .operand = operand_ptr } });
}

fn postfixExpr(self: *Builder, base: ExprPtr, operation: PostfixOp) AllocError!ExprPtr {
    return self.box(Expression{ .postfix = .{ .base = base, .operation = operation } });
}

/// Allocate a field access (`base.<escaped raw_name>`).
pub fn field(self: *Builder, base: anytype, raw_name: []const u8) BuildError!ExprPtr {
    const name = try self.escape(raw_name);
    return self.postfixExpr(try self.toExprPtr(base), .{ .field = name });
}

/// Allocate an array/slice index expression (`base[index_expr]`).
pub fn index(self: *Builder, base: anytype, index_expr: anytype) BuildError!ExprPtr {
    const base_ptr = try self.toExprPtr(base);
    return self.postfixExpr(base_ptr, .{ .index = try self.toExprPtr(index_expr) });
}

/// Allocate a pointer dereference (`base.*`).
pub fn deref(self: *Builder, base: anytype) BuildError!ExprPtr {
    return self.postfixExpr(try self.toExprPtr(base), .deref);
}

/// Allocate an optional unwrap (`base.?`).
pub fn unwrap(self: *Builder, base: anytype) BuildError!ExprPtr {
    return self.postfixExpr(try self.toExprPtr(base), .unwrap_optional);
}

/// Allocate a slice postfix expression (`base[start..[end][ :sentinel]]`).
///
/// Pass `null` for `end` or `sentinel` to omit that part.
pub fn subslice(
    self: *Builder,
    base: anytype,
    start: anytype,
    end: anytype,
    sentinel: anytype,
) BuildError!ExprPtr {
    const spec = try self.box(Expression.Postfix.Slice{
        .start = try self.toExprPtr(start),
        .end = try self.toOpt(ExprPtr, end),
        .sentinel = try self.toOpt(ExprPtr, sentinel),
    });
    return self.postfixExpr(try self.toExprPtr(base), .{ .slice = spec });
}

/// Allocate a dotted field access chain starting from normalized `base` (`base.seg0.seg1`).
///
/// Escapes each raw segment; an empty `segments` slice returns normalized `base`.
pub fn fieldPath(
    self: *Builder,
    base: anytype,
    segments: []const []const u8,
) BuildError!ExprPtr {
    var current = try self.toExprPtr(base);
    for (segments) |segment| current = try self.field(current, segment);
    return current;
}

/// Allocate a function call (`callee(args...)`); `args` may be a tuple, array, or slice.
pub fn call(self: *Builder, callee: anytype, args: anytype) BuildError!ExprPtr {
    const callee_ptr = try self.toExprPtr(callee);
    const arg_slice = try self.toOwnedSlice(Expression, args);
    return self.box(Expression{ .call = .{ .callee = callee_ptr, .arguments = arg_slice } });
}

/// Allocate a builtin call (`@name(args...)`), validating `builtin_name` before allocating.
pub fn builtinCall(self: *Builder, builtin_name: []const u8, args: anytype) BuildError!ExprPtr {
    try Identifier.validate(.builtin, builtin_name);
    const name = try self.dupeOwned(builtin_name);
    const arg_slice = try self.toOwnedSlice(Expression, args);
    return self.box(Expression{ .builtin_call = .{ .name = name, .arguments = arg_slice } });
}

/// Allocate a method or namespaced function call (`base.<escaped raw_name>(args...)`).
pub fn callField(
    self: *Builder,
    base: anytype,
    raw_name: []const u8,
    args: anytype,
) BuildError!ExprPtr {
    return self.call(try self.field(base, raw_name), args);
}

/// Allocate a dotted field path (`seg0.seg1.seg2`), escaping each raw segment.
///
/// Returns `error.EmptyIdentifier` if `segments` is empty or contains an empty segment.
pub fn path(self: *Builder, segments: []const []const u8) BuildError!ExprPtr {
    if (segments.len == 0) return error.EmptyIdentifier;
    return self.fieldPath(try self.ident(segments[0]), segments[1..]);
}

/// Allocate a value `if (condition) [|cap|] then_expr else [|err|] else_expr` expression.
pub fn ifExpr(
    self: *Builder,
    condition: anytype,
    then_expr: anytype,
    else_expr: anytype,
    options: IfOptions,
) BuildError!ExprPtr {
    const spec = try self.box(ControlFlow.IfExpression{
        .condition = try self.toExprPtr(condition),
        .payload_capture = try self.cloneAs(?ControlFlow.Capture, options.payload_capture),
        .then_expression = try self.toExprPtr(then_expr),
        .else_capture = try self.cloneOptName(.capture, options.else_capture),
        .else_expression = try self.toExprPtr(else_expr),
    });
    return self.box(Expression{ .@"if" = spec });
}

/// Allocate a `try operand` expression (shorthand for `unary(.@"try", operand)`).
pub fn tryExpr(self: *Builder, operand: anytype) BuildError!ExprPtr {
    return self.unary(.@"try", operand);
}

/// Allocate a `left orelse right` expression (shorthand for `binary(.@"orelse", left, right)`).
pub fn orelseExpr(self: *Builder, left: anytype, right: anytype) BuildError!ExprPtr {
    return self.binary(.@"orelse", left, right);
}

/// Allocate a `left catch [|capture_spelling|] right` expression.
///
/// `capture_spelling` must be a valid Zig capture spelling (preserving `"_"`; use
/// `escapeCapture` for raw names).
pub fn catchExpr(
    self: *Builder,
    left: anytype,
    capture_spelling: ?[]const u8,
    right: anytype,
) BuildError!ExprPtr {
    return self.box(Expression{ .@"catch" = .{
        .left = try self.toExprPtr(left),
        .capture = try self.cloneOptName(.capture, capture_spelling),
        .right = try self.toExprPtr(right),
    } });
}

fn jumpExprVal(
    self: *Builder,
    comptime tag: enum { @"break", @"continue" },
    label: ?[]const u8,
    value: anytype,
) BuildError!Expression {
    const jump = try self.box(Block.Jump{
        .label = try self.cloneLabel(label),
        .value = try self.toOpt(Expression, value),
    });
    return @unionInit(Expression, @tagName(tag), jump);
}

/// Allocate a `break [:label] [value]` expression (`label` is a pre-escaped binding spelling;
/// `value` may be `null` or any operand).
pub fn breakExpr(self: *Builder, label: ?[]const u8, value: anytype) BuildError!ExprPtr {
    return self.box(try self.jumpExprVal(.@"break", label, value));
}

/// Allocate a `continue [:label] [value]` expression (`label` is a pre-escaped binding spelling;
/// `value` may be `null` or any operand).
pub fn continueExpr(self: *Builder, label: ?[]const u8, value: anytype) BuildError!ExprPtr {
    return self.box(try self.jumpExprVal(.@"continue", label, value));
}

/// Allocate a `comptime operand` expression.
pub fn comptimeExpr(self: *Builder, operand: anytype) BuildError!ExprPtr {
    return self.box(Expression{ .@"comptime" = try self.toExprPtr(operand) });
}

fn blockExprVal(self: *Builder, block_or_builder: anytype) BuildError!Expression {
    return .{ .block = try self.box(try self.toBlock(block_or_builder)) };
}

/// Allocate a `[label:] { ... }` block expression from a `Block`, `BlockBuilder`, or statements.
pub fn blockExpr(self: *Builder, block_or_builder: anytype) BuildError!ExprPtr {
    return self.box(try self.blockExprVal(block_or_builder));
}

/// Construct a `ControlFlow.Capture`, escaping `raw_name` (preserving `"_"` and rejecting
/// pointer capture on discard `|*_|`).
pub fn cap(self: *Builder, raw_name: []const u8, by_pointer: bool) IdentError!ControlFlow.Capture {
    const escaped = try self.escapeCapture(raw_name);
    const result: ControlFlow.Capture = .{ .name = escaped, .by_pointer = by_pointer };
    try descriptor_check.capture(result);
    return result;
}

fn makeAssign(
    self: *Builder,
    operator: ?AssignOp,
    target: anytype,
    value: anytype,
) BuildError!Block.Assignment {
    return .{
        .operator = operator,
        .target = try self.toExpr(target),
        .value = try self.toExpr(value),
    };
}

fn contExpr(
    self: *Builder,
    operator: ?AssignOp,
    target: anytype,
    value: anytype,
) BuildError!*const ControlFlow.ContinueExpression {
    return self.box(ControlFlow.ContinueExpression{
        .assignment = try self.makeAssign(operator, target, value),
    });
}

/// Allocate a `while` continue assignment (`: (target = value)`).
pub fn contAssign(
    self: *Builder,
    target: anytype,
    value: anytype,
) BuildError!*const ControlFlow.ContinueExpression {
    return self.contExpr(null, target, value);
}

/// Allocate a `while` continue compound assignment (`: (target <operator>= value)`).
pub fn contOpAssign(
    self: *Builder,
    operator: AssignOp,
    target: anytype,
    value: anytype,
) BuildError!*const ControlFlow.ContinueExpression {
    return self.contExpr(operator, target, value);
}

/// Construct a `ControlFlow.ForInput` expression input.
pub fn forExpr(self: *Builder, expr_val: anytype) BuildError!ControlFlow.ForInput {
    return .{ .expression = try self.toExpr(expr_val) };
}

/// Construct a `ControlFlow.ForInput` range input (`start..[end]`; `end` may be `null`).
pub fn forRange(self: *Builder, start: anytype, end: anytype) BuildError!ControlFlow.ForInput {
    return .{ .range = .{
        .start = try self.toExpr(start),
        .end = try self.toOpt(Expression, end),
    } };
}

/// Construct a `ControlFlow.SwitchCaseItem` inclusive range (`start...end`) for `caseItems`.
pub fn switchRange(
    self: *Builder,
    start: anytype,
    end: anytype,
) BuildError!ControlFlow.SwitchCaseItem {
    return .{ .range = .{
        .start = try self.toExpr(start),
        .end = try self.toExpr(end),
    } };
}

fn foldStep(self: *Builder, operator: BinOp, acc: ?ExprPtr, item: anytype) BuildError!ExprPtr {
    const rhs = try self.toExprPtr(item);
    return if (acc) |lhs|
        self.box(Expression{ .binary = .{ .operator = operator, .left = lhs, .right = rhs } })
    else
        rhs;
}

/// Left-fold one or more `operands` with `operator` (`((a op b) op c)`).
///
/// Rejects an empty tuple or zero-length array at compile time and returns
/// `error.EmptyOperandList` for an empty runtime slice. A single operand returns its
/// normalized pointer directly without re-boxing.
pub fn foldBinary(self: *Builder, operator: BinOp, operands: anytype) FuncError!ExprPtr {
    const raw = unwrapSeq(operands);
    const raw_info = @typeInfo(@TypeOf(raw));
    if (comptime (raw_info == .@"struct" or raw_info == .array) and raw.len == 0)
        @compileError("foldBinary requires at least one operand");
    var acc: ?ExprPtr = null;
    if (comptime raw_info == .@"struct") {
        inline for (raw) |item| acc = try self.foldStep(operator, acc, item);
    } else {
        if (raw.len == 0) return error.EmptyOperandList;
        for (raw) |item| acc = try self.foldStep(operator, acc, item);
    }
    return acc.?;
}

fn initExpr(
    self: *Builder,
    type_ptr: ?ExprPtr,
    entries: InitEntries,
    options: InitOptions,
) AllocError!ExprPtr {
    return self.box(Expression{ .initializer = try self.box(Expression.Initializer{
        .type_expression = type_ptr,
        .entries = entries,
        .trailing_comma = options.trailing_comma,
    }) });
}

/// Allocate a struct/union initializer (`[Type]{ .field = value, ... }`).
///
/// `fields` accepts:
/// - `[]const Expression.InitializerField` (or tuple of `.{ .name = ..., .value = ... }`,
///   validating names verbatim for full backward compatibility),
/// - an anonymous struct literal `.{ .x = a, .y = 1 }` (auto-escaping field names and
///   normalizing values as `Builder` operands), or
/// - a tuple, array, or slice of 2-tuples `.{ .{ "raw-name", val }, ... }` (auto-escaping
///   names and normalizing values).
pub fn structInit(
    self: *Builder,
    type_expr: anytype,
    fields: anytype,
    options: InitOptions,
) BuildError!ExprPtr {
    const type_ptr = try self.toOpt(ExprPtr, type_expr);
    const owned = try self.toInitFields(fields);
    return self.initExpr(type_ptr, .{ .fields = owned }, options);
}

/// Allocate an array/tuple initializer (`[Type]{ elem0, elem1, ... }`).
pub fn arrayInit(
    self: *Builder,
    type_expr: anytype,
    elements: anytype,
    options: InitOptions,
) BuildError!ExprPtr {
    const type_ptr = try self.toOpt(ExprPtr, type_expr);
    const owned = try self.toOwnedSlice(Expression, elements);
    return self.initExpr(type_ptr, .{ .elements = owned }, options);
}

/// Construct a local `const`/`var` statement, escaping `raw_name`.
pub fn stmtDecl(
    self: *Builder,
    kind: BindingKind,
    raw_name: []const u8,
    type_expr: anytype,
    value: anytype,
) BuildError!Stmt {
    return self.stmtDeclRaw(kind, try self.escape(raw_name), type_expr, value);
}

fn makeLocalDecl(
    self: *Builder,
    kind: BindingKind,
    spelling: []const u8,
    type_expr: anytype,
    value: anytype,
    options: anytype,
) (if (@TypeOf(options) == void) BuildError else FuncError)!Stmt {
    const has_opts = @TypeOf(options) != void;
    if (comptime has_opts) {
        if (options.is_comptime and kind != .variable) return error.InvalidComptimeDeclaration;
    }
    try descriptor_check.validateNameRole(.binding, spelling);
    return .{ .declaration = .{
        .is_comptime = if (comptime has_opts) options.is_comptime else false,
        .name = try self.dupeOwned(spelling),
        .kind = kind,
        .type_expression = try self.toOpt(ExprPtr, type_expr),
        .alignment = if (comptime has_opts) try self.toOpt(ExprPtr, options.alignment) else null,
        .value = try self.toExprPtr(value),
    } };
}

/// Construct a local `const`/`var` statement using a pre-formatted binding `spelling`.
pub fn stmtDeclRaw(
    self: *Builder,
    kind: BindingKind,
    spelling: []const u8,
    type_expr: anytype,
    value: anytype,
) BuildError!Stmt {
    return self.makeLocalDecl(kind, spelling, type_expr, value, {});
}

/// Construct a local `const`/`var` statement with `LocalDeclOptions` (`is_comptime`, `alignment`),
/// escaping `raw_name` and pre-checking `descriptor_check.localDeclaration`.
pub fn stmtDeclWithOptions(
    self: *Builder,
    kind: BindingKind,
    raw_name: []const u8,
    type_expr: anytype,
    value: anytype,
    options: LocalDeclOptions,
) FuncError!Stmt {
    return self.makeLocalDecl(kind, try self.escape(raw_name), type_expr, value, options);
}

/// Construct a standalone expression statement (`value;`), accepting expression operands,
/// `Block`, or `BlockBuilder`.
pub fn stmtExpr(self: *Builder, value: anytype) BuildError!Stmt {
    const ValType = @TypeOf(value);
    if (ValType == Block or ValType == *const Block or ValType == *Block or
        comptime isBlockBuilder(ValType))
        return self.stmtBlock(value);
    return .{ .expression = try self.toExpr(value) };
}

/// Construct a plain assignment statement (`target = value;`).
pub fn stmtAssign(self: *Builder, target: anytype, value: anytype) BuildError!Stmt {
    return .{ .assignment = try self.makeAssign(null, target, value) };
}

/// Construct a compound assignment statement (`target <operator>= value;`).
pub fn stmtOpAssign(
    self: *Builder,
    operator: AssignOp,
    target: anytype,
    value: anytype,
) BuildError!Stmt {
    return .{ .assignment = try self.makeAssign(operator, target, value) };
}

/// Construct a `return;` or `return value;` statement (`value` may be `null` or any operand).
pub fn stmtReturn(self: *Builder, value: anytype) BuildError!Stmt {
    return .{ .expression = .{ .@"return" = try self.toOpt(ExprPtr, value) } };
}

fn toOptBody(self: *Builder, value: anytype) BuildError!?ControlFlow.Body {
    const ValType = @TypeOf(value);
    if (ValType == @TypeOf(null)) return null;
    const inner = if (@typeInfo(ValType) == .optional) value orelse return null else value;
    return try self.body(inner);
}

fn optElseBranch(
    self: *Builder,
    maybe_body: ?ControlFlow.Body,
    else_capture: ?[]const u8,
) FuncError!?ControlFlow.ElseBranch {
    const fallback = maybe_body orelse {
        if (else_capture != null) return error.InvalidDeclaration;
        return null;
    };
    return .{ .capture = try self.cloneOptName(.capture, else_capture), .body = fallback };
}

/// Construct an `if (condition) [|cap|] then_body [else [|err|] else_body]` statement.
///
/// Pass `null` for `else_body` when no `else` branch is needed (setting `options.else_capture`
/// when `else_body` is `null` fails with `error.InvalidDeclaration`). Pre-checks branch
/// statement rules via `descriptor_check.controlFlow`.
pub fn stmtIf(
    self: *Builder,
    condition: anytype,
    then_body: anytype,
    else_body: anytype,
    options: IfOptions,
) FuncError!Stmt {
    const desc: ControlFlow.If = .{
        .condition = try self.toExprPtr(condition),
        .payload_capture = try self.cloneAs(?ControlFlow.Capture, options.payload_capture),
        .then_body = try self.body(then_body),
        .else_branch = try self.optElseBranch(try self.toOptBody(else_body), options.else_capture),
    };
    try descriptor_check.controlFlow(desc, null);
    return .{ .@"if" = try self.box(desc) };
}

/// Construct a `[label:] [inline] while (condition) [|cap|] [: (cont)] body [else ...]` statement.
///
/// Setting `options.else_capture` when `options.else_body == null` fails with
/// `error.InvalidDeclaration`. Pre-checks branch statement rules via `descriptor_check.controlFlow`.
pub fn stmtWhile(
    self: *Builder,
    condition: anytype,
    loop_body: anytype,
    options: WhileOptions,
) FuncError!Stmt {
    const else_body = try self.cloneAs(?ControlFlow.Body, options.else_body);
    const desc: ControlFlow.While = .{
        .label = try self.cloneLabel(options.label),
        .is_inline = options.is_inline,
        .condition = try self.toExprPtr(condition),
        .payload_capture = try self.cloneAs(?ControlFlow.Capture, options.payload_capture),
        .continue_expression = try self.cloneAs(
            ?*const ControlFlow.ContinueExpression,
            options.continue_expression,
        ),
        .body = try self.body(loop_body),
        .else_branch = try self.optElseBranch(else_body, options.else_capture),
    };
    try descriptor_check.controlFlow(desc, null);
    return .{ .@"while" = try self.box(desc) };
}

/// Construct a `[label:] [inline] for (inputs...) |captures...| body [else ...]` statement.
///
/// `inputs` accepts a non-empty tuple, array, or slice of `ControlFlow.ForInput` or expression
/// operands. Pre-checks input/capture counts and branch statement rules via
/// `descriptor_check.controlFlow`.
pub fn stmtFor(
    self: *Builder,
    inputs: anytype,
    captures: []const ControlFlow.Capture,
    loop_body: anytype,
    options: ForOptions,
) ForStmtError!Stmt {
    const input_len = unwrapSeq(inputs).len;
    if (input_len == 0) return error.EmptyForInputs;
    if (captures.len != input_len) return error.CaptureCountMismatch;
    const desc: ControlFlow.For = .{
        .label = try self.cloneLabel(options.label),
        .is_inline = options.is_inline,
        .inputs = try self.toOwnedSlice(ControlFlow.ForInput, inputs),
        .captures = try self.cloneAs([]const ControlFlow.Capture, captures),
        .body = try self.body(loop_body),
        .else_body = try self.cloneAs(?ControlFlow.Body, options.else_body),
    };
    try descriptor_check.controlFlow(desc, null);
    return .{ .@"for" = try self.box(desc) };
}

fn stmtBody(
    self: *Builder,
    comptime tag: enum { @"defer", @"errdefer", @"comptime" },
    body_val: anytype,
) FuncError!Stmt {
    const norm = try self.body(body_val);
    try descriptor_check.branchStatement(norm, false);
    return @unionInit(Stmt, @tagName(tag), norm);
}

/// Construct a `defer <body|stmt|expr>` statement, pre-checking branch statement rules.
pub fn stmtDefer(self: *Builder, deferred_body: anytype) FuncError!Stmt {
    return self.stmtBody(.@"defer", deferred_body);
}

/// Construct an `errdefer <body|stmt|expr>` statement (payload-less per Zig `0.17.0`).
pub fn stmtErrdefer(self: *Builder, deferred_body: anytype) FuncError!Stmt {
    return self.stmtBody(.@"errdefer", deferred_body);
}

/// Construct a `comptime <body|stmt|expr>` statement, pre-checking branch statement rules.
pub fn stmtComptime(self: *Builder, comptime_body: anytype) FuncError!Stmt {
    return self.stmtBody(.@"comptime", comptime_body);
}

/// Construct a `break [:label] [value];` statement (`label` is a pre-escaped binding spelling;
/// `value` may be `null` or any operand).
pub fn stmtBreak(self: *Builder, label: ?[]const u8, value: anytype) BuildError!Stmt {
    return .{ .expression = try self.jumpExprVal(.@"break", label, value) };
}

/// Construct a `continue [:label] [value];` statement (`label` is a pre-escaped binding spelling;
/// `value` may be `null` or any operand).
pub fn stmtContinue(self: *Builder, label: ?[]const u8, value: anytype) BuildError!Stmt {
    return .{ .expression = try self.jumpExprVal(.@"continue", label, value) };
}

/// Construct a `[label:] { ... }` block statement from a `Block`, `BlockBuilder`, or statements.
pub fn stmtBlock(self: *Builder, block_or_builder: anytype) BuildError!Stmt {
    return .{ .expression = try self.blockExprVal(block_or_builder) };
}

/// Construct an inline `//` block comment statement (valid inside `{ ... }` blocks only).
pub fn stmtComment(self: *Builder, text: []const u8) BuildError!Stmt {
    try descriptor_check.docComment(text);
    return .{ .comment = try self.dupeOwned(text) };
}

fn isBlockBuilder(comptime TargetType: type) bool {
    return TargetType == BlockBuilder or
        TargetType == *BlockBuilder or
        TargetType == *const BlockBuilder;
}

fn blockFromBuilder(self: *Builder, blk: anytype) BuildError!Block {
    if (blk.builder == self) return blk.finish();
    return self.cloneAs(Block, .{ .label = blk.label, .statements = blk.statements() });
}

fn toBlock(self: *Builder, value: anytype) BuildError!Block {
    const ValType = @TypeOf(value);
    if (ValType == Block) return self.cloneAs(Block, value);
    if (ValType == *const Block or ValType == *Block) return self.cloneAs(Block, value.*);
    if (comptime isBlockBuilder(ValType)) return self.blockFromBuilder(value);
    return .{ .statements = try self.toOwnedSlice(Stmt, value) };
}

const OperandKind = enum { expr_ptr, expr, container, func, boolean, integer, float, invalid };

fn classifyOperand(comptime OperandType: type) OperandKind {
    return switch (OperandType) {
        ExprPtr, *Expression => .expr_ptr,
        Expression => .expr,
        *const Container, *Container => .container,
        *const FunctionDeclaration, *FunctionDeclaration => .func,
        bool => .boolean,
        else => switch (@typeInfo(OperandType)) {
            .comptime_int, .int => .integer,
            .comptime_float, .float => .float,
            else => .invalid,
        },
    };
}

fn isExprOperand(comptime OperandType: type) bool {
    return classifyOperand(OperandType) != .invalid;
}

/// Normalize a `ControlFlow.Body`, `Block` (value or pointer), `BlockBuilder` (value or pointer),
/// `Block.Statement`, expression operand (`Expression`, `*const Expression`, `*Expression`,
/// `*const Container`, `*const FunctionDeclaration`, `bool`, integer, or finite float), or
/// statement list/tuple into a `ControlFlow.Body`.
///
/// Expression operands wrap into a single expression statement
/// (`.{ .statement = &.{ .expression = value } }`), validating and deep-cloning into the arena.
pub fn body(self: *Builder, value: anytype) BuildError!ControlFlow.Body {
    const ValType = @TypeOf(value);
    if (ValType == ControlFlow.Body) return self.cloneAs(ControlFlow.Body, value);
    if (ValType == Stmt) return .{ .statement = try self.create(Stmt, value) };
    if (comptime isExprOperand(ValType))
        return .{ .statement = try self.box(Stmt{ .expression = try self.toExpr(value) }) };
    return .{ .block = try self.toBlock(value) };
}

/// Construct a function parameter, escaping non-null `raw_name` (preserving `"_"`).
///
/// Pass `null` for `type_expr` to construct an `anytype` parameter.
pub fn param(
    self: *Builder,
    raw_name: ?[]const u8,
    type_expr: anytype,
    options: ParamOptions,
) BuildError!Param {
    const name = if (raw_name) |raw| try self.escapeCapture(raw) else null;
    const spec: FunctionDeclaration.TypeSpec = if (try self.toOpt(Expression, type_expr)) |val|
        .{ .explicit = val }
    else
        .@"anytype";
    return .{ .name = name, .qualifier = options.qualifier, .type_spec = spec };
}

fn hasOperand(operand: anytype) bool {
    const Operand = @TypeOf(operand);
    return Operand != @TypeOf(null) and (@typeInfo(Operand) != .optional or operand != null);
}

/// Allocate a global `Declaration` after pre-checking `options` and operand presence.
///
/// Pass `null` for `type_expr` to infer the type, or `null` for `value` on `.@"extern"`
/// declarations. Both `type_expr` and `value` normalize standard `Builder` operands
/// (`Expression`, `*const Expression`, `*Expression`, `*const Container`,
/// `*const FunctionDeclaration`, `bool`, integer, or finite float).
/// Validates `doc_comment`, `extern` library spelling, and `descriptor_check.declaration`
/// before allocating; pass the returned `*const Declaration` to `AstContext.emitChecked` or
/// `Container.Member`.
pub fn decl(
    self: *Builder,
    type_expr: anytype,
    value: anytype,
    options: DeclOptions,
) FuncError!*const Declaration {
    try descriptor_check.docComment(options.doc_comment);
    try descriptor_check.externLibrary(options.modifier);
    const sentinel = Expression.ident("void");
    var desc: Declaration = .{
        .doc_comment = options.doc_comment,
        .kind = options.kind,
        .modifier = options.modifier,
        .is_threadlocal = options.is_threadlocal,
        .type_expression = if (hasOperand(type_expr)) sentinel else null,
        .alignment = options.alignment,
        .@"addrspace" = options.@"addrspace",
        .@"linksection" = options.@"linksection",
        .value = if (hasOperand(value)) sentinel else null,
    };
    try descriptor_check.declaration(desc, null);
    desc.type_expression = try self.toOpt(Expression, type_expr);
    desc.value = try self.toOpt(Expression, value);
    return self.create(Declaration, desc);
}

/// Allocate a named `FunctionDeclaration` after pre-checking `options` and `statements`.
///
/// Pass `null` for `return_type` to default to `void`. `statements` accepts
/// `[]const Block.Statement`, `BlockBuilder` (value or pointer), or a statement tuple/array.
/// Validates `doc_comment`, `extern` library spelling, and `functionHeader` before cloning.
pub fn func(
    self: *Builder,
    params: []const Param,
    return_type: anytype,
    statements: anytype,
    options: FuncOptions,
) FuncError!*const FunctionDeclaration {
    const is_blk_builder = comptime isBlockBuilder(@TypeOf(statements));
    const has_stmts, const blk_label: ?[]const u8 = if (is_blk_builder)
        .{ statements.statements().len != 0, statements.label }
    else
        .{ unwrapSeq(statements).len != 0, null };
    try descriptor_check.docComment(options.doc_comment);
    try descriptor_check.externLibrary(options.modifier);
    const sentinel_stmt: [1]Stmt = .{.{ .expression = Expression.ident("void") }};
    var desc: FunctionDeclaration = .{
        .doc_comment = options.doc_comment,
        .modifier = options.modifier,
        .parameters = params,
        .is_var_args = options.is_var_args,
        .alignment = options.alignment,
        .@"addrspace" = options.@"addrspace",
        .@"linksection" = options.@"linksection",
        .calling_convention = options.calling_convention,
        .inferred_error_set = options.inferred_error_set,
        .body = .{ .label = blk_label, .statements = if (has_stmts) &sentinel_stmt else &.{} },
    };
    try descriptor_check.functionHeader(&desc, true, null);
    desc.body = if (is_blk_builder)
        try self.blockFromBuilder(statements)
    else
        .{ .statements = try self.toOwnedSlice(Stmt, statements) };
    desc.return_type = (try self.toOpt(Expression, return_type)) orelse Expression.ident("void");
    return self.create(FunctionDeclaration, desc);
}

fn buildTestDecl(
    self: *Builder,
    name: Declaration.Test.Name,
    statements: anytype,
) FuncError!Declaration.Test {
    const blk = try self.toBlock(statements);
    const desc: Declaration.Test = .{ .name = name, .body = blk };
    try descriptor_check.testDeclaration(desc, null);
    return desc;
}

/// Construct a `Declaration.Test` (`test ["raw_name"] { ... }`), auto-quoting non-null `raw_name`.
///
/// Rejects labeled blocks (`error.InvalidDeclaration`) and empty or NUL-containing names
/// (`error.InvalidLiteral`).
pub fn testDecl(
    self: *Builder,
    raw_name: ?[]const u8,
    statements: anytype,
) FuncError!Declaration.Test {
    const name: Declaration.Test.Name = if (raw_name) |raw|
        .{ .string = try self.quotedNonEmpty(raw) }
    else
        .none;
    return self.buildTestDecl(name, statements);
}

/// Construct a `Declaration.Test` (`test <escaped raw_ident> { ... }`).
///
/// Rejects labeled blocks (`error.InvalidDeclaration`).
pub fn testDeclIdent(
    self: *Builder,
    raw_ident: []const u8,
    statements: anytype,
) FuncError!Declaration.Test {
    return self.buildTestDecl(.{ .identifier = try self.escape(raw_ident) }, statements);
}

fn cloneOptDoc(self: *Builder, doc: ?[]const u8) BuildError!?[]const u8 {
    try descriptor_check.docComment(doc);
    return if (doc) |text| try self.dupeOwned(text) else null;
}

fn cloneOptName(
    self: *Builder,
    comptime role: descriptor_check.NameRole,
    maybe: ?[]const u8,
) BuildError!?[]const u8 {
    const spelling = maybe orelse return null;
    try descriptor_check.validateNameRole(role, spelling);
    return try self.dupeOwned(spelling);
}

fn cloneLabel(self: *Builder, label: ?[]const u8) BuildError!?[]const u8 {
    return self.cloneOptName(.binding, label);
}

fn toInitFields(self: *Builder, fields: anytype) BuildError![]const InitField {
    const FieldsType = @TypeOf(fields);
    const info = @typeInfo(FieldsType);
    const Raw = if (info == .pointer and info.pointer.size == .one)
        info.pointer.child
    else
        FieldsType;
    const raw_info = @typeInfo(Raw);
    if (comptime raw_info == .@"struct" and !raw_info.@"struct".is_tuple) {
        const val = if (info == .pointer and info.pointer.size == .one) fields.* else fields;
        const names = raw_info.@"struct".field_names;
        if (names.len == 0) return &.{};
        const out = try self.allocator().alloc(InitField, names.len);
        inline for (names, 0..) |field_name, idx| out[idx] = .{
            .name = try self.escape(field_name),
            .value = try self.toExpr(@field(val, field_name)),
        };
        return self.track(@as([]const InitField, out));
    }
    return self.toOwnedSlice(InitField, fields);
}

fn coerceInitField(self: *Builder, item: anytype) BuildError!InitField {
    const ItemType = @TypeOf(item);
    if (ItemType == InitField) return self.cloneAs(InitField, item);
    const info = @typeInfo(ItemType);
    const is_pair = info == .@"struct" and info.@"struct".is_tuple and
        info.@"struct".field_names.len == 2;
    if (comptime is_pair) {
        return .{
            .name = try self.escape(@as([]const u8, item[0])),
            .value = try self.toExpr(item[1]),
        };
    }
    if (comptime info == .@"struct" and !info.@"struct".is_tuple and
        info.@"struct".field_names.len == 2 and @hasField(ItemType, "name") and
        @hasField(ItemType, "value"))
    {
        const raw_name: []const u8 = item.name;
        try Identifier.validate(.identifier, raw_name);
        return .{ .name = try self.dupeOwned(raw_name), .value = try self.toExpr(item.value) };
    }
    @compileError("structInit expects InitializerField, .{ name, val }, or anonymous struct; " ++
        "found " ++ @typeName(ItemType));
}

fn ptrExpr(
    self: *Builder,
    child: anytype,
    kind: Expression.PointerType.Kind,
    options: anytype,
) BuildError!ExprPtr {
    const Opts = @TypeOf(options);
    const spec: Expression.PointerType = .{
        .child_type = try self.toExprPtr(child),
        .kind = kind,
        .is_const = options.is_const,
        .is_volatile = options.is_volatile,
        .is_allowzero = if (@hasField(Opts, "is_allowzero")) options.is_allowzero else false,
        .alignment = try self.toOpt(ExprPtr, options.alignment),
        .@"addrspace" = try self.toOpt(ExprPtr, options.@"addrspace"),
    };
    return self.box(Expression{ .pointer_type = try self.box(spec) });
}

fn isStaticExpr(expr_ptr: ExprPtr) bool {
    return expr_ptr == &true_expr or expr_ptr == &false_expr or
        expr_ptr == &Literal.null_value or expr_ptr == &Literal.undefined_value or
        expr_ptr == &unreachable_expr;
}

fn toExpr(self: *Builder, operand: anytype) BuildError!Expression {
    const OperandType = @TypeOf(operand);
    return switch (comptime classifyOperand(OperandType)) {
        .expr_ptr => ptr_blk: {
            const expr_ptr: ExprPtr = operand;
            if (isStaticExpr(expr_ptr) or self.owned_ptrs.contains(NodeKey.fromPtr(expr_ptr)))
                break :ptr_blk expr_ptr.*;
            break :ptr_blk self.cloneAs(Expression, expr_ptr.*);
        },
        .expr => self.cloneAs(Expression, operand),
        .container => .{ .container = try self.cloneAs(*const Container, operand) },
        .func => .{ .function_type = try self.cloneAs(*const FunctionDeclaration, operand) },
        .boolean => Literal.boolean(operand),
        .integer => self.trackLiteral(try Literal.int(self.allocator(), operand)),
        .float => self.trackLiteral(try Literal.float(self.allocator(), operand)),
        .invalid => @compileError(
            "Builder operand expects Expression, *const Expression, *const Container, " ++
                "*const FunctionDeclaration, bool, integer, or float; got " ++
                @typeName(OperandType) ++
                " (use Expression.ident/Builder.ident or Builder.string for strings)",
        ),
    };
}

fn toExprPtr(self: *Builder, operand: anytype) BuildError!ExprPtr {
    const OperandType = @TypeOf(operand);
    if (OperandType == ExprPtr or OperandType == *Expression)
        return self.cloneAs(ExprPtr, operand);
    if (OperandType == bool) return boolean(operand);
    return self.box(try self.toExpr(operand));
}

fn toOpt(self: *Builder, comptime Ret: type, operand: anytype) BuildError!?Ret {
    const Operand = @TypeOf(operand);
    if (Operand == @TypeOf(null)) return null;
    const inner = if (@typeInfo(Operand) == .optional) operand orelse return null else operand;
    return try if (Ret == ExprPtr) self.toExprPtr(inner) else self.toExpr(inner);
}

fn SeqInner(comptime Input: type) type {
    const info = @typeInfo(Input);
    const Raw = if (info == .pointer and info.pointer.size == .one) info.pointer.child else Input;
    const raw_info = @typeInfo(Raw);
    const is_tuple = raw_info == .@"struct" and raw_info.@"struct".is_tuple;
    const is_seq = raw_info == .array or (raw_info == .pointer and raw_info.pointer.size == .slice);
    if (!is_tuple and !is_seq)
        @compileError("Builder expects a tuple, array, or slice; found " ++ @typeName(Input));
    const is_nonempty_ptr_arr = info == .pointer and info.pointer.size == .one and
        raw_info == .array and raw_info.array.len != 0;
    return if (is_nonempty_ptr_arr) []const raw_info.array.child else Raw;
}

fn unwrapSeq(items: anytype) SeqInner(@TypeOf(items)) {
    const info = @typeInfo(@TypeOf(items));
    if (info != .pointer or info.pointer.size != .one) return items;
    const child_info = @typeInfo(info.pointer.child);
    return if (child_info == .array and child_info.array.len != 0) items[0..] else items.*;
}

fn coerceItem(self: *Builder, comptime Elem: type, item: anytype) BuildError!Elem {
    return switch (Elem) {
        Expression => self.toExpr(item),
        InitField => self.coerceInitField(item),
        ControlFlow.ForInput, ControlFlow.SwitchCaseItem => if (@TypeOf(item) == Elem)
            self.cloneAs(Elem, item)
        else
            .{ .expression = try self.toExpr(item) },
        else => self.cloneAs(Elem, item),
    };
}

fn toOwnedSlice(self: *Builder, comptime Elem: type, items: anytype) BuildError![]const Elem {
    const raw = unwrapSeq(items);
    if (@TypeOf(raw) == []const Elem or @TypeOf(raw) == []Elem)
        return self.cloneAs([]const Elem, raw);
    if (raw.len == 0) return &.{};
    const out = try self.allocator().alloc(Elem, raw.len);
    if (comptime @typeInfo(@TypeOf(raw)) == .@"struct") {
        inline for (raw, 0..) |item, idx| out[idx] = try self.coerceItem(Elem, item);
    } else {
        for (raw, out) |item, *slot| slot.* = try self.coerceItem(Elem, item);
    }
    return self.track(@as([]const Elem, out));
}

fn track(self: *Builder, ptr_or_slice: anytype) AllocError!@TypeOf(ptr_or_slice) {
    const info = @typeInfo(@TypeOf(ptr_or_slice)).pointer;
    if (info.size != .slice or ptr_or_slice.len != 0)
        try self.owned_ptrs.put(self.allocator(), NodeKey.fromPtr(ptr_or_slice), {});
    return ptr_or_slice;
}

fn freezeSlice(self: *Builder, comptime Elem: type, items: []const Elem) AllocError![]const Elem {
    if (items.len == 0) return &.{};
    return self.track(@as([]const Elem, try self.allocator().dupe(Elem, items)));
}

fn dupeOwned(self: *Builder, bytes: []const u8) AllocError![]const u8 {
    if (bytes.len == 0) return "";
    if (self.owned_ptrs.contains(NodeKey.fromPtr(bytes))) return bytes;
    return self.track(try self.allocator().dupe(u8, bytes));
}

fn box(self: *Builder, value: anytype) AllocError!*const @TypeOf(value) {
    comptime std.debug.assert(@sizeOf(@TypeOf(value)) > 0);
    const cell = try self.allocator().create(@TypeOf(value));
    cell.* = value;
    return self.track(@as(*const @TypeOf(value), cell));
}

fn trackLiteral(self: *Builder, literal: Expression) AllocError!Expression {
    const leaf = if (literal == .unary) unary_blk: {
        _ = try self.track(literal.unary.operand);
        break :unary_blk literal.unary.operand.*;
    } else literal;
    switch (leaf) {
        .integer_literal, .float_literal, .string_literal, .char_literal => |text| {
            _ = try self.track(text);
        },
        else => {},
    }
    return literal;
}

fn boxLiteral(self: *Builder, literal: Expression) AllocError!ExprPtr {
    return self.box(try self.trackLiteral(literal));
}

fn cloneAs(self: *Builder, comptime Target: type, value: Target) BuildError!Target {
    defer if (self.clone_memo.count() != 0) self.clone_memo.clearRetainingCapacity();
    return self.cloneVal(Target, value, 0);
}

fn validateUnionLeaf(comptime Target: type, value: Target) BuildError!void {
    if (Target == FunctionDeclaration.Modifier or Target == Declaration.Modifier)
        return descriptor_check.externLibrary(value);
    if (Target == PostfixOp and value == .field)
        return Identifier.validate(.identifier, value.field);
    if (Target == Declaration.Test.Name) return descriptor_check.testName(value, null);
    if (Target == Stmt and value == .comment) return descriptor_check.docComment(value.comment);
}

fn validateStructLeaves(comptime Target: type, value: Target) BuildError!void {
    if (Target == ControlFlow.Capture) return descriptor_check.capture(value);
    const info = @typeInfo(Target).@"struct";
    inline for (info.field_names, info.field_types) |name, FieldType| {
        const field_val = @field(value, name);
        if (FieldType == []const u8 or FieldType == ?[]const u8) {
            if (@as(?[]const u8, field_val)) |spelling| {
                if (comptime std.mem.eql(u8, name, "doc_comment"))
                    try descriptor_check.docComment(spelling)
                else
                    try descriptor_check.validateNameRole(
                        comptime descriptor_check.stringFieldRole(Target, name),
                        spelling,
                    );
            }
        } else if (@typeInfo(FieldType) == .@"union") try validateUnionLeaf(FieldType, field_val);
    }
}

fn beginClone(self: *Builder, key: NodeKey, depth: usize) BuildError!?usize {
    if (self.clone_memo.get(key)) |cached|
        return if (cached == 0) error.CycleDetected else cached;
    if (depth >= max_clone_depth) return error.DepthLimitExceeded;
    try self.clone_memo.put(self.allocator(), key, 0);
    return null;
}

fn cloneVal(self: *Builder, comptime Target: type, value: Target, depth: usize) BuildError!Target {
    if (Target == Expression.TypeDescription) return value;
    return switch (@typeInfo(Target)) {
        .void, .bool, .int, .float, .@"enum" => value,
        .optional => |info| if (value) |inner|
            try self.cloneVal(info.child, inner, depth)
        else
            null,
        .pointer => |info| if (comptime !info.attrs.@"const")
            @compileError("Builder expects const pointer, found " ++ @typeName(Target))
        else switch (info.size) {
            .one => ptr_blk: {
                if (info.child == Expression and isStaticExpr(value)) break :ptr_blk value;
                const key = NodeKey.fromPtr(value);
                if (self.owned_ptrs.contains(key)) break :ptr_blk value;
                if (try self.beginClone(key, depth)) |cached| break :ptr_blk @ptrFromInt(cached);
                const boxed = try self.box(try self.cloneVal(info.child, value.*, depth + 1));
                self.clone_memo.putAssumeCapacity(key, @intFromPtr(boxed));
                break :ptr_blk boxed;
            },
            .slice => slice_blk: {
                if (comptime info.sentinel_ptr != null)
                    @compileError("Builder unsupported sentinel slice: " ++ @typeName(Target));
                if (info.child == u8) break :slice_blk try self.dupeOwned(value);
                if (value.len == 0) break :slice_blk &.{};
                const key = NodeKey.fromPtr(value);
                if (self.owned_ptrs.contains(key)) break :slice_blk value;
                if (try self.beginClone(key, depth)) |cached|
                    break :slice_blk @as([*]const info.child, @ptrFromInt(cached))[0..value.len];
                const items = try self.allocator().alloc(info.child, value.len);
                for (value, items) |item, *slot|
                    slot.* = try self.cloneVal(info.child, item, depth + 1);
                _ = try self.track(items);
                self.clone_memo.putAssumeCapacity(key, @intFromPtr(items.ptr));
                break :slice_blk items;
            },
            else => @compileError("Builder unsupported pointer: " ++ @typeName(Target)),
        },
        .@"struct" => |info| struct_blk: {
            try validateStructLeaves(Target, value);
            var copied: Target = undefined;
            inline for (info.field_names, info.field_types) |name, FieldType|
                @field(copied, name) = try self.cloneVal(FieldType, @field(value, name), depth);
            break :struct_blk copied;
        },
        .@"union" => |info| if (comptime info.tag_type == null)
            @compileError("Builder requires tagged union, found " ++ @typeName(Target))
        else union_blk: {
            if (Target == Expression) try descriptor_check.exprLeaf(value, null);
            try validateUnionLeaf(Target, value);
            break :union_blk switch (value) {
                inline else => |payload, tag| @unionInit(
                    Target,
                    @tagName(tag),
                    try self.cloneVal(@TypeOf(payload), payload, depth),
                ),
            };
        },
        else => @compileError("Builder unsupported type: " ++ @typeName(Target)),
    };
}
