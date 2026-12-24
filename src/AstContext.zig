//! Unmanaged storage used to construct one Zig file's tokens and AST nodes.
//!
//! ## Lifecycle
//!
//! Prefer `AstContext.init(allocator)` (reserving `.root` at index zero),
//! `emitChecked` or `emitCheckedWithOptions` (running preflight descriptor
//! validation before emitting and poisoning `state` to `.failed` on mid-emission
//! error), and `finishOwned` (verifying AST buffer invariants and returning
//! single-owner `OwnedAst`). The legacy `.{}` path with manual `.root`
//! reservation and `finish` remains supported under the same checks.
//!
//! Tokens describe source spelling; nodes describe how the constructs connect.
//! Both must agree for rendering to work. `source.items` contains unformatted
//! token text, not the pretty-printed result. Call `finishOwned` (or `finish`)
//! after emission, then render the returned tree with `renderAlloc`.
//!
//! ## Ownership and errors
//!
//! Pass the same allocator to every allocating method and to `deinit`.
//! Descriptions can use a separate arena; AST buffers must remain valid for
//! the finished tree's lifetime.
//!
//! Buffer growth invalidates pointers and slices into `source`, `tokens`,
//! `nodes`, and `extra_data`. Keep indexes and reacquire buffer views after
//! recursive emission; borrowed spellings and input slices must not alias
//! buffers being grown.
//!
//! Node, token, source-offset, and extra-data counts must fit their `u32` and
//! sentinel limits. Checked paths validate root presence, lifecycle state,
//! and `u32`/sentinel limits. `token` requires an explicit spelling for tags
//! without a built-in lexeme. The caller is responsible for supplying a valid
//! Zig spelling for the tag. Checked paths do not parse or compile the
//! generated syntax.
//!
//! Readiness, preflight validation (`emitChecked`/`emitCheckedWithOptions`),
//! and structural AST invariant checks (`finishOwned`/`finish`) run before any
//! buffer mutation and leave `state` and buffers unchanged on failure. Once
//! emission or finalization begins mutating buffers, errors set `state` to
//! `.failed` without rolling back partial writes. Clean up a failed context via
//! `deinit` rather than retrying or rendering. Direct writes to public buffer
//! fields can bypass `emitChecked` guarantees until checked at finalization.
//!
//! ## Complete example
//!
//! Save as `example_test.zig` in `zast/` and run
//! `zig test --dep zast -Mroot=example_test.zig -Mzast=src/root.zig`.
//!
//! ```zig
//! const std = @import("std");
//! const AstContext = @import("zast").AstContext;
//! const Declaration = @import("zast").Declaration;
//!
//! test "render a generated declaration" {
//!     const allocator = std.testing.allocator;
//!     var context = try AstContext.init(allocator);
//!     defer context.deinit(allocator);
//!
//!     const answer: Declaration = .{
//!         .value = .{ .integer_literal = "42" },
//!     };
//!     try context.emitChecked(allocator, answer, "answer", .public);
//!
//!     var owned = try context.finishOwned(allocator);
//!     defer owned.deinit(allocator);
//!     const rendered_source = try owned.renderAlloc(allocator);
//!     defer allocator.free(rendered_source);
//!     try std.testing.expectEqualStrings(
//!         "pub const answer = 42;\n",
//!         rendered_source,
//!     );
//! }
//! ```
//!
//! ### Expected output
//!
//! Formatted source in `rendered_source`:
//!
//! ```zig
//! pub const answer = 42;
//! ```

const std = @import("std");
const descriptor_check = @import("descriptor_check.zig");
const errors = @import("errors.zig");
const Block = @import("Block.zig");
const Container = @import("Container.zig");
const ControlFlow = @import("ControlFlow.zig");
const Declaration = @import("Declaration.zig");
const Diagnostics = @import("Diagnostics.zig");
const expr_mod = @import("Expression.zig");
const Expression = expr_mod.Expression;
const Field = @import("Field.zig");
const FunctionDeclaration = @import("FunctionDeclaration.zig");
const token_check = @import("token_check.zig");
const Validation = @import("Validation.zig");
const Ast = std.zig.Ast;
const Token = std.zig.Token;
const Allocator = std.mem.Allocator;
const ResultError = Allocator.Error || Error;
/// The file itself is the `AstContext` struct; no allocator is stored in it.
const Self = @This();

/// Lifecycle state enforcing fail-closed checked emission and single finalization.
pub const LifecycleState = enum {
    /// Default zero-initialized (`.{}`) or `init`-created context accepting emissions,
    /// direct appends, and finalization.
    building,
    /// Poisoned after a failed `emitChecked` or `finishOwned`; all mutating or
    /// finalizing operations return `error.InvalidLifecycle` and only `deinit` is valid.
    failed,
    /// Buffers transferred to an `Ast` or `OwnedAst`; all mutating or finalizing
    /// operations return `error.InvalidLifecycle` and only `deinit` is valid.
    finalized,
};

/// Errors reported by `AstContext` lifecycle, root, spelling, invariant, and capacity checks.
///
/// Alias of `zast.ContextError` (`MissingRootNode`, `InvalidRootNode`,
/// `InvalidLifecycle`, `IndexOverflow`, `MissingTokenSpelling`,
/// `InvalidAstInvariant`).
pub const Error = errors.ContextError;

