//! Unmanaged storage used to construct one Zig file's tokens and AST nodes.
//!
//! ## Lifecycle
//!
//! Prefer `AstContext.init(allocator)` (reserving `.root` at index zero),
//! `emitChecked` or `emitRoot` (running preflight descriptor validation before
//! emitting and poisoning `state` to `.failed` on mid-emission error), and
//! `finishOwned` (verifying AST buffer invariants and returning single-owner
//! `OwnedAst`). The legacy `.{}` path with manual `.root` reservation via
//! `context.emitter(allocator).addNode(.root, 0, undefined)` and `finish`
//! remains supported under the same checks.
//!
//! Tokens describe source spelling; nodes describe how the constructs connect.
//! Both must agree for rendering to work. `source.items` contains unformatted
//! token text, not the pretty-printed result. Call `finishOwned` (or `finish`)
//! after emission, then render the returned tree with `renderAlloc`.
//!
//! ## Emission facade and low-level cursor
//!
//! - `emitRoot` emits file-scope declarations (`.decl`), `test` blocks
//!   (`.@"test"`), and `//!` container doc comments (`.doc`), with optional
//!   preflight validation and structured `Validation.Diagnostic` capture via
//!   `EmitOptions`. Pass `.{ .validation = null }` to opt out of preflight.
//! - `emitChecked` is a concise shorthand for checked `.decl` emission with
//!   default `Validation.Options`.
//! - `emitChild` emits child nodes without root registration: container/local
//!   members (`.member`), anonymous type expressions (`.type_expr`), and
//!   expressions, blocks, statements, fields, tests, or control flow (`.node`).
//! - `emitComment` appends checked `//` line comments without mutating
//!   `source` directly, validating line bytes and lifecycle bounds first.
//! - `finishRenderAlloc` finalizes, validates AST invariants, renders formatted
//!   Zig source, and releases the intermediate `OwnedAst` in one call.
//! - `emitter(allocator)` returns a stack-local `Emitter` cursor exposing all
//!   low-level buffer operations (`addNode`, `token`, `syntax`, `syntaxList`,
//!   `addExtra`, `addExtraStruct`, `addDeclaration`, `optLabel`, `captures`,
//!   `optCapture`, `lineToken`, `docComment`, `comment`, and `lastTokenTag`).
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
//! and `u32`/sentinel limits. `Emitter.token` requires an explicit spelling
//! for tags without a built-in lexeme. The caller is responsible for supplying
//! a valid Zig spelling for the tag. Checked paths do not parse or compile the
//! generated syntax.
//!
//! Readiness, preflight validation (checked `emitRoot`/`emitChecked`),
//! and structural AST invariant checks (`finishOwned`/`finish`) run before any
//! buffer mutation and leave `state` and buffers unchanged on failure. Once
//! checked emission or finalization begins mutating buffers, errors set `state`
//! to `.failed` without rolling back partial writes. Clean up a failed context
//! via `deinit` rather than retrying or rendering. Direct writes to public
//! buffer fields can bypass checked guarantees until checked at finalization.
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
const token_check = @import("token_check.zig");
const Block = @import("Block.zig");
const Container = @import("Container.zig");
const ControlFlow = @import("ControlFlow.zig");
const Declaration = @import("Declaration.zig");
const expr_mod = @import("Expression.zig");
const Field = @import("Field.zig");
const FunctionDeclaration = @import("FunctionDeclaration.zig");
const Validation = @import("Validation.zig");
const Ast = std.zig.Ast;
const Expression = expr_mod.Expression;
const Token = std.zig.Token;
const Allocator = std.mem.Allocator;
const IndexError = errors.IndexError;
const ResultError = Allocator.Error || Error;
// The file itself is the `AstContext` struct; no allocator is stored in it.
const Self = @This();

