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
//! - Scoped builders (`blockBuilder`, `structBuilder`, `enumBuilder`, `unionBuilder`) are
//!   stack-local cursors backed by the parent arena and require no separate `deinit`. Passing
//!   `&block_builder` to `body` or `func` on the same `Builder` reuses its accumulated slice in
//!   `O(1)`. Note that `structBuilder`, `enumBuilder`, and `unionBuilder` borrow their initial
//!   `options` / `tag` until `finish()` validates and clones them into the arena; likewise,
//!   `BlockBuilder.label` is borrowed until `finish()` or `body()` validates and clones it.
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
//! - **Combinators** (`ptr`, `slice`, `array`, `opt`, `binary`, `unary`, `field`, `index`,
//!   `deref`, `call`, `builtinCall`, `callField`, `path`, `foldBinary`, `structInit`,
//!   `arrayInit`, `stmtDecl`, `stmtAssign`, `stmtOpAssign`, `stmtReturn`, `body`, `param`,
//!   `func`) normalize `Expression`, `*const Expression`, `*Expression`, `bool`, integer, and
//!   finite float operands automatically while rejecting ambiguous raw strings and bare enum
//!   literals at compile time.
//! - **Scoped builders** (`blockBuilder`, `structBuilder`, `enumBuilder`, `unionBuilder`) build
//!   multi-statement blocks and container declarations ergonomically. `BlockBuilder.let` and
//!   `varDecl` escape names directly without reserving in `NameScope` (consistent with
//!   `stmtDecl`); use `letFresh` or `reserveName` for deterministic collision avoidance.
//! - **Type reflection & literals:** `typeOf` reflects concrete portable Zig types into type
//!   expressions; `ident`/`enumLit` escape raw names explicitly; `identRaw` validates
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
const Expression = @import("Expression.zig").Expression;
const FunctionDeclaration = @import("FunctionDeclaration.zig");
const Identifier = @import("Identifier.zig");
const Literal = @import("Literal.zig");
const Allocator = std.mem.Allocator;

const Builder = @This();

/// Combined error set for descriptor construction and validation.
pub const BuildError = Allocator.Error || errors.IdentifierError || errors.LiteralError;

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
const BindingKind = @FieldType(Declaration, "kind");
const IdentError = AllocError || errors.IdentifierError;
const LitError = AllocError || errors.LiteralError;
const FreshError = IdentError || errors.IndexError;
const FuncError = BuildError || errors.DescriptorError;
const FreshBuildError = BuildError || errors.IndexError;
const NodeKey = descriptor_check.NodeKey;
const CloneMemo = NodeKey.Map(usize);
const true_expr: Expression = Literal.boolean(true);
const false_expr: Expression = Literal.boolean(false);

/// Options for `Builder.ptr` (`*T`, `*const T`, `*align(N) addrspace(...) volatile allowzero T`).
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