/// Single-owner wrapper packaging `std.zig.Ast` and its separately freed source buffer.
///
/// `tree` borrows `source`. Calling `deinit` frees `tree` before `source` with the
/// creating allocator, then invalidates `self`; never use `tree` after `deinit`.
pub const OwnedAst = struct {
    /// Finalized Zig syntax tree borrowing `source`.
    tree: Ast,
    /// Owned sentinel-terminated token source text freed by `deinit`.
    source: [:0]const u8,

    /// Free `tree` and `source` in required order using the creating allocator.
    ///
    /// Call at most once; invalidates `self.* = undefined`.
    pub fn deinit(self: *OwnedAst, allocator: Allocator) void {
        self.tree.deinit(allocator);
        allocator.free(self.source);
        self.* = undefined;
    }

    /// Format this syntax tree as newly allocated Zig source owned by the caller.
    ///
    /// Formats syntax only without compiling or type-checking. Caller frees the
    /// returned slice with `allocator`; propagates `Allocator.Error`.
    pub fn renderAlloc(self: *const OwnedAst, allocator: Allocator) Allocator.Error![]u8 {
        return self.tree.renderAlloc(allocator);
    }
};

// Return the largest element count `<= sentinel_limit` whose `List.growCapacity`
// byte size cannot overflow `usize` inside `std.MultiArrayList.capacityInBytes`.
fn maxMultiArrayCount(comptime List: type, comptime sentinel_limit: u32) u32 {
    return comptime limit_blk: {
        const max_capacity = std.math.maxInt(usize) / List.capacityInBytes(1);
        var low: usize = 0;
        var high: usize = @min(@as(usize, sentinel_limit), max_capacity);
        while (low < high) {
            const mid = low + (high - low + 1) / 2;
            if (List.growCapacity(mid) <= max_capacity) low = mid else high = mid - 1;
        }
        break :limit_blk @intCast(low);
    };
}

/// Maximum `nodes.len` leaving `Ast.Node.OptionalIndex.none` unaliased and
/// `Ast.NodeList` growth byte sizes within `usize` (equals `0xffffffff` on 64-bit).
pub const max_node_count: u32 = maxMultiArrayCount(
    Ast.NodeList,
    @backingInt(Ast.Node.OptionalIndex.none),
);
/// Maximum `tokens.len` leaving `Ast.OptionalTokenIndex.none` unaliased and
/// `Ast.TokenList` growth byte sizes within `usize` (equals `0xffffffff` on 64-bit).
pub const max_token_count: u32 = maxMultiArrayCount(
    Ast.TokenList,
    @backingInt(Ast.OptionalTokenIndex.none),
);
/// Maximum `source` byte length, including any separating space and trailing NUL.
pub const max_source_bytes: u32 = std.math.maxInt(Ast.ByteOffset);
/// Maximum `extra_data` and `declarations` count fitting `u32` indexes and ranges.
pub const max_extra_words: u32 = std.math.maxInt(u32);

/// Owned, growable token text. `token` separates non-`.eof` spellings with spaces.
/// Add the zero sentinel only when transferring this buffer into an `Ast`.
source: std.ArrayList(u8) = .empty,
/// Token tags and byte offsets into `source`; token indexes address this list.
tokens: Ast.TokenList = .empty,
/// Syntax nodes and their links. Node zero must be the file's `.root` node.
nodes: Ast.NodeList = .empty,
/// Packed `u32` payloads used by node layouts that cannot store all data inline.
/// A node's tag determines whether entries hold indexes, ranges, or other data.
extra_data: std.ArrayList(u32) = .empty,
/// Root declaration node indexes, in source order. Finalization copies these
/// into `extra_data` and assigns that range to the root node.
declarations: std.ArrayList(u32) = .empty,
/// Current lifecycle phase; defaults to `.building` for `.{}` compatibility.
/// Direct writes to public buffer fields bypass checked guards.
state: LifecycleState = .building,

/// Create a context in `.building` state with node zero reserved as `.root`.
///
/// Uses `allocator` for the initial node slot and leaves no allocations behind on
/// `error.OutOfMemory`. Release the returned context with `deinit(allocator)` on
/// both success and failure (including after `finishOwned` or `finish`).
pub fn init(allocator: Allocator) Allocator.Error!Self {
    var context: Self = .{};
    try context.nodes.append(allocator, .{ .tag = .root, .main_token = 0, .data = undefined });
    return context;
}

/// Release buffers still owned here with the allocator used to allocate them.
///
/// Buffers moved out by `finishOwned` or `finish` are no longer owned here:
/// release them via `OwnedAst.deinit`, or on the legacy `finish` path free
/// `tree` and its saved `source` separately. Still call `deinit` after
/// finalization because `declarations` remains owned here. Sets `self.* =
/// undefined`; do not reuse without reinitializing via `init` or `.{}`.
pub fn deinit(self: *Self, allocator: Allocator) void {
    inline for (.{ "source", "tokens", "nodes", "extra_data", "declarations" }) |field_name| {
        @field(self, field_name).deinit(allocator);
    }
    self.* = undefined;
}