/// Lifecycle state enforcing fail-closed checked emission and single finalization:
/// - `.building`: default `.{}` or `init`-created context accepting emissions and finalization.
/// - `.failed`: poisoned after a mid-emission error in checked `emitRoot`, `emitChecked`,
///   `finishOwned`, or `finish`; all mutating or finalizing calls return `error.InvalidLifecycle`
///   and only `deinit` is valid.
/// - `.finalized`: buffers transferred to an `Ast` or `OwnedAst`; only `deinit` is valid.
pub const LifecycleState = enum { building, failed, finalized };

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

    /// Stream formatted Zig source for this syntax tree into `writer` without buffering
    /// the complete output first.
    ///
    /// Formats syntax only without compiling or type-checking. `allocator` is used only
    /// for temporary renderer scratch and released before returning. Propagates
    /// `std.zig.Ast.Render.Error` (`Allocator.Error` or `std.Io.Writer.Error`); flush
    /// `writer` when buffered.
    pub fn render(
        self: *const OwnedAst,
        allocator: Allocator,
        writer: *std.Io.Writer,
    ) Ast.Render.Error!void {
        return self.tree.render(allocator, writer, .{});
    }
};

/// File-scope root item kind accepted by `emitRoot`:
/// - `.decl`: named root declaration (`Declaration`, `Container`, `FunctionDeclaration`, or custom).
/// - `.@"test"`: top-level `test` declaration (`Declaration.Test`).
/// - `.doc`: top-level `//!` container doc comment (`[]const u8`).
pub const RootKind = enum { decl, @"test", doc };

/// Non-root child construct kind accepted by `emitChild`:
/// - `.node`: `Expression`, `Block`, `Block.Statement`, `Block.Assignment`, `Field`,
///   `Container.Member`, `Declaration.Local`, `Declaration.Test`, or `ControlFlow.*`.
/// - `.type_expr`: anonymous type expression at Zig `TypeExpr` precedence (`Expression`,
///   `Container`, or `FunctionDeclaration`).
/// - `.member`: named `Declaration` or `FunctionDeclaration` member without root registration.
pub const ChildKind = enum { node, type_expr, member };

/// Preflight validation and diagnostic capture options for `emitRoot`.
pub const EmitOptions = struct {
    /// Preflight `Validation.Options`; defaults to `.{}` (checked fail-closed emission).
    /// Set to `null` to skip readiness/preflight checks and fail-closed poisoning.
    validation: ?Validation.Options = .{},
    /// Optional output slot receiving an owned `Validation.Diagnostic` on non-OOM
    /// failures during checked `emitRoot`; reset to `null` on entry when non-null.
    diagnostic: ?*?Validation.Diagnostic = null,
};

// Return the largest element count `<= @backingInt(sentinel)` whose `List.growCapacity`
// byte size cannot overflow `usize` inside `std.MultiArrayList.capacityInBytes`.
fn maxMultiArrayCount(comptime List: type, comptime sentinel: anytype) u32 {
    return comptime limit_blk: {
        const max_capacity = std.math.maxInt(usize) / List.capacityInBytes(1);
        var low: usize = 0;
        var high: usize = @min(@as(usize, @backingInt(sentinel)), max_capacity);
        while (low < high) {
            const mid = low + (high - low + 1) / 2;
            if (List.growCapacity(mid) <= max_capacity) low = mid else high = mid - 1;
        }
        break :limit_blk @intCast(low);
    };
}

/// Maximum `nodes.len` leaving `Ast.Node.OptionalIndex.none` unaliased and
/// `Ast.NodeList` growth byte sizes within `usize` (equals `0xffffffff` on 64-bit).
pub const max_node_count: u32 = maxMultiArrayCount(Ast.NodeList, Ast.Node.OptionalIndex.none);
/// Maximum `tokens.len` leaving `Ast.OptionalTokenIndex.none` unaliased and
/// `Ast.TokenList` growth byte sizes within `usize` (equals `0xffffffff` on 64-bit).
pub const max_token_count: u32 = maxMultiArrayCount(Ast.TokenList, Ast.OptionalTokenIndex.none);
/// Maximum `source` byte length, including any separating space and trailing NUL.
pub const max_source_bytes: u32 = std.math.maxInt(Ast.ByteOffset);
/// Maximum `extra_data` and `declarations` count fitting `u32` indexes and ranges.
pub const max_extra_words: u32 = std.math.maxInt(u32);