/// Options for `Builder.slice` (`[]T`, `[]const T`, `[:sentinel]const T`).
pub const SliceOptions = struct {
    /// Whether slice elements are `const` (`[]const T`).
    is_const: bool = false,
    /// Optional sentinel expression emitted as `[:sentinel]T`.
    sentinel: ?ExprPtr = null,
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

/// Options for `Builder.structBuilder` (layout, backing type, and container doc comment).
pub const StructOptions = struct {
    /// Struct memory layout (`.automatic`, `.@"extern"`, or `.@"packed"`).
    layout: Container.Layout = .automatic,
    /// Optional explicit integer backing type for `packed struct(T)`.
    backing_type: ?Expression = null,
    /// Optional `//!` container doc-comment text, validated and cloned by `finish()`.
    doc_comment: ?[]const u8 = null,
};

/// Options for `Builder.enumBuilder` (backing type, non-exhaustive catch-all, and doc comment).
pub const EnumOptions = struct {
    /// Optional explicit integer backing type for `enum(T)`.
    backing_type: ?Expression = null,
    /// Whether to emit a trailing `_` catch-all prong (`enum(T) { ..., _ }`).
    non_exhaustive: bool = false,
    /// Optional `//!` container doc-comment text, validated and cloned by `finish()`.
    doc_comment: ?[]const u8 = null,
};

/// Backing arena owning every string, slice, and descriptor allocated by this builder.
arena: std.heap.ArenaAllocator,
/// Arena-backed deterministic fresh-name scope cleared automatically by `reset` and `deinit`.
scope: Identifier.NameScope = .empty,
/// Immutable arena-owned descriptors and slices already validated and owned by `arena`.
owned_ptrs: NodeKey.Map(void) = .empty,
/// Reusable arena-backed per-call memoization table for shared external pointers and slices.
clone_memo: CloneMemo = .empty,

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
    /// Arena-backed statement buffer accumulated until `finish()` or `body()`.
    list: std.ArrayList(Stmt) = .empty,

    fn push(self: *Self, statement: Stmt) AllocError!void {
        try self.list.append(self.builder.allocator(), statement);
    }

    fn appendBinding(
        self: *Self,
        kind: BindingKind,
        escaped_name: []const u8,
        type_expr: anytype,
        value: anytype,
    ) BuildError!ExprPtr {
        const decl_stmt = try self.builder.stmtDeclRaw(kind, escaped_name, type_expr, value);
        const ident_ref = try self.builder.box(Expression{ .identifier = escaped_name });
        try self.push(decl_stmt);
        return ident_ref;
    }

    /// Emit `const <escaped raw_name> = <value>;` and return `*const Expression` referencing it.
    /// Does not reserve in `builder.scope`; use `letFresh` for automatic fresh names.
    pub fn let(self: *Self, raw_name: []const u8, value: anytype) BuildError!ExprPtr {
        return self.appendBinding(.constant, try self.builder.escape(raw_name), null, value);
    }

    /// Allocate a fresh `{raw_prefix}_{n}` name, emit `const {name} = <value>;`, and return its
    /// `*const Expression` handle.
    pub fn letFresh(self: *Self, raw_prefix: []const u8, value: anytype) FreshBuildError!ExprPtr {
        return self.appendBinding(.constant, try self.builder.freshName(raw_prefix), null, value);
    }

    /// Emit `var <escaped raw_name>[: type_expr] = <value>;` and return its `*const Expression`.
    /// Does not reserve in `builder.scope`.
    pub fn varDecl(
        self: *Self,
        raw_name: []const u8,
        type_expr: anytype,
        value: anytype,
    ) BuildError!ExprPtr {
        return self.appendBinding(.variable, try self.builder.escape(raw_name), type_expr, value);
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

    /// Append a discard assignment statement (`_ = value;`).
    ///
    /// Normalizes `value` using standard `Builder` operand rules (`Expression`,
    /// `*const Expression`, `*Expression`, `bool`, integer, or finite float) and deep-clones
    /// it into the parent builder's arena.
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

    /// Validate and clone any `label`, track accumulated statements in `builder`, and build
    /// an arena-owned `Block`.
    pub fn finish(self: *const Self) BuildError!Block {
        const label = if (self.label) |lbl| label_blk: {
            try descriptor_check.validateNameRole(.binding, lbl);
            break :label_blk try self.builder.dupeOwned(lbl);
        } else null;
        const tracked = try self.builder.track(@as([]const Stmt, self.list.items));
        return .{ .label = label, .statements = tracked };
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
    /// Arena-backed member buffer accumulated until `finish()`.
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
        try descriptor_check.docComment(options.doc_comment);
        const doc = if (options.doc_comment) |text| try self.builder.dupeOwned(text) else null;
        return self.push(.{ .field = .{
            .doc_comment = doc,
            .is_comptime = options.is_comptime,
            .name = try self.builder.escape(raw_name),
            .type_expression = try self.builder.toOpt(Expression, type_expr),
            .alignment = try self.builder.toOpt(Expression, options.alignment),
            .value = try self.builder.toOpt(Expression, default_val),
        } });
    }

    /// Append an enum tag field (`<escaped raw_name>[ = value],`).
    pub fn enumTag(self: *Self, raw_name: []const u8, value: anytype) BuildError!void {
        return self.field(raw_name, null, value, .{});
    }

    fn addConst(
        self: *Self,
        visibility: Declaration.Visibility,
        raw_name: []const u8,
        type_expr: anytype,
        value: anytype,
    ) BuildError!void {
        return self.push(.{ .declaration = .{
            .name = try self.builder.escape(raw_name),
            .declaration = .{
                .type_expression = try self.builder.toOpt(Expression, type_expr),
                .value = try self.builder.toExpr(value),
            },
            .visibility = visibility,
        } });
    }

    /// Append a `pub const <escaped raw_name>[: type_expr] = <value>;` member.
    pub fn pubConst(
        self: *Self,
        raw_name: []const u8,
        type_expr: anytype,
        value: anytype,
    ) BuildError!void {
        return self.addConst(.public, raw_name, type_expr, value);
    }

    /// Append a private `const <escaped raw_name>[: type_expr] = <value>;` member.
    pub fn constDecl(
        self: *Self,
        raw_name: []const u8,
        type_expr: anytype,
        value: anytype,
    ) BuildError!void {
        return self.addConst(.private, raw_name, type_expr, value);
    }

    fn addMethod(
        self: *Self,
        visibility: Declaration.Visibility,
        raw_name: []const u8,
        params: []const Param,
        return_type: anytype,
        statements: anytype,
        options: FuncOptions,
    ) FuncError!void {
        const name = try self.builder.escape(raw_name);
        const decl = try self.builder.func(params, return_type, statements, options);
        return self.push(.{ .function = .{
            .name = name,
            .declaration = decl,
            .visibility = visibility,
        } });
    }

    /// Append a `pub fn <escaped raw_name>(...)` member.
    pub fn pubMethod(
        self: *Self,
        raw_name: []const u8,
        params: []const Param,
        return_type: anytype,
        statements: anytype,
        options: FuncOptions,
    ) FuncError!void {
        return self.addMethod(.public, raw_name, params, return_type, statements, options);
    }

    /// Append a private `fn <escaped raw_name>(...)` member.
    pub fn method(
        self: *Self,
        raw_name: []const u8,
        params: []const Param,
        return_type: anytype,
        statements: anytype,
        options: FuncOptions,
    ) FuncError!void {
        return self.addMethod(.private, raw_name, params, return_type, statements, options);
    }

    /// Validate, deep-clone, and append any `Container.Member` (`field`, `declaration`,
    /// `function`, or `.@"test"`).
    pub fn addMember(self: *Self, member: Member) BuildError!void {
        return self.push(try self.builder.cloneAs(Member, member));
    }

    /// Finalize, validate, and arena-box the accumulated `Container`.
    pub fn finish(self: *const Self) BuildError!*const Container {
        try descriptor_check.docComment(self.doc_comment);
        const kind = try self.builder.cloneAs(Container.Kind, self.kind);
        const doc = if (self.doc_comment) |text| try self.builder.dupeOwned(text) else null;
        const tracked = try self.builder.track(@as([]const Member, self.members.items));
        return self.builder.box(Container{
            .doc_comment = doc,
            .kind = kind,
            .members = tracked,
        });
    }
};

/// Create a stack-local `BlockBuilder` accumulating statements into this builder's arena.
///
/// `label` is borrowed until `finish()` or `body()` validates and clones it into the arena.
pub fn blockBuilder(self: *Builder, label: ?[]const u8) BlockBuilder {
    return .{ .builder = self, .label = label };
}

/// Create a stack-local `ContainerBuilder` for a `struct` container.
///
/// `options` (`backing_type`, `doc_comment`) are borrowed until `finish()` clones them.
pub fn structBuilder(self: *Builder, options: StructOptions) ContainerBuilder {
    return .{
        .builder = self,
        .doc_comment = options.doc_comment,
        .kind = .{ .@"struct" = .{
            .layout = options.layout,
            .backing_type = options.backing_type,
        } },
    };
}

/// Create a stack-local `ContainerBuilder` for an `enum` container.
///
/// `options` (`backing_type`, `doc_comment`) are borrowed until `finish()` clones them.
pub fn enumBuilder(self: *Builder, options: EnumOptions) ContainerBuilder {
    return .{
        .builder = self,
        .doc_comment = options.doc_comment,
        .kind = .{ .@"enum" = .{
            .backing_type = options.backing_type,
            .non_exhaustive = options.non_exhaustive,
        } },
    };
}

/// Create a stack-local `ContainerBuilder` for a `union` container.
///
/// `tag` is borrowed until `finish()` clones it into the arena.
pub fn unionBuilder(self: *Builder, tag: Container.UnionTag) ContainerBuilder {
    return .{ .builder = self, .kind = .{ .@"union" = tag } };
}

/// Create a new owning builder backed by `backing_allocator`.
pub fn init(backing_allocator: Allocator) Builder {
    return .{ .arena = std.heap.ArenaAllocator.init(backing_allocator) };
}

/// Release every allocation owned by this builder, including its embedded `NameScope`.
///
/// Invalidates all arena-backed pointers, slices, and names previously returned by this builder.
pub fn deinit(self: *Builder) void {
    self.scope = .empty;
    self.owned_ptrs = .empty;
    self.clone_memo = .empty;
    self.arena.deinit();
}

/// Reset the arena according to `mode` and clear the embedded `NameScope` and ownership set.
///
/// Invalidates all arena-backed pointers, slices, and names previously returned by this builder.
/// Returns `true` on success or `false` if shrinking memory failed (see `ArenaAllocator.reset`).
pub fn reset(self: *Builder, mode: std.heap.ArenaAllocator.ResetMode) bool {
    self.scope = .empty;
    self.owned_ptrs = .empty;
    self.clone_memo = .empty;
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
/// Use `identRaw` instead for already-escaped spellings (from `freshName`/`reserveName`),
/// Zig primitives (`"u32"`, `"type"`, `"usize"`), or the discard `"_"`.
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

fn escapeComptimeId(comptime raw: []const u8) []const u8 {
    if (std.zig.isValidId(raw) and !std.zig.isPrimitive(raw) and !std.zig.isUnderscore(raw))
        return raw;
    return comptime std.fmt.comptimePrint("{f}", .{std.zig.fmtId(raw)});
}

fn hasBitRangeAlign(comptime TargetType: type) bool {
    const name = @typeName(TargetType);
    const start = std.mem.find(u8, name, "align(") orelse return false;
    const after = name[start + "align(".len ..];
    const close = std.mem.findScalar(u8, after, ')') orelse return false;
    return std.mem.findScalar(u8, after[0..close], ':') != null;
}

fn isDefaultPayload(comptime payload: anytype) bool {
    const Payload = @TypeOf(payload);
    if (@typeInfo(Payload) != .@"struct") return false;
    const info = @typeInfo(Payload).@"struct";
    for (info.field_names, info.field_types, info.field_attrs) |name, FieldType, attr| {
        const def = attr.defaultValue(FieldType) orelse return false;
        if (!std.meta.eql(@field(payload, name), def)) return false;
    }
    return true;
}

/// Reflect a concrete, portable Zig type `T` into a `zast` type `Expression`.
///
/// Supports primitives (`void`, `bool`, `noreturn`, `type`, `anyopaque`, integers, floats),
/// optionals, arrays (with sentinels), pointers and slices (`const`, `volatile`, `allowzero`,
/// non-natural `align`, non-generic `addrspace`, sentinels, and `[*c]`), `anyerror` and
/// explicit `error{ ... }` sets, error unions, and non-generic function types (`callconv`,
/// `noalias`, `varargs`).
///
/// Rejects named structs, enums, unions, custom opaques, `comptime_int`, `comptime_float`,
/// generic function types, and packed bit-range pointers (`*align(N:bit:size) T`) at compile
/// time via `@compileError`.
pub fn typeOf(self: *Builder, comptime TargetType: type) AllocError!ExprPtr {
    if (comptime TargetType == anyopaque) return self.box(Expression.ident("anyopaque"));
    return switch (comptime @typeInfo(TargetType)) {
        .void, .bool, .noreturn, .type, .int, .float => self.box(
            Expression.ident(@typeName(TargetType)),
        ),
        .optional => |info| self.box(Expression{ .optional_type = try self.typeOf(info.child) }),
        .array => |info| self.box(Expression{ .array_type = .{
            .length = try self.uint(@as(usize, info.len)),
            .sentinel = if (comptime info.sentinel()) |sent|
                try self.sentinelExpr(info.child, sent)
            else
                null,
            .child_type = try self.typeOf(info.child),
        } }),
        .pointer => |info| pointer_blk: {
            if (comptime info.attrs.@"align" != null and hasBitRangeAlign(TargetType))
                @compileError(
                    "Builder.typeOf does not support packed bit-range pointers: " ++
                        @typeName(TargetType),
                );
            const sent = if (comptime info.sentinel_ptr != null)
                try self.sentinelExpr(info.child, info.sentinel().?)
            else
                null;
            const natural = if (comptime info.child == anyopaque) 1 else @alignOf(info.child);
            const spec: Expression.PointerType = .{
                .child_type = try self.typeOf(info.child),
                .kind = switch (info.size) {
                    .one => .single,
                    .c => .c,
                    .many => .{ .many = sent },
                    .slice => .{ .slice = sent },
                },
                .is_const = info.attrs.@"const",
                .is_volatile = info.attrs.@"volatile",
                .is_allowzero = info.size != .c and info.attrs.@"allowzero",
                .alignment = if (comptime info.attrs.@"align") |val|
                    if (val != natural) try self.uint(val) else null
                else
                    null,
                .@"addrspace" = if (comptime info.attrs.@"addrspace") |space|
                    if (space != .generic)
                        try self.box(Expression{
                            .enum_literal = escapeComptimeId(@tagName(space)),
                        })
                    else
                        null
                else
                    null,
            };
            break :pointer_blk self.box(Expression{ .pointer_type = try self.box(spec) });
        },
        .error_set => |info| if (info.error_names) |names| err_blk: {
            const escaped: []const []const u8 = comptime esc_blk: {
                var items: [names.len][]const u8 = undefined;
                for (names, 0..) |name, idx| items[idx] = escapeComptimeId(name);
                const frozen = items;
                break :esc_blk &frozen;
            };
            break :err_blk self.box(Expression{ .error_set_type = escaped });
        } else self.box(Expression.ident("anyerror")),
        .error_union => |info| self.box(Expression{ .error_union_type = .{
            .error_set = try self.typeOf(info.error_set),
            .payload_type = try self.typeOf(info.payload),
        } }),
        .@"fn" => |info| func_blk: {
            if (comptime info.is_generic)
                @compileError("Builder.typeOf does not support generic function types");
            const ret_type = info.return_type orelse
                @compileError("Builder.typeOf does not support generic function return types");
            const params = try self.allocator().alloc(Param, info.param_types.len);
            inline for (info.param_types, info.param_attrs, 0..) |param_type, attrs, idx| {
                params[idx] = .{
                    .qualifier = if (attrs.@"noalias") .@"noalias" else .none,
                    .type_spec = if (param_type) |concrete|
                        .{ .explicit = (try self.typeOf(concrete)).* }
                    else
                        .@"anytype",
                };
            }
            _ = try self.track(@as([]const Param, params));
            const callconv_expr: ?Expression = comptime callconv_blk: {
                const conv = info.attrs.@"callconv";
                if (conv == .auto) break :callconv_blk null;
                if (std.meta.eql(conv, std.builtin.CallingConvention.c))
                    break :callconv_blk Expression.tag("c");
                const tag_name = escapeComptimeId(@tagName(conv));
                const payload = @field(conv, @tagName(conv));
                if (@TypeOf(payload) == void) break :callconv_blk .{ .enum_literal = tag_name };
                if (isDefaultPayload(payload)) {
                    const empty_init: Expression.Initializer = .{};
                    const fields = [_]InitField{.{
                        .name = tag_name,
                        .value = .{ .initializer = &empty_init },
                    }};
                    const callconv_init: Expression.Initializer = .{
                        .entries = .{ .fields = &fields },
                    };
                    break :callconv_blk Expression{ .initializer = &callconv_init };
                }
                @compileError(
                    "Builder.typeOf unsupported calling convention (" ++
                        @tagName(conv) ++ "): non-default options",
                );
            };
            const fn_ptr = try self.box(FunctionDeclaration{
                .parameters = params,
                .is_var_args = info.attrs.varargs,
                .calling_convention = callconv_expr,
                .return_type = (try self.typeOf(ret_type)).*,
            });
            break :func_blk self.box(Expression{ .function_type = fn_ptr });
        },
        else => @compileError("Builder.typeOf does not support type: " ++ @typeName(TargetType)),
    };
}

fn sentinelExpr(self: *Builder, comptime Child: type, comptime value: Child) AllocError!ExprPtr {
    return switch (@typeInfo(Child)) {
        .int => self.int(value),
        .bool => boolean(value),
        .optional => if (value == null)
            nullExpr()
        else
            @compileError("Builder.typeOf supports only null optional sentinels"),
        else => @compileError("Builder.typeOf unsupported sentinel type: " ++ @typeName(Child)),
    };
}

/// Allocate a single-item pointer type (`*child` with optional qualifiers in `options`).
pub fn ptr(self: *Builder, child: anytype, options: PtrOptions) BuildError!ExprPtr {
    return self.ptrExpr(try self.toExprPtr(child), .single, options);
}

/// Allocate a slice type (`[]child`, `[]const child`, or `[:sentinel]child`).
pub fn slice(self: *Builder, child: anytype, options: SliceOptions) BuildError!ExprPtr {
    const sent = try self.toOpt(ExprPtr, options.sentinel);
    return self.ptrExpr(try self.toExprPtr(child), .{ .slice = sent }, .{
        .is_const = options.is_const,
    });
}

/// Allocate a fixed-length array type (`[length]child`).
pub fn array(self: *Builder, length: anytype, child: anytype) BuildError!ExprPtr {
    const len_ptr = try self.toExprPtr(length);
    const child_ptr = try self.toExprPtr(child);
    return self.box(Expression{ .array_type = .{ .length = len_ptr, .child_type = child_ptr } });
}

/// Allocate an optional type (`?child`).
pub fn opt(self: *Builder, child: anytype) BuildError!ExprPtr {
    return self.box(Expression{ .optional_type = try self.toExprPtr(child) });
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
    var current = try self.ident(segments[0]);
    for (segments[1..]) |segment| current = try self.field(current, segment);
    return current;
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
/// Rejects an empty tuple or zero-length array at compile time and asserts a non-empty slice at
/// runtime. A single operand returns its normalized pointer directly without re-boxing.
pub fn foldBinary(self: *Builder, operator: BinOp, operands: anytype) BuildError!ExprPtr {
    const raw = unwrapSeq(operands);
    const raw_info = @typeInfo(@TypeOf(raw));
    if (comptime (raw_info == .@"struct" or raw_info == .array) and raw.len == 0)
        @compileError("foldBinary requires at least one operand");
    var acc: ?ExprPtr = null;
    if (comptime raw_info == .@"struct") {
        inline for (raw) |item| acc = try self.foldStep(operator, acc, item);
    } else {
        std.debug.assert(raw.len != 0);
        for (raw) |item| acc = try self.foldStep(operator, acc, item);
    }
    return acc.?;
}

fn initExpr(self: *Builder, type_ptr: ?ExprPtr, entries: InitEntries) AllocError!ExprPtr {
    return self.box(Expression{ .initializer = try self.box(Expression.Initializer{
        .type_expression = type_ptr,
        .entries = entries,
    }) });
}

/// Allocate a struct/union initializer (`[Type]{ .field = value, ... }`).
pub fn structInit(
    self: *Builder,
    type_expr: anytype,
    fields: []const InitField,
) BuildError!ExprPtr {
    const type_ptr = try self.toOpt(ExprPtr, type_expr);
    return self.initExpr(type_ptr, .{ .fields = try self.cloneAs([]const InitField, fields) });
}

/// Allocate an array/tuple initializer (`[Type]{ elem0, elem1, ... }`).
pub fn arrayInit(self: *Builder, type_expr: anytype, elements: anytype) BuildError!ExprPtr {
    const type_ptr = try self.toOpt(ExprPtr, type_expr);
    return self.initExpr(type_ptr, .{ .elements = try self.toOwnedSlice(Expression, elements) });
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

/// Construct a local `const`/`var` statement using a pre-formatted binding `spelling`.
pub fn stmtDeclRaw(
    self: *Builder,
    kind: BindingKind,
    spelling: []const u8,
    type_expr: anytype,
    value: anytype,
) BuildError!Stmt {
    try descriptor_check.validateNameRole(.binding, spelling);
    const name = try self.dupeOwned(spelling);
    return .{ .declaration = .{
        .name = name,
        .declaration = .{
            .kind = kind,
            .type_expression = try self.toOpt(Expression, type_expr),
            .value = try self.toExpr(value),
        },
    } };
}

/// Construct a plain assignment statement (`target = value;`).
pub fn stmtAssign(self: *Builder, target: anytype, value: anytype) BuildError!Stmt {
    const lhs = try self.toExpr(target);
    const rhs = try self.toExpr(value);
    return .{ .assignment = .{ .target = lhs, .value = rhs } };
}

/// Construct a compound assignment statement (`target <operator>= value;`).
pub fn stmtOpAssign(
    self: *Builder,
    operator: AssignOp,
    target: anytype,
    value: anytype,
) BuildError!Stmt {
    const lhs = try self.toExpr(target);
    const rhs = try self.toExpr(value);
    return .{ .assignment = .{ .operator = operator, .target = lhs, .value = rhs } };
}

/// Construct a `return;` or `return value;` statement (`value` may be `null` or any operand).
pub fn stmtReturn(self: *Builder, value: anytype) BuildError!Stmt {
    return .{ .expression = .{ .@"return" = try self.toOpt(ExprPtr, value) } };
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

/// Normalize a `ControlFlow.Body`, `Block`, `BlockBuilder` (value or pointer),
/// `Block.Statement`, `Expression` (value or pointer), or statement list/tuple into a
/// `ControlFlow.Body`.
///
/// Passing an `Expression`, `*const Expression`, or `*Expression` wraps it in a single
/// expression statement (`.{ .statement = &.{ .expression = value } }`), validating and
/// deep-cloning it into the builder arena.
pub fn body(self: *Builder, value: anytype) BuildError!ControlFlow.Body {
    const ValType = @TypeOf(value);
    if (ValType == ControlFlow.Body) return self.cloneAs(ControlFlow.Body, value);
    if (ValType == Block) return .{ .block = try self.cloneAs(Block, value) };
    if (comptime isBlockBuilder(ValType))
        return .{ .block = try self.blockFromBuilder(value) };
    if (ValType == Stmt) return .{ .statement = try self.create(Stmt, value) };
    if (ValType == Expression or ValType == ExprPtr or ValType == *Expression)
        return .{ .statement = try self.box(Stmt{ .expression = try self.toExpr(value) }) };
    return .{ .block = .{ .statements = try self.toOwnedSlice(Stmt, value) } };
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
        .alignment = if (options.alignment) |expr_ptr| expr_ptr.* else null,
        .@"addrspace" = if (options.@"addrspace") |expr_ptr| expr_ptr.* else null,
        .@"linksection" = if (options.@"linksection") |expr_ptr| expr_ptr.* else null,
        .calling_convention = if (options.calling_convention) |expr_ptr| expr_ptr.* else null,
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

fn ptrExpr(
    self: *Builder,
    child_ptr: ExprPtr,
    kind: Expression.PointerType.Kind,
    options: PtrOptions,
) BuildError!ExprPtr {
    const spec: Expression.PointerType = .{
        .child_type = child_ptr,
        .kind = kind,
        .is_const = options.is_const,
        .is_volatile = options.is_volatile,
        .is_allowzero = options.is_allowzero,
        .alignment = try self.toOpt(ExprPtr, options.alignment),
        .@"addrspace" = try self.toOpt(ExprPtr, options.@"addrspace"),
    };
    return self.box(Expression{ .pointer_type = try self.box(spec) });
}

fn toExpr(self: *Builder, operand: anytype) BuildError!Expression {
    const OperandType = @TypeOf(operand);
    if (OperandType == ExprPtr or OperandType == *Expression) {
        const expr_ptr: ExprPtr = operand;
        if (expr_ptr == &true_expr or expr_ptr == &false_expr or
            expr_ptr == &Literal.null_value or expr_ptr == &Literal.undefined_value or
            self.owned_ptrs.contains(NodeKey.fromPtr(expr_ptr)))
            return expr_ptr.*;
        return self.cloneAs(Expression, expr_ptr.*);
    }
    if (OperandType == Expression) return self.cloneAs(Expression, operand);
    if (OperandType == bool) return Literal.boolean(operand);
    return switch (@typeInfo(OperandType)) {
        .comptime_int, .int => self.trackLiteral(try Literal.int(self.allocator(), operand)),
        .comptime_float, .float => self.trackLiteral(try Literal.float(self.allocator(), operand)),
        else => @compileError(
            "Builder operand expects Expression, *const Expression, bool, integer, or float; " ++
                "got " ++ @typeName(OperandType) ++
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
    return if (Elem == Expression) self.toExpr(item) else self.cloneAs(Elem, item);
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
    const leaf = if (literal == .unary) unr_blk: {
        _ = try self.track(literal.unary.operand);
        break :unr_blk literal.unary.operand.*;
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
    return self.cloneVal(Target, value);
}

fn validateUnionLeaf(comptime Target: type, value: Target) BuildError!void {
    if (Target == FunctionDeclaration.Modifier or Target == Declaration.Modifier)
        return descriptor_check.externLibrary(value);
    if (Target == PostfixOp and value == .field)
        return Identifier.validate(.identifier, value.field);
    if (Target == Declaration.Test.Name) return descriptor_check.testName(value, null);
}

fn validateStructLeaves(comptime Target: type, value: Target) BuildError!void {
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

fn cloneVal(self: *Builder, comptime Target: type, value: Target) BuildError!Target {
    if (Target == Expression.TypeDescription) return value;
    return switch (@typeInfo(Target)) {
        .void, .bool, .int, .float, .@"enum" => value,
        .optional => |info| if (value) |inner| try self.cloneVal(info.child, inner) else null,
        .pointer => |info| if (comptime !info.attrs.@"const")
            @compileError("Builder expects const pointer, found " ++ @typeName(Target))
        else switch (info.size) {
            .one => ptr_blk: {
                if (info.child == Expression and (value == &true_expr or value == &false_expr or
                    value == &Literal.null_value or value == &Literal.undefined_value))
                    break :ptr_blk value;
                const key = NodeKey.fromPtr(value);
                if (self.owned_ptrs.contains(key)) break :ptr_blk value;
                if (self.clone_memo.get(key)) |cached| break :ptr_blk @ptrFromInt(cached);
                const boxed = try self.box(try self.cloneVal(info.child, value.*));
                try self.clone_memo.put(self.allocator(), key, @intFromPtr(boxed));
                break :ptr_blk boxed;
            },
            .slice => slice_blk: {
                if (comptime info.sentinel_ptr != null)
                    @compileError("Builder unsupported sentinel slice: " ++ @typeName(Target));
                if (info.child == u8) break :slice_blk try self.dupeOwned(value);
                if (value.len == 0) break :slice_blk &.{};
                const key = NodeKey.fromPtr(value);
                if (self.owned_ptrs.contains(key)) break :slice_blk value;
                if (self.clone_memo.get(key)) |cached|
                    break :slice_blk @as([*]const info.child, @ptrFromInt(cached))[0..value.len];
                const items = try self.allocator().alloc(info.child, value.len);
                for (value, items) |item, *slot| slot.* = try self.cloneVal(info.child, item);
                _ = try self.track(items);
                try self.clone_memo.put(self.allocator(), key, @intFromPtr(items.ptr));
                break :slice_blk items;
            },
            else => @compileError("Builder unsupported pointer: " ++ @typeName(Target)),
        },
        .@"struct" => |info| struct_blk: {
            try validateStructLeaves(Target, value);
            var copied: Target = undefined;
            inline for (info.field_names, info.field_types) |name, FieldType|
                @field(copied, name) = try self.cloneVal(FieldType, @field(value, name));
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
                    try self.cloneVal(@TypeOf(payload), payload),
                ),
            };
        },
        else => @compileError("Builder unsupported type: " ++ @typeName(Target)),
    };
}