/// Return `current_len + added_len` as `u32`, rejecting sums above `max_end`.
///
/// Pure check: allocates nothing and performs no mutations.
///
/// ### Errors
///
/// Returns `error.IndexOverflow` on `usize` addition overflow or when the sum
/// exceeds `max_end`.
///
/// ### Example
///
/// Inside a test with `std` and `const AstContext = @import("zast").AstContext;`:
///
/// ```zig
/// try std.testing.expectEqual(@as(u32, 15), try AstContext.checkedEnd(10, 5, 100));
/// try std.testing.expectError(
///     error.IndexOverflow,
///     AstContext.checkedEnd(AstContext.max_node_count, 1, AstContext.max_node_count),
/// );
/// ```
///
/// ### Expected result
///
/// No text is printed. First call returns `15`; second returns `error.IndexOverflow`.
pub fn checkedEnd(current_len: usize, added_len: usize, max_end: u32) errors.IndexError!u32 {
    const end = std.math.add(usize, current_len, added_len) catch return error.IndexOverflow;
    if (end > max_end) return error.IndexOverflow;
    return @intCast(end);
}

/// Check that `lexeme_len` bytes, optional space, and trailing NUL fit `max_source_bytes`.
///
/// Reserves `current_len + lexeme_len + 2` bytes for non-`.eof` tokens (accounting for
/// the separating space and NUL sentinel) or `current_len + lexeme_len + 1` for `.eof`.
/// Pure check: allocates nothing and performs no mutations.
///
/// ### Errors
///
/// Returns `error.IndexOverflow` if any intermediate sum overflows `usize` or
/// exceeds `max_source_bytes`.
///
/// ### Example
///
/// Inside a test with `std` and `const AstContext = @import("zast").AstContext;`:
///
/// ```zig
/// try std.testing.expectEqual(
///     @as(u32, 15),
///     try AstContext.checkedSourceEnd(10, 3, .identifier),
/// );
/// try std.testing.expectEqual(@as(u32, 11), try AstContext.checkedSourceEnd(10, 0, .eof));
/// ```
///
/// ### Expected result
///
/// No text is printed. Returns `15` for `.identifier` and `11` for `.eof`.
pub fn checkedSourceEnd(
    current_len: usize,
    lexeme_len: usize,
    tag: Token.Tag,
) errors.IndexError!u32 {
    const after_lexeme = try checkedEnd(current_len, lexeme_len, max_source_bytes);
    return checkedEnd(after_lexeme, @as(usize, @intFromBool(tag != .eof)) + 1, max_source_bytes);
}

fn ensureTokenWritable(self: *const Self) Error!void {
    const has_eof = self.tokens.len != 0 and self.tokens.items(.tag)[self.tokens.len - 1] == .eof;
    if (self.state != .building or has_eof) return error.InvalidLifecycle;
}

/// Validate `.building` state, `.root` at node zero, and absence of a trailing `.eof`.
fn validateReady(self: *const Self) Error!void {
    try self.ensureTokenWritable();
    if (self.nodes.len == 0) return error.MissingRootNode;
    if (self.nodes.items(.tag)[0] != .root) return error.InvalidRootNode;
}

/// Validate and emit one named root declaration with default `Validation.Options`.
///
/// ### Preconditions and errors
///
/// `description` must be a `Declaration`, `Container`, or `FunctionDeclaration`
/// (by value or single-item pointer), or a custom root emitter implementing
/// `emit(allocator, *AstContext, name, visibility)`.
/// Readiness checks and `Validation.validate` run before any buffer
/// writes; errors from readiness or preflight leave `state` (`.building`) and
/// all context buffers untouched so the context remains usable. Default
/// preflight enforces `max_depth = 512`, `max_emitted_nodes = 1_000_000`,
/// token-spelling validation (including integer-only `.integer_literal`), and
/// rejects `[*c]allowzero`; raise limits or disable spelling checks through
/// `emitCheckedWithOptions`, or use unchecked `emitDecl` to opt out. Any error
/// returned after preflight passes by `emitDecl` (allocation,
/// `AstContext.Error`, `ParameterCountMismatch`, or custom emitter error)
/// transitions `state` to `.failed` without rolling back partial writes; call
/// `deinit(allocator)` rather than retrying or finalizing.
///
/// Use `emitCheckedWithOptions` to supply custom `Validation.Options` or capture
/// a structured `Diagnostics.Diagnostic`.
///
/// ### Example
///
/// With `Declaration = @import("zast").Declaration`, an `allocator`, and
/// `var context = try AstContext.init(allocator);`:
///
/// ```zig
/// const answer: Declaration = .{ .value = .{ .integer_literal = "42" } };
/// try context.emitChecked(allocator, answer, "answer", .public);
/// ```
///
/// ### Expected result
///
/// Emits tokens and nodes for `pub const answer = 42;` and registers its root
/// declaration, leaving `context.state == .building`. See module example to render.
pub fn emitChecked(
    context: *Self,
    allocator: Allocator,
    description: anytype,
    name: []const u8,
    visibility: Declaration.Visibility,
) !void {
    try context.emitCheckedWithOptions(allocator, description, name, visibility, .{}, null);
}