/// Owned, growable token text. `Emitter.token` separates non-`.eof` spellings with spaces.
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
pub fn checkedEnd(current_len: usize, added_len: usize, max_end: u32) IndexError!u32 {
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
pub fn checkedSourceEnd(current_len: usize, lexeme_len: usize, tag: Token.Tag) IndexError!u32 {
    const after_lexeme = try checkedEnd(current_len, lexeme_len, max_source_bytes);
    return checkedEnd(after_lexeme, @as(usize, @intFromBool(tag != .eof)) + 1, max_source_bytes);
}

fn ensureTokenWritable(self: *const Self) Error!void {
    const tags = self.tokens.items(.tag);
    if (self.state != .building or (tags.len != 0 and tags[tags.len - 1] == .eof))
        return error.InvalidLifecycle;
}

/// Verify that this context is in `.building` state, not `.eof`-terminated, and starts
/// with a `.root` node, without mutating any buffers.
///
/// ### Errors
///
/// Returns `error.InvalidLifecycle`, `error.MissingRootNode`, or `error.InvalidRootNode`.
pub fn validateReady(self: *const Self) Error!void {
    try self.ensureTokenWritable();
    if (self.nodes.len == 0) return error.MissingRootNode;
    if (self.nodes.items(.tag)[0] != .root) return error.InvalidRootNode;
}

fn Unwrap(comptime ValueType: type) type {
    const info = @typeInfo(ValueType);
    return if (info == .pointer and info.pointer.size == .one) info.pointer.child else ValueType;
}

fn toConstPtr(ptr: anytype) *const Unwrap(@TypeOf(ptr.*)) {
    return if (Unwrap(@TypeOf(ptr.*)) != @TypeOf(ptr.*)) ptr.* else ptr;
}

/// Emit one file-scope item (`RootKind`: `.decl`, `.@"test"`, or `.doc`), with optional
/// preflight `Validation` and structured `Validation.Diagnostic` capture.
///
/// ### Accepted `item` shapes
///
/// - `.decl`: struct `{ .descriptor, .name, .visibility }` where `.descriptor` is a
///   `Declaration`, `Container`, `FunctionDeclaration` (by value or single-item pointer),
///   or a custom root emitter implementing `emit(allocator, *AstContext, name, visibility)`.
/// - `.@"test"`: `Declaration.Test` or `*const Declaration.Test`.
/// - `.doc`: `[]const u8` (or string literal) containing `//!` container doc-comment text
///   without leading `//!` prefixes. Under checked emission, `.doc` must precede all
///   declarations and non-`.container_doc_comment` tokens (`error.InvalidLifecycle`
///   otherwise, since `Ast.Render` drops late container doc comments).
///
/// ### Ownership, preconditions, and errors
///
/// Resets `options.diagnostic.*` to `null` when provided. When `options.validation` is
/// non-null (the default `.{}`), readiness checks and preflight validation run before any
/// buffer mutation, leaving `state` (`.building`) and all buffers untouched on failure
/// while populating `options.diagnostic` for non-OOM errors. Once checked emission begins
/// mutating buffers, any error transitions `state` to `.failed` without rolling back
/// partial writes; call `deinit(allocator)` rather than retrying or finalizing.
///
/// When `options.validation == null`, runs construct-local checks only (and line-text
/// validation for `.doc`), skips full-graph preflight validation, and does not poison
/// `state` on mid-emission failure.
///
/// `error.OutOfMemory` always propagates directly without populating a diagnostic. When
/// `options.diagnostic.*` is non-null after an error, release it with `deinit(allocator)`.
///
/// ### Example
///
/// With `var context = try AstContext.init(allocator);`:
///
/// ```zig
/// try context.emitRoot(allocator, .doc, "Generated module.", .{});
/// try context.emitRoot(allocator, .@"test", Declaration.Test{}, .{});
/// ```
///
/// ### Expected result
///
/// Emits a `//! Generated module.` header and `test {}` registered at file root.
pub fn emitRoot(
    context: *Self,
    allocator: Allocator,
    comptime kind: RootKind,
    item: anytype,
    options: EmitOptions,
) !void {
    if (options.diagnostic) |slot| slot.* = null;
    const decl_name: ?[]const u8 = if (kind == .decl) item.name else null;
    if (options.validation) |base_opts| {
        context.validateReady() catch |err| {
            try recordDiagnostic(allocator, options.diagnostic, "<root>", decl_name, err);
            return err;
        };
        if (kind == .doc) {
            const doc_bytes: []const u8 = item;
            const has_non_doc = std.mem.indexOfNone(
                Token.Tag,
                context.tokens.items(.tag),
                &.{.container_doc_comment},
            ) != null;
            const doc_err: ?errors.Error = if (context.declarations.items.len != 0 or has_non_doc)
                error.InvalidLifecycle
            else if (doc_bytes.len > base_opts.max_emitted_bytes)
                error.ByteBudgetExceeded
            else if (base_opts.validate_token_spellings and base_opts.strict_unicode and
                !token_check.isSafeUnicode(doc_bytes))
                error.InvalidLiteral
            else
                null;
            if (doc_err) |err| {
                try recordDiagnostic(allocator, options.diagnostic, "doc_comment", null, err);
                return err;
            }
        } else {
            var opts = base_opts;
            opts.declaration_name = decl_name;
            const raw = if (kind == .decl) item.descriptor else item;
            const target: Validation.Target = switch (Unwrap(@TypeOf(raw))) {
                Declaration => .{ .declaration = toConstPtr(&raw) },
                Declaration.Test => .{ .@"test" = toConstPtr(&raw) },
                Container => .{ .container = toConstPtr(&raw) },
                FunctionDeclaration => .{ .function = toConstPtr(&raw) },
                else => .opaque_custom,
            };
            _ = try Validation.validate(allocator, target, opts, options.diagnostic);
        }
    }
    if (kind == .doc) descriptor_check.docComment(@as([]const u8, item)) catch |err| {
        if (options.validation != null)
            try recordDiagnostic(allocator, options.diagnostic, "doc_comment", null, err);
        return err;
    };
    errdefer if (options.validation != null) {
        context.state = .failed;
    };
    context.emitRootBody(allocator, kind, item) catch |err| {
        if (options.validation != null)
            try recordDiagnostic(allocator, options.diagnostic, "<root>", decl_name, err);
        return err;
    };
}

fn emitRootBody(context: *Self, alloc: Allocator, comptime kind: RootKind, item: anytype) !void {
    const out = context.emitter(alloc);
    switch (kind) {
        .doc => try out.docComment(.container_doc_comment, item),
        .@"test" => try out.addDeclaration(try toConstPtr(&item).emit(out)),
        .decl => {
            const desc = item.descriptor;
            const node = switch (Unwrap(@TypeOf(desc))) {
                Declaration, FunctionDeclaration => try context.emitChild(alloc, .member, item),
                Container => container_blk: {
                    const container = toConstPtr(&desc);
                    try descriptor_check.container(container.*, false, null);
                    const decl: Declaration = .{ .value = .{ .container = container } };
                    const target: Declaration.Target = .{
                        .name = item.name,
                        .visibility = item.visibility,
                    };
                    break :container_blk try decl.emit(out, target);
                },
                else => return desc.emit(alloc, context, item.name, item.visibility),
            };
            try out.addDeclaration(node);
        },
    }
}

/// Validate and emit one named root declaration with default `Validation.Options`.
///
/// Shorthand for `emitRoot(allocator, .decl, .{ .descriptor = description, .name = name,
/// .visibility = visibility }, .{})`. Use `emitRoot` directly to supply custom
/// `Validation.Options`, disable preflight (`validation = null`), or capture a
/// structured `Validation.Diagnostic`.
///
/// ### Preconditions and errors
///
/// `description` must be a `Declaration`, `Container`, or `FunctionDeclaration`
/// (by value or single-item pointer), or a custom root emitter implementing
/// `emit(allocator, *AstContext, name, visibility)`.
/// Readiness checks and `Validation.validate` run before any buffer writes; errors
/// from readiness or preflight leave `state` (`.building`) and all context buffers
/// untouched. Any error during emission transitions `state` to `.failed` without
/// rolling back partial writes; call `deinit(allocator)` rather than retrying.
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
    const item = .{ .descriptor = description, .name = name, .visibility = visibility };
    return context.emitRoot(allocator, .decl, item, .{});
}