/// Validate with custom `options` and emit one named root declaration,
/// optionally populating an owned `Diagnostics.Diagnostic` on failure.
///
/// ### Ownership and errors
///
/// Resets `diagnostic_out.*` to `null` when provided. Readiness checks and
/// `Validation.validate` run before any buffer mutation; failures there leave
/// `state` and buffers untouched and populate `diagnostic_out` on
/// non-allocation errors. Once `emitDecl` begins, any error transitions
/// `state` to `.failed` (and populates `diagnostic_out` for non-OOM failures).
///
/// `error.OutOfMemory` always propagates directly without populating a
/// diagnostic. When `diagnostic_out.*` is non-null after an error, release it
/// with `deinit(allocator)`.
pub fn emitCheckedWithOptions(
    context: *Self,
    allocator: Allocator,
    description: anytype,
    name: []const u8,
    visibility: Declaration.Visibility,
    options: Validation.Options,
    diagnostic_out: ?*?Diagnostics.Diagnostic,
) !void {
    if (diagnostic_out) |slot| slot.* = null;
    context.validateReady() catch |err| {
        try recordDeclDiagnostic(allocator, diagnostic_out, name, err);
        return err;
    };
    var decl_options = options;
    decl_options.declaration_name = name;
    _ = try Validation.validate(allocator, description, decl_options, diagnostic_out);
    errdefer context.state = .failed;
    context.emitDecl(allocator, description, name, visibility) catch |err| {
        if (@as(anyerror, err) != error.OutOfMemory) {
            try recordDeclDiagnostic(allocator, diagnostic_out, name, err);
        }
        return err;
    };
}

fn Unwrap(comptime ValueType: type) type {
    return switch (@typeInfo(ValueType)) {
        .pointer => |ptr| if (ptr.size == .one) ptr.child else ValueType,
        else => ValueType,
    };
}

fn deref(item: anytype) Unwrap(@TypeOf(item)) {
    return if (Unwrap(@TypeOf(item)) != @TypeOf(item)) item.* else item;
}

/// Emit one named root declaration and register it at file scope without preflight validation.
///
/// ### Accepted descriptors
///
/// Accepts `Declaration`, `Container`, or `FunctionDeclaration` (by value or
/// single-item pointer), or any custom root emitter implementing
/// `emit(allocator, *AstContext, name, visibility)`.
///
/// ### Ownership, preconditions, and errors
///
/// `name` must be a complete Zig identifier spelling; reserve `.root` before
/// calling and pass the context's buffer allocator. Descriptions remain
/// borrowed until this call returns. Runs construct-local checks before writing
/// syntax, but skips full-graph `Validation.validate` and does not poison
/// `state` on mid-emission failure; partial writes may remain. Prefer
/// `emitChecked` for fail-closed preflight validation.
pub fn emitDecl(
    context: *Self,
    allocator: Allocator,
    description: anytype,
    name: []const u8,
    visibility: Declaration.Visibility,
) !void {
    const out = context.emitter(allocator);
    return switch (Unwrap(@TypeOf(description))) {
        Declaration, FunctionDeclaration => deref(description).emitRoot(out, name, visibility),
        Container => container_blk: {
            const container = deref(description);
            try descriptor_check.container(container, descriptor_check.fast_sink);
            break :container_blk Declaration.emitRootType(out, &container, name, visibility);
        },
        else => description.emit(allocator, context, name, visibility),
    };
}

/// Emit one named declaration or function without root registration, returning its node.
///
/// ### Accepted descriptors
///
/// Accepts `Declaration` or `FunctionDeclaration` (by value or single-item
/// pointer). Use inside a container member list or statement block; the caller
/// must attach the returned node in the same context.
///
/// ### Ownership, preconditions, and errors
///
/// `name` must be a complete Zig identifier spelling; pass the context's buffer
/// allocator. Descriptions remain borrowed until this call returns. Runs
/// construct-local validation (`DeclarationError` / `FunctionError`) before
/// writing tokens; mid-emission, context, or allocation errors propagate and
/// may leave partial output.
pub fn emitMember(
    context: *Self,
    allocator: Allocator,
    description: anytype,
    name: []const u8,
    visibility: Declaration.Visibility,
) errors.EmitError!Ast.Node.Index {
    const out = context.emitter(allocator);
    return switch (Unwrap(@TypeOf(description))) {
        Declaration, FunctionDeclaration => deref(description).emitNode(out, name, visibility),
        else => @compileError(
            "emitMember expects Declaration or FunctionDeclaration, got " ++
                @typeName(@TypeOf(description)),
        ),
    };
}

/// Emit an anonymous type expression at Zig `TypeExpr` precedence, returning its node.
///
/// ### Accepted descriptors
///
/// Accepts `Expression`, `Container`, or `FunctionDeclaration` (by value or
/// single-item pointer). Enforces `.type_prefix` precedence for `Expression`
/// and omits declaration prefixes, semicolons, and root registration.
///
/// ### Ownership, preconditions, and errors
///
/// Pass the context's buffer allocator; attach the returned node in the same
/// context. Descriptions remain borrowed until this call returns. Propagates
/// `errors.EmitError` (construct-local validation, context, and allocation
/// errors); mid-emission failures may leave partial output.
pub fn emitType(
    context: *Self,
    allocator: Allocator,
    description: anytype,
) errors.EmitError!Ast.Node.Index {
    const out = context.emitter(allocator);
    return switch (Unwrap(@TypeOf(description))) {
        Expression => expr_mod.emitTypeExpression(deref(description), out),
        Container, FunctionDeclaration => deref(description).emitType(out),
        else => @compileError(
            "emitType expects Expression, Container, or FunctionDeclaration, got " ++
                @typeName(@TypeOf(description)),
        ),
    };
}

/// Emit a child AST construct without root registration, returning its node index.
///
/// ### Accepted descriptors
///
/// Accepts `Expression`, `Block`, `Block.Statement`, `Block.Assignment`,
/// `Field`, `Container.Member`, `ControlFlow.If`, `ControlFlow.IfExpression`,
/// `ControlFlow.For`, `ControlFlow.While`, or `ControlFlow.Switch` (by value
/// or single-item pointer).
///
/// ### Ownership, preconditions, and errors
///
/// Pass the context's buffer allocator; the caller must attach the returned
/// node to an enclosing construct in the same context and emit surrounding
/// syntax in source order. Descriptions remain borrowed until this call
/// returns. Propagates `errors.EmitError`; mid-emission failures may leave
/// partial output.
pub fn emitNode(
    context: *Self,
    allocator: Allocator,
    item: anytype,
) errors.EmitError!Ast.Node.Index {
    const out = context.emitter(allocator);
    return switch (Unwrap(@TypeOf(item))) {
        Expression => expr_mod.emit(deref(item), out),
        Block, Block.Statement, Block.Assignment, Field, Container.Member => deref(item).emit(out),
        Declaration.Test => deref(item).emitNode(out),
        ControlFlow.If,
        ControlFlow.IfExpression,
        ControlFlow.For,
        ControlFlow.While,
        ControlFlow.Switch,
        => ControlFlow.emit(deref(item), out),
        else => @compileError("unsupported emitNode type: " ++ @typeName(@TypeOf(item))),
    };
}

/// Emit one top-level `//!` container doc-comment block into the file source.
///
/// Validates `text` via `token_check.validateDocComment` before writing tokens,
/// returning `error.InvalidLiteral` if any byte is not `'\n'` or a valid line-text byte.
pub fn emitContainerDoc(
    context: *Self,
    allocator: Allocator,
    text: []const u8,
) (Allocator.Error || Error || errors.LiteralError)!void {
    if (!token_check.validateDocComment(text)) return error.InvalidLiteral;
    try context.emitter(allocator).docComment(.container_doc_comment, text);
}

/// Emit one top-level `test` declaration and register it at file root without preflight validation.
pub fn emitTest(
    context: *Self,
    allocator: Allocator,
    test_decl: Declaration.Test,
) errors.EmitError!void {
    return test_decl.emitRoot(context.emitter(allocator));
}

/// Validate with default `Validation.Options` and emit one top-level `test` declaration.
///
/// Readiness and preflight validation run before any buffer writes; failures there leave
/// `state` and buffers untouched. Mid-emission failures poison `state` to `.failed`.
pub fn emitCheckedTest(
    context: *Self,
    allocator: Allocator,
    test_decl: Declaration.Test,
) (Allocator.Error || errors.Error)!void {
    try context.validateReady();
    _ = try Validation.validate(allocator, test_decl, .{}, null);
    errdefer context.state = .failed;
    try context.emitTest(allocator, test_decl);
}

fn recordDeclDiagnostic(
    allocator: Allocator,
    diagnostic_out: ?*?Diagnostics.Diagnostic,
    name: []const u8,
    err: anyerror,
) Allocator.Error!void {
    const slot = diagnostic_out orelse return;
    const path = try std.fmt.allocPrint(
        allocator,
        "declaration(\"{f}\")",
        .{std.zig.fmtString(name)},
    );
    errdefer allocator.free(path);
    slot.* = try Diagnostics.Diagnostic.initOwned(
        allocator,
        Diagnostics.codeFromError(err),
        path,
        Diagnostics.errorDetail(err),
    );
}

/// Connect root declarations, append `.eof`, and transfer storage into `OwnedAst`.
///
/// ### Preconditions and errors
///
/// Call once after all emission, in `.building` state with `.root` at node zero
/// and no trailing `.eof`. Runs readiness checks and zero-allocation
/// `Validation.validateAstInvariants` before mutating buffers; failures there
/// (`MissingRootNode`, `InvalidRootNode`, `InvalidLifecycle`,
/// `InvalidAstInvariant`) leave `state` and buffers untouched. The invariant
/// check verifies root, token, node-index, `extra_data`, and sentinel-slot
/// bounds across all Zig `0.17.0` node layouts; it does not check node-graph
/// acyclicity or Zig syntax/semantics. Errors during finalization after checks
/// pass (`error.OutOfMemory`, `error.IndexOverflow`, `error.InvalidLifecycle`)
/// transition `state` to `.failed` and may leave partial writes — call `deinit`
/// instead of retrying. Does not parse or compile the generated syntax.
///
/// ### Ownership after success
///
/// - `state` transitions to `.finalized`; future mutating or finalization calls
///   return `error.InvalidLifecycle`.
/// - Free the returned value via `owned.deinit(allocator)` using the same allocator.
/// - Call `context.deinit(allocator)` on both success and failure; `context` still
///   owns `declarations` after finalization.
///
/// The module's complete example demonstrates finalization, rendering, and cleanup.
pub fn finishOwned(context: *Self, allocator: Allocator) ResultError!OwnedAst {
    try context.validateReady();
    try Validation.validateAstInvariants(context);
    errdefer context.state = .failed;

    // Root members follow any extra data already written by child constructs.
    const declarations_start = try context.addExtra(allocator, context.declarations.items);
    const declarations_end: u32 = @intCast(context.extra_data.items.len);
    context.nodes.items(.data)[0] = .{ .extra_range = .{
        .start = declarations_start,
        .end = @fromBackingInt(declarations_end),
    } };
    _ = try context.token(allocator, .eof, "");

    const source = try context.source.toOwnedSliceSentinel(allocator, 0);
    errdefer allocator.free(source);
    const extra_data = try context.extra_data.toOwnedSlice(allocator);
    context.state = .finalized;
    return .{
        .tree = .{
            .source = source,
            .tokens = context.tokens.toOwnedSlice(),
            .nodes = context.nodes.toOwnedSlice(),
            .extra_data = extra_data,
            .errors = &.{},
        },
        .source = source,
    };
}