/// Emit one non-root child AST construct (`ChildKind`: `.node`, `.type_expr`, or `.member`)
/// without root registration, returning its node index.
///
/// ### Accepted `item` shapes
///
/// - `.member`: struct `{ .descriptor, .name, .visibility }` where `.descriptor` is a
///   `Declaration` or `FunctionDeclaration` (by value or single-item pointer).
/// - `.type_expr`: `Expression`, `Container`, or `FunctionDeclaration` (value or pointer),
///   emitted at Zig `TypeExpr` (`.type_prefix`) precedence without declaration prefixes.
/// - `.node`: `Expression`, `Block`, `Block.Statement`, `Block.Assignment`, `Field`,
///   `Container.Member`, `Declaration.Local`, `Declaration.Test`, or `ControlFlow.{If,
///   IfExpression, For, While, Switch}` (value or pointer). `Block.Statement` emits in
///   `.block_statement` mode.
///
/// ### Ownership, preconditions, and errors
///
/// Pass the context's buffer allocator; the caller must attach the returned node to an
/// enclosing construct in the same context and emit surrounding syntax in source order.
/// Descriptions remain borrowed until this call returns. Runs construct-local validation
/// and propagates `errors.EmitError`; mid-emission failures may leave partial output.
///
/// ### Example
///
/// With `var context = try AstContext.init(allocator);`:
///
/// ```zig
/// const expr_node = try context.emitChild(allocator, .node, Expression{ .identifier = "x" });
/// const type_node = try context.emitChild(allocator, .type_expr, Expression{ .identifier = "u32" });
/// ```
///
/// ### Expected result
///
/// Returns child `Ast.Node.Index` values without registering root declarations.
pub fn emitChild(
    context: *Self,
    allocator: Allocator,
    comptime kind: ChildKind,
    item: anytype,
) errors.EmitError!Ast.Node.Index {
    const out = context.emitter(allocator);
    const ItemType = @TypeOf(item);
    if (kind == .member) {
        if (@typeInfo(ItemType) != .@"struct" or !@hasField(ItemType, "descriptor") or
            !@hasField(ItemType, "name") or !@hasField(ItemType, "visibility"))
            @compileError("emitChild(.member) expects .{ .descriptor, .name, .visibility }");
        const target: Declaration.Target = .{ .name = item.name, .visibility = item.visibility };
        const desc = item.descriptor;
        return switch (Unwrap(@TypeOf(desc))) {
            Declaration, FunctionDeclaration => toConstPtr(&desc).emit(out, target),
            else => @compileError("unsupported emitChild(.member): " ++ @typeName(ItemType)),
        };
    }
    const ptr = toConstPtr(&item);
    return switch (kind) {
        .member => unreachable,
        .type_expr => switch (Unwrap(ItemType)) {
            Expression => expr_mod.emitTypeExpression(ptr.*, out),
            Container, FunctionDeclaration => ptr.emitType(out),
            else => @compileError("unsupported emitChild(.type_expr): " ++ @typeName(ItemType)),
        },
        .node => switch (Unwrap(ItemType)) {
            Expression => expr_mod.emit(ptr.*, out),
            Block, Block.Assignment, Field, Container.Member => ptr.emit(out),
            Declaration.Local, Declaration.Test => ptr.emit(out),
            Block.Statement => ptr.emit(out, .block_statement),
            ControlFlow.If, ControlFlow.For, ControlFlow.While => ControlFlow.emit(ptr.*, out),
            ControlFlow.IfExpression, ControlFlow.Switch => ControlFlow.emit(ptr.*, out),
            else => @compileError("unsupported emitChild(.node): " ++ @typeName(ItemType)),
        },
    };
}