/// Connect root declarations, append `.eof`, and transfer storage into `std.zig.Ast`.
///
/// Prefer `finishOwned`. Delegates directly to `finishOwned` and returns `.tree`.
///
/// ### Preconditions and errors
///
/// Enforces the same readiness checks, error set, and `.finalized`/`.failed` state
/// transitions as `finishOwned`. Errors after readiness checks poison `state` to
/// `.failed`; call `deinit` instead of retrying or continuing emission.
///
/// ### Ownership after success
///
/// - Save `tree.source` before calling `tree.deinit(allocator)`.
/// - Free the saved source slice separately with the same allocator.
/// - Call the context's `deinit` on both success and failure; it still owns its
///   declarations buffer after successful finalization.
/// - Do not emit into or finish the context again; the returned tree owns its
///   transferred buffers.
pub fn finish(context: *Self, allocator: Allocator) ResultError!Ast {
    return (try context.finishOwned(allocator)).tree;
}

/// Append a syntax node and return its index without registering it at root.
///
/// - `main_token` identifies its principal token, not necessarily its first one.
/// - `data` must use the layout documented for `tag` in `std.zig.Ast.Node.Tag`.
/// - Use `undefined` only where that tag ignores data, such as an identifier,
///   or for the reserved `.root` that will be filled during finalization.
///
/// This does not append tokens or register a root declaration.
///
/// ### Errors
///
/// Returns `error.InvalidLifecycle` if `state != .building`, `error.InvalidRootNode`
/// if appending `.root` when `nodes.len != 0`, `error.IndexOverflow` at
/// `max_node_count`, or `error.OutOfMemory` (leaving `nodes` unchanged on error).
///
/// ### Example
///
/// With an allocator and a context from `AstContext.init(allocator)`:
///
/// ```zig
/// const number_token = try context.token(allocator, .number_literal, "42");
/// const number_node = try context.addNode(allocator, .number_literal, number_token, undefined);
/// // The enclosing expression or declaration must attach number_node.
/// ```
///
/// ### Expected output
///
/// Appended source bytes, quoted to show the trailing space:
///
/// ```text
/// "42 "
/// ```
///
/// `number_node` has tag `.number_literal` and main token `number_token`.
/// This fragment is not yet a complete file that can be rendered.
pub fn addNode(
    context: *Self,
    allocator: Allocator,
    tag: Ast.Node.Tag,
    main_token: Ast.TokenIndex,
    data: Ast.Node.Data,
) ResultError!Ast.Node.Index {
    if (context.state != .building) return error.InvalidLifecycle;
    if (tag == .root and context.nodes.len != 0) return error.InvalidRootNode;
    const node_end = try checkedEnd(context.nodes.len, 1, max_node_count);
    try context.nodes.append(allocator, .{ .tag = tag, .main_token = main_token, .data = data });
    return @fromBackingInt(node_end - 1);
}

/// Append a token and its spelling, returning its index in `tokens`.
///
/// - For fixed syntax, pass `null`: `.keyword_const` supplies `const` and
///   `.comma` supplies `,`.
/// - Identifiers and literals need their complete Zig spelling, including
///   quotes and escapes for string and character literals.
/// - Pass `.eof, ""` when finalizing. Every other token adds one separating space.
///
/// Spelling bytes are copied; this does not validate them or create any nodes.
///
/// ### Errors
///
/// Returns `error.InvalidLifecycle` if `state != .building` or if a `.eof` token
/// was already appended, `error.MissingTokenSpelling` when `spelling == null` for a
/// tag whose `lexeme()` is `null`, `error.IndexOverflow` if token/source bounds would
/// exceed `max_token_count` or `max_source_bytes`, or `error.OutOfMemory`. Reserves
/// `source` capacity before appending to `tokens` so errors never partially mutate
/// either buffer.
///
/// ### Example
///
/// With an allocator and a context from `AstContext.init(allocator)`:
///
/// ```zig
/// const const_token = try context.token(allocator, .keyword_const, null);
/// const name_token = try context.token(allocator, .identifier, "answer");
/// // Tokens are syntax only; create the declaration's node separately.
/// ```
///
/// ### Expected output
///
/// Appended source bytes, quoted to show the trailing space:
///
/// ```text
/// "const answer "
/// ```
///
/// No nodes are created; the declaration is still incomplete.
pub fn token(
    context: *Self,
    allocator: Allocator,
    tag: Token.Tag,
    spelling: ?[]const u8,
) ResultError!Ast.TokenIndex {
    try context.ensureTokenWritable();
    const lexeme = spelling orelse tag.lexeme() orelse return error.MissingTokenSpelling;
    const token_end = try checkedEnd(context.tokens.len, 1, max_token_count);
    _ = try checkedSourceEnd(context.source.items.len, lexeme.len, tag);

    const separator: usize = @intFromBool(tag != .eof);
    // Reserve source capacity before tokens.append so partial mutation never occurs on OOM.
    try context.source.ensureUnusedCapacity(allocator, lexeme.len + separator);
    const start: Ast.ByteOffset = @intCast(context.source.items.len);
    try context.tokens.append(allocator, .{ .tag = tag, .start = start });
    context.source.appendSliceAssumeCapacity(lexeme);
    if (tag != .eof) context.source.appendAssumeCapacity(' ');
    return token_end - 1;
}