fn recordDiagnostic(
    allocator: Allocator,
    out_slot: ?*?Validation.Diagnostic,
    path: []const u8,
    decl_name: ?[]const u8,
    err: anyerror,
) Allocator.Error!void {
    @branchHint(.cold);
    if (err == error.OutOfMemory) return;
    const slot = out_slot orelse return;
    const seg: descriptor_check.Segment = .{ .named = .{ "declaration", decl_name orelse "" } };
    const owned_path = if (decl_name != null)
        try std.fmt.allocPrint(allocator, "{f}", .{seg})
    else
        try allocator.dupe(u8, path);
    errdefer allocator.free(owned_path);
    const code = Validation.Diagnostics.codeFromError(err);
    const detail = Validation.Diagnostics.errorDetail(err);
    slot.* = try Validation.Diagnostic.initOwned(allocator, code, owned_path, detail);
}

/// Append one or more checked `//` line comments to `source` without creating tokens.
///
/// Splits `text` on `'\n'`, emitting `// <line>\n` for non-empty lines and `//\n` for
/// empty lines. Inserts a separating `'\n'` first when `source` is non-empty and does not
/// already end with `'\n'`. Because non-empty lines always include a space after `//`,
/// lines starting with `/` or `!` stay ordinary comments rather than doc comments.
///
/// ### Preconditions and errors
///
/// Validates lifecycle state (`ensureTokenWritable`), Zig line-text byte rules
/// (`descriptor_check.docComment`), and `max_source_bytes` capacity before mutating
/// `source`. Returns `error.InvalidLifecycle`, `error.InvalidLiteral`,
/// `error.IndexOverflow`, or `error.OutOfMemory`, leaving `source` untouched on error.
///
/// ### Example
///
/// With `var context = try AstContext.init(allocator);`:
///
/// ```zig
/// try context.emitComment(allocator, "Generated file. Do not edit.");
/// ```
///
/// ### Expected result
///
/// Appends `// Generated file. Do not edit.\n` to `context.source`.
pub fn emitComment(
    context: *Self,
    allocator: Allocator,
    text: []const u8,
) (ResultError || errors.LiteralError)!void {
    try context.ensureTokenWritable();
    try descriptor_check.docComment(text);
    return context.appendCommentRaw(allocator, text);
}