/// Append an identifier token and expression node, returning the node index.
///
/// `spelling` must be a complete Zig identifier such as `u32`, `Status`, or
/// `@"error"`; the method copies it without checking or escaping it.
/// Use `Expression.field_access` for a qualified name such as `schema.Tag`.
/// The returned node must be attached by the enclosing construct.
///
/// ### Errors
///
/// Delegates to `token` then `addNode`, propagating `error.InvalidLifecycle`,
/// `error.IndexOverflow`, or `error.OutOfMemory`. An `addNode` error leaves the
/// appended identifier token in `tokens` and `source`.
pub fn identifierExpression(
    context: *Self,
    allocator: Allocator,
    spelling: []const u8,
) ResultError!Ast.Node.Index {
    const identifier_token = try context.token(allocator, .identifier, spelling);
    return context.addNode(allocator, .identifier, identifier_token, undefined);
}

/// Transient stack-local cursor bundling an `Allocator` with a `*AstContext`.
///
/// Never stored on `AstContext` or descriptors; construct via `AstContext.emitter`
/// inside an emit function to keep explicit-allocator ownership without repeating
/// `(allocator, context)` across every token, node, and `extra_data` write.
pub const Emitter = struct {
    /// Allocator forwarded to every mutating `AstContext` call.
    allocator: Allocator,
    /// Target `AstContext` receiving tokens, nodes, and `extra_data`.
    context: *Self,

    /// Node-data slot order used by `addNodeWithExtra`.
    pub const ExtraOrder = enum { node_and_extra, extra_and_node };

    /// Append a token via `AstContext.token`.
    pub fn token(self: Emitter, tag: Token.Tag, spelling: ?[]const u8) ResultError!Ast.TokenIndex {
        return self.context.token(self.allocator, tag, spelling);
    }

    /// Append a fixed-lexeme syntax token and discard its index.
    pub fn syntax(self: Emitter, tag: Token.Tag) ResultError!void {
        _ = try self.token(tag, null);
    }

    /// Append a slice of fixed-lexeme syntax tokens in order.
    pub fn syntaxList(self: Emitter, tags: []const Token.Tag) ResultError!void {
        for (tags) |tag| try self.syntax(tag);
    }

    /// Append a syntax node via `AstContext.addNode`.
    pub fn addNode(
        self: Emitter,
        tag: Ast.Node.Tag,
        main: Ast.TokenIndex,
        data: Ast.Node.Data,
    ) ResultError!Ast.Node.Index {
        return self.context.addNode(self.allocator, tag, main, data);
    }

    /// Append encoded `extra_data` words via `AstContext.addExtra`.
    pub fn addExtra(self: Emitter, words: []const u32) ResultError!Ast.ExtraIndex {
        return self.context.addExtra(self.allocator, words);
    }

    /// Register a root declaration node index via `AstContext.addDeclaration`.
    pub fn addDeclaration(self: Emitter, node: Ast.Node.Index) ResultError!void {
        return self.context.addDeclaration(self.allocator, node);
    }

    /// Append a typed `std.zig.Ast.Node.*` record via `AstContext.addExtraStruct`.
    pub fn addExtraStruct(self: Emitter, record: anytype) ResultError!Ast.ExtraIndex {
        return self.context.addExtraStruct(self.allocator, record);
    }

    /// Append `record` to `extra_data`, then attach it alongside `node` in `order`.
    pub fn addNodeWithExtra(
        self: Emitter,
        tag: Ast.Node.Tag,
        main: Ast.TokenIndex,
        node: Ast.Node.Index,
        record: anytype,
        comptime order: ExtraOrder,
    ) ResultError!Ast.Node.Index {
        const extra = try self.addExtraStruct(record);
        return self.addNode(tag, main, switch (order) {
            .node_and_extra => .{ .node_and_extra = .{ node, extra } },
            .extra_and_node => .{ .extra_and_node = .{ extra, node } },
        });
    }

    /// Emit `label:` when `label` is non-null, returning the label's token index.
    pub fn optLabel(self: Emitter, label: ?[]const u8) ResultError!?Ast.TokenIndex {
        const name = label orelse return null;
        const label_token = try self.token(.identifier, name);
        try self.syntax(.colon);
        return label_token;
    }

    /// Emit a pipe-delimited capture list `|a, *b|`.
    ///
    /// Elements may be plain `[]const u8` capture names or structs with `.name`
    /// and `.by_pointer` fields.
    pub fn captures(self: Emitter, items: anytype) ResultError!void {
        try self.syntax(.pipe);
        for (items, 0..) |item, index| {
            if (index != 0) try self.syntax(.comma);
            if (@TypeOf(item) != []const u8 and item.by_pointer) try self.syntax(.asterisk);
            _ = try self.token(.identifier, if (@TypeOf(item) == []const u8) item else item.name);
        }
        try self.syntax(.pipe);
    }

    /// Emit a single optional capture (`|name|` or `|*name|`) when non-null.
    pub fn optCapture(self: Emitter, maybe_item: anytype) ResultError!void {
        if (maybe_item) |item| try self.captures(&[_]@TypeOf(item){item});
    }

    /// Append a line-terminated token (`prefix` + `body` + `'\n'`, no trailing space).
    ///
    /// Used for `///`, `//!`, and `\\` multiline string literal line tokens.
    pub fn lineToken(
        self: Emitter,
        tag: Token.Tag,
        prefix: []const u8,
        body: []const u8,
    ) ResultError!Ast.TokenIndex {
        try self.context.ensureTokenWritable();
        const token_end = try checkedEnd(self.context.tokens.len, 1, max_token_count);
        const src_len = self.context.source.items.len;
        const lead_nl: usize = @intFromBool(
            src_len != 0 and self.context.source.items[src_len - 1] != '\n',
        );
        const total_len = lead_nl + prefix.len + body.len;
        _ = try checkedSourceEnd(src_len, total_len, tag);
        try self.context.source.ensureUnusedCapacity(self.allocator, total_len + 1);
        const start: Ast.ByteOffset = @intCast(src_len + lead_nl);
        try self.context.tokens.append(self.allocator, .{ .tag = tag, .start = start });
        if (lead_nl != 0) self.context.source.appendAssumeCapacity('\n');
        self.context.source.appendSliceAssumeCapacity(prefix);
        self.context.source.appendSliceAssumeCapacity(body);
        self.context.source.appendAssumeCapacity('\n');
        return token_end - 1;
    }

    /// Emit `///` (`.doc_comment`) or `//!` (`.container_doc_comment`) when `text` is non-null.
    pub fn docComment(
        self: Emitter,
        comptime tag: Token.Tag,
        text: ?[]const u8,
    ) ResultError!void {
        const content = text orelse return;
        const base = if (tag == .container_doc_comment) "//!" else "///";
        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |line| {
            _ = try self.lineToken(tag, if (line.len == 0) base else base ++ " ", line);
        }
    }
};