fn appendCommentRaw(context: *Self, allocator: Allocator, text: []const u8) ResultError!void {
    try context.ensureTokenWritable();
    const src = &context.source;
    const src_len = src.items.len;
    const need_nl = src_len != 0 and src.items[src_len - 1] != '\n';
    var end = try checkedEnd(src_len, @intFromBool(need_nl), max_source_bytes);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        end = try checkedEnd(end, if (line.len == 0) 3 else 4, max_source_bytes);
        end = try checkedEnd(end, line.len, max_source_bytes);
    }
    _ = try checkedEnd(end, 1, max_source_bytes);
    try src.ensureUnusedCapacity(allocator, @as(usize, end) - src_len);
    if (need_nl) src.appendAssumeCapacity('\n');
    lines.reset();
    while (lines.next()) |line| {
        src.appendSliceAssumeCapacity(if (line.len == 0) "//" else "// ");
        src.appendSliceAssumeCapacity(line);
        src.appendAssumeCapacity('\n');
    }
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
/// check verifies root, token, node-index, `extra_data`, sentinel-slot,
/// reachable acyclicity, main-token/neighbor, member-category, and child
/// `firstToken` bounds across all Zig `0.17.0` node layouts; it does not re-lex
/// `source` text or check full Zig syntax/semantics. Errors during finalization after checks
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

    const out = context.emitter(allocator);
    // Root members follow any extra data already written by child constructs.
    const start = try out.addExtra(context.declarations.items);
    const end: Ast.ExtraIndex = @fromBackingInt(@intCast(context.extra_data.items.len));
    context.nodes.items(.data)[0] = .{ .extra_range = .{ .start = start, .end = end } };
    _ = try out.token(.eof, "");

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

/// Finalize this context via `finishOwned`, format to newly allocated Zig source,
/// and release the intermediate `OwnedAst`.
///
/// Enforces the same readiness checks, AST invariant checks, error set, and
/// `.finalized`/`.failed` state transitions as `finishOwned`. The caller owns
/// the returned slice (free with `allocator`) and must still call
/// `context.deinit(allocator)` on both success and failure.
///
/// ### Example
///
/// With `Declaration = @import("zast").Declaration` and `var context = try AstContext.init(allocator);`:
///
/// ```zig
/// try context.emitChecked(allocator, Declaration{ .value = .{ .integer_literal = "42" } }, "answer", .public);
/// const rendered = try context.finishRenderAlloc(allocator);
/// defer allocator.free(rendered);
/// ```
///
/// ### Expected result
///
/// `rendered` equals `"pub const answer = 42;\n"`.
pub fn finishRenderAlloc(context: *Self, allocator: Allocator) ResultError![]u8 {
    var owned = try context.finishOwned(allocator);
    defer owned.deinit(allocator);
    return owned.renderAlloc(allocator);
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

/// Create a stack-local `Emitter` cursor bound to this context and `allocator`.
pub fn emitter(context: *Self, allocator: Allocator) Emitter {
    return .{ .allocator = allocator, .context = context };
}

/// Transient stack-local cursor bundling an `Allocator` with a `*AstContext`.
///
/// Never stored on `AstContext` or descriptors; construct via `AstContext.emitter`
/// to perform low-level token, node, `extra_data`, and root-declaration writes
/// while keeping explicit-allocator ownership.
pub const Emitter = struct {
    /// Allocator forwarded to every mutating buffer operation.
    allocator: Allocator,
    /// Target `AstContext` receiving tokens, nodes, `extra_data`, and declarations.
    context: *Self,

    /// Append a syntax node and return its index without registering it at root.
    ///
    /// - `main` identifies its principal token, not necessarily its first one.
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
    /// With an allocator, `var context = try AstContext.init(allocator);`, and
    /// `const out = context.emitter(allocator);`:
    ///
    /// ```zig
    /// const number_token = try out.token(.number_literal, "42");
    /// const number_node = try out.addNode(.number_literal, number_token, undefined);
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
        self: Emitter,
        tag: Ast.Node.Tag,
        main: Ast.TokenIndex,
        data: Ast.Node.Data,
    ) ResultError!Ast.Node.Index {
        const ctx = self.context;
        if (ctx.state != .building) return error.InvalidLifecycle;
        if (tag == .root and ctx.nodes.len != 0) return error.InvalidRootNode;
        const end = try checkedEnd(ctx.nodes.len, 1, max_node_count);
        try ctx.nodes.append(self.allocator, .{ .tag = tag, .main_token = main, .data = data });
        return @fromBackingInt(end - 1);
    }

    fn appendToken(
        self: Emitter,
        tag: Token.Tag,
        lead_nl: bool,
        prefix: []const u8,
        spelling: ?[]const u8,
        trail: ?u8,
    ) ResultError!Ast.TokenIndex {
        const ctx = self.context;
        try ctx.ensureTokenWritable();
        const body = spelling orelse tag.lexeme() orelse return error.MissingTokenSpelling;
        const token_end = try checkedEnd(ctx.tokens.len, 1, max_token_count);
        const src = &ctx.source;
        const src_len = src.items.len;
        const need_nl = lead_nl and src_len != 0 and src.items[src_len - 1] != '\n';
        const lead: usize = @intFromBool(need_nl);
        const lead_and_prefix = try checkedEnd(lead, prefix.len, max_source_bytes);
        const after_prefix = try checkedEnd(src_len, lead_and_prefix, max_source_bytes);
        const end_with_nul = try checkedSourceEnd(after_prefix, body.len, tag);
        // Reserve source capacity before tokens.append so partial mutation never occurs on OOM.
        try src.ensureUnusedCapacity(self.allocator, @as(usize, end_with_nul - 1) - src_len);
        const start: Ast.ByteOffset = @intCast(src_len + lead);
        try ctx.tokens.append(self.allocator, .{ .tag = tag, .start = start });
        if (lead != 0) src.appendAssumeCapacity('\n');
        src.appendSliceAssumeCapacity(prefix);
        src.appendSliceAssumeCapacity(body);
        if (trail) |byte| src.appendAssumeCapacity(byte);
        return token_end - 1;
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
    /// With an allocator, `var context = try AstContext.init(allocator);`, and
    /// `const out = context.emitter(allocator);`:
    ///
    /// ```zig
    /// const const_token = try out.token(.keyword_const, null);
    /// const name_token = try out.token(.identifier, "answer");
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
    pub fn token(self: Emitter, tag: Token.Tag, spelling: ?[]const u8) ResultError!Ast.TokenIndex {
        return self.appendToken(tag, false, "", spelling, if (tag == .eof) null else ' ');
    }

    /// Append one or more raw `//` line comments to `source` without creating tokens.
    pub fn comment(self: Emitter, text: []const u8) ResultError!void {
        return self.context.appendCommentRaw(self.allocator, text);
    }

    /// Append a fixed-lexeme syntax token and discard its index.
    pub fn syntax(self: Emitter, tag: Token.Tag) ResultError!void {
        _ = try self.token(tag, null);
    }

    /// Append a slice of fixed-lexeme syntax tokens in order.
    pub fn syntaxList(self: Emitter, tags: []const Token.Tag) ResultError!void {
        for (tags) |tag| try self.syntax(tag);
    }

    /// Append encoded `extra_data` words in order and return their starting index.
    ///
    /// Copies `words`; the node tag still determines the record layout. `words` must
    /// not alias `extra_data`, which may reallocate during the copy. No padding or
    /// type conversion is added.
    ///
    /// For an empty buffer, `out.addExtra(&.{ 10, 20 })` returns index zero and stores
    /// the two words in that order. A node must attach the resulting range or record;
    /// appending words alone creates no syntax nodes.
    ///
    /// ### Errors
    ///
    /// Returns `error.InvalidLifecycle` if `state != .building`, `error.IndexOverflow`
    /// if `extra_data` would exceed `max_extra_words`, or `error.OutOfMemory`.
    pub fn addExtra(self: Emitter, words: []const u32) ResultError!Ast.ExtraIndex {
        if (self.context.state != .building) return error.InvalidLifecycle;
        const extra = &self.context.extra_data;
        _ = try checkedEnd(extra.items.len, words.len, max_extra_words);
        const extra_start: u32 = @intCast(extra.items.len);
        try extra.appendSlice(self.allocator, words);
        return @fromBackingInt(extra_start);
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
    pub fn addExtraStruct(self: Emitter, record: anytype) ResultError!Ast.ExtraIndex {
        const info = @typeInfo(@TypeOf(record)).@"struct";
        var words: [info.field_names.len]u32 = undefined;
        inline for (info.field_names, info.field_types, &words) |field_name, FieldType, *slot| {
            const val = @field(record, field_name);
            slot.* = switch (FieldType) {
                Ast.Node.Index, Ast.Node.OptionalIndex => @backingInt(val),
                Ast.OptionalTokenIndex, Ast.ExtraIndex => @backingInt(val),
                Ast.TokenIndex => val,
                else => @compileError("unsupported AST extra_data field type"),
            };
        }
        return self.addExtra(&words);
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
    pub fn addDeclaration(self: Emitter, declaration_node: Ast.Node.Index) ResultError!void {
        if (self.context.state != .building) return error.InvalidLifecycle;
        if (declaration_node == .root) return error.InvalidRootNode;
        _ = try checkedEnd(self.context.declarations.items.len, 1, max_extra_words);
        try self.context.declarations.append(self.allocator, @backingInt(declaration_node));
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
    /// Used for `///`, `//!`, and `\\` multiline string literal line tokens. Checks
    /// `lead_nl + prefix.len` and `body.len` sequentially via `checkedEnd` and
    /// `checkedSourceEnd` so `usize` addition cannot overflow on 32-bit targets.
    /// Rejects `.eof` with `error.InvalidAstInvariant`.
    pub fn lineToken(
        self: Emitter,
        tag: Token.Tag,
        prefix: []const u8,
        body: []const u8,
    ) ResultError!Ast.TokenIndex {
        if (tag == .eof) return error.InvalidAstInvariant;
        return self.appendToken(tag, true, prefix, body, '\n');
    }

    /// Emit `///` (`.doc_comment`) or `//!` (`.container_doc_comment`) when `text` is non-null.
    pub fn docComment(self: Emitter, comptime tag: Token.Tag, text: ?[]const u8) ResultError!void {
        const content = text orelse return;
        const base = if (tag == .container_doc_comment) "//!" else "///";
        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |line|
            _ = try self.lineToken(tag, if (line.len == 0) base else base ++ " ", line);
    }

    /// Return the tag of the most recently appended token, or `null` if `tokens` is empty.
    pub fn lastTokenTag(self: Emitter) ?Token.Tag {
        const tags = self.context.tokens.items(.tag);
        return if (tags.len == 0) null else tags[tags.len - 1];
    }
};