/// Create a stack-local `Emitter` cursor bound to this context and `allocator`.
pub fn emitter(context: *Self, allocator: Allocator) Emitter {
    return .{ .allocator = allocator, .context = context };
}

/// Append a typed `std.zig.Ast.Node.*` extra-data struct in declaration field order.
///
/// Encodes each `Ast.Node.Index`, `Ast.Node.OptionalIndex`, `Ast.OptionalTokenIndex`,
/// `Ast.ExtraIndex`, or `Ast.TokenIndex` field into `extra_data` after checking
/// lifecycle state and `max_extra_words` capacity, mirroring `std.zig.Parse.addExtra`.
///
/// ### Errors
///
/// Returns `error.InvalidLifecycle` if `state != .building`, `error.IndexOverflow`
/// if `extra_data` would exceed `max_extra_words`, or `error.OutOfMemory`.
pub fn addExtraStruct(
    context: *Self,
    allocator: Allocator,
    record: anytype,
) ResultError!Ast.ExtraIndex {
    if (context.state != .building) return error.InvalidLifecycle;
    const info = @typeInfo(@TypeOf(record)).@"struct";
    _ = try checkedEnd(context.extra_data.items.len, info.field_names.len, max_extra_words);
    try context.extra_data.ensureUnusedCapacity(allocator, info.field_names.len);
    const start: Ast.ExtraIndex = @fromBackingInt(@intCast(context.extra_data.items.len));
    inline for (info.field_names, info.field_types) |field_name, FieldType| {
        const value = @field(record, field_name);
        context.extra_data.appendAssumeCapacity(switch (FieldType) {
            Ast.Node.Index,
            Ast.Node.OptionalIndex,
            Ast.OptionalTokenIndex,
            Ast.ExtraIndex,
            => @backingInt(value),
            Ast.TokenIndex => value,
            else => @compileError("unsupported AST extra_data field type"),
        });
    }
    return start;
}

/// Append encoded `extra_data` words in order and return their starting index.
///
/// Copies `words`; the node tag still determines the record layout. `words` must
/// not alias `extra_data`, which may reallocate during the copy. No padding or
/// type conversion is added.
///
/// For an empty buffer, `addExtra(allocator, &.{ 10, 20 })` returns index zero
/// and stores the two words in that order. A node must attach the resulting
/// range or record; appending words alone creates no syntax nodes.
///
/// ### Errors
///
/// Returns `error.InvalidLifecycle` if `state != .building`, `error.IndexOverflow`
/// if `extra_data` would exceed `max_extra_words`, or `error.OutOfMemory`.
pub fn addExtra(
    context: *Self,
    allocator: Allocator,
    words: []const u32,
) ResultError!Ast.ExtraIndex {
    if (context.state != .building) return error.InvalidLifecycle;
    _ = try checkedEnd(context.extra_data.items.len, words.len, max_extra_words);
    const extra_start: u32 = @intCast(context.extra_data.items.len);
    try context.extra_data.appendSlice(allocator, words);
    return @fromBackingInt(extra_start);
}

/// Register a top-level declaration node index in root declaration order.
///
/// `finishOwned` and `finish` copy `declarations` into `extra_data` and assign
/// that range to root node zero. Does not verify that `declaration_node` exists
/// in `nodes` or names a valid root member.
///
/// ### Errors
///
/// Returns `error.InvalidLifecycle` if `state != .building`, `error.InvalidRootNode`
/// if `declaration_node == .root`, `error.IndexOverflow` if `declarations` would
/// exceed `max_extra_words`, or `error.OutOfMemory`.
pub fn addDeclaration(
    context: *Self,
    allocator: Allocator,
    declaration_node: Ast.Node.Index,
) ResultError!void {
    if (context.state != .building) return error.InvalidLifecycle;
    if (declaration_node == .root) return error.InvalidRootNode;
    _ = try checkedEnd(context.declarations.items.len, 1, max_extra_words);
    try context.declarations.append(allocator, @backingInt(declaration_node));
}
