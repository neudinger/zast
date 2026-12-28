//! Optional one-stop file facade unifying `Builder` and `AstContext`.
//!
//! `FileBuilder` layers a single-file convenience cursor on top of `Builder` and
//! `AstContext` without altering `AstContext`'s unmanaged ownership model. Callers
//! keep full access to `file.builder` (for expressions, scoped `BlockBuilder`,
//! `ContainerBuilder`, and `SwitchBuilder`) and `file.context` (for custom
//! `Validation.Options` or `Validation.Diagnostic` capture via `emitRoot`).
//!
//! ## Ownership and lifetimes
//!
//! `FileBuilder` stores its `backing` allocator alongside an embedded `Builder`
//! (arena + `NameScope`) and unmanaged `AstContext`. Deduplicated import records
//! live in `backing` (tracking `builder.reset_epoch` so resetting or deinitializing
//! `file.builder` never leaves dangling import handles or emits duplicate imports),
//! while descriptor slices live in `builder`'s arena; `deinit()` frees everything
//! together and marks `context.state = .finalized`, so repeated `deinit()` calls are
//! safe no-ops and post-`deinit` operations fail closed with `error.InvalidLifecycle`
//! without allocating.
//!
//! Every root declaration method checks `AstContext` readiness before mutating
//! `builder.scope` or `imports`, escapes `raw_name`, emits through checked
//! `AstContext.emitChecked` / `AstContext.emitRoot`, and reserves emitted
//! top-level names in `builder.scope` only after emission succeeds so subsequent
//! `importDecl` and `builder.freshName` calls avoid top-level collisions.
//!
//! ## Complete example
//!
//! Save as `example_test.zig` in `zast/` and run
//! `zig test --dep zast -Mroot=example_test.zig -Mzast=src/root.zig`.
//!
//! ```zig
//! const std = @import("std");
//! const zast = @import("zast");
//!
//! test "FileBuilder generates a complete module" {
//!     const allocator = std.testing.allocator;
//!     var file = try zast.FileBuilder.init(allocator);
//!     defer file.deinit();
//!
//!     try file.doc("Generated module.");
//!     const std_mod = try file.importDecl("std", "std");
//!     try file.constDecl(.public, "debug", null, try file.builder.field(std_mod, "debug"));
//!     const rendered = try file.finishRenderAlloc();
//!     defer allocator.free(rendered);
//!     try std.testing.expectEqualStrings(
//!         "//! Generated module.\nconst std = @import(\"std\");\npub const debug = std.debug;\n",
//!         rendered,
//!     );
//! }
//! ```
//!
//! ## Expected output
//!
//! ```zig
//! //! Generated module.
//! const std = @import("std");
//! pub const debug = std.debug;
//! ```

const std = @import("std");
const errors = @import("errors.zig");
const AstContext = @import("AstContext.zig");
const Builder = @import("Builder.zig");
const Container = @import("Container.zig");
const Declaration = @import("Declaration.zig");
const Expression = @import("Expression.zig").Expression;
const FunctionDeclaration = @import("FunctionDeclaration.zig");
const Identifier = @import("Identifier.zig");
const Allocator = std.mem.Allocator;

const Self = @This();
const ExprPtr = *const Expression;
const Vis = Declaration.Visibility;
const Param = FunctionDeclaration.Parameter;
const InitError = Allocator.Error || errors.ContextError;
const FileError = Allocator.Error || errors.Error;

/// Options for `FileBuilder.container` (optional `///` doc comment attached to the declaration).
pub const ContainerDeclOptions = struct {
    /// Optional `///` doc-comment text emitted before `[pub] const Name = struct/enum/union ...;`.
    doc_comment: ?[]const u8 = null,
};

const ImportEntry = struct {
    escaped: []u8,
    handle: ExprPtr,
    epoch: usize,
};

/// Allocator passed to `AstContext` operations, `imports` metadata, and `builder`'s arena.
backing: Allocator,
/// Arena-backed descriptor builder for expressions, blocks, containers, and switches.
builder: Builder,
/// Unmanaged `AstContext` receiving checked file-scope emissions.
context: AstContext,
/// Internal backing-allocated cache of emitted imports keyed by module path; prefer `importDecl`.
imports: std.StringHashMapUnmanaged(ImportEntry) = .empty,
/// Internal backing-allocated set of emitted top-level/import raw names so resetting
/// `self.builder` re-seeds `self.builder.scope` without alias collisions.
emitted_names: std.StringHashMapUnmanaged(void) = .empty,
/// Last `builder.reset_epoch` synchronized with `emitted_names`.
builder_epoch: usize = 0,

/// Initialize a `FileBuilder` with a fresh `.root`-initialized `AstContext` and `Builder`.
pub fn init(backing_allocator: Allocator) InitError!Self {
    return .{
        .backing = backing_allocator,
        .builder = Builder.init(backing_allocator),
        .context = try AstContext.init(backing_allocator),
    };
}

/// Release the underlying `AstContext` buffers, `imports` cache, and `Builder` arena.
///
/// Safe to call more than once; marks `context.state = .finalized` so post-`deinit` calls
/// fail closed with `error.InvalidLifecycle` without allocating, and invalidates all
/// arena-backed handles previously returned through `self.builder` or `self.importDecl`.
pub fn deinit(self: *Self) void {
    var iter = self.imports.iterator();
    while (iter.next()) |entry| {
        self.backing.free(entry.key_ptr.*);
        self.backing.free(entry.value_ptr.escaped);
    }
    self.imports.deinit(self.backing);
    self.imports = .empty;
    var name_iter = self.emitted_names.keyIterator();
    while (name_iter.next()) |key| self.backing.free(key.*);
    self.emitted_names.deinit(self.backing);
    self.emitted_names = .empty;
    self.context.deinit(self.backing);
    self.context = .{ .state = .finalized };
    self.builder.deinit();
    self.builder_epoch = self.builder.reset_epoch;
}

fn syncScope(self: *Self) Allocator.Error!void {
    if (self.builder_epoch == self.builder.reset_epoch) return;
    const alloc = self.builder.allocator();
    var iter = self.emitted_names.keyIterator();
    while (iter.next()) |key| {
        _ = self.builder.scope.reserve(alloc, key.*) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.EmptyIdentifier, error.InvalidIdentifier => unreachable,
        };
    }
    self.builder_epoch = self.builder.reset_epoch;
}

/// Append one or more checked `//` line comments to the file source via `AstContext.emitComment`.
pub fn comment(self: *Self, text: []const u8) (InitError || errors.LiteralError)!void {
    return self.context.emitComment(self.backing, text);
}

/// Emit a checked `//!` file-level container doc comment via `AstContext.emitRoot(.doc, ...)`.
///
/// Must precede declarations and non-doc tokens (returns `error.InvalidLifecycle` otherwise).
pub fn doc(self: *Self, text: []const u8) FileError!void {
    return self.context.emitRoot(self.backing, .doc, text, .{});
}

/// Deduplicate and emit `const <alias> = @import("<module_name>");`, returning its identifier
/// handle.
///
/// Repeated calls with the same `module_name` return the previously emitted identifier handle
/// without emitting a duplicate declaration (refreshing the arena handle and re-seeding
/// emitted top-level names automatically if `self.builder` was reset). Rejects empty or
/// NUL-containing `module_name` with `error.InvalidLiteral`. If `raw_alias` is already
/// reserved in `self.builder.scope` (by an earlier import, top-level declaration, or
/// `reserveName`), allocates the next deterministic fresh alias (`{raw_alias}_{n}`) and
/// commits it only after emission succeeds.
pub fn importDecl(self: *Self, raw_alias: []const u8, module_name: []const u8) FileError!ExprPtr {
    try self.context.validateReady();
    try Identifier.validateRaw(raw_alias);
    try self.syncScope();
    if (self.imports.getPtr(module_name)) |entry| {
        if (entry.epoch != self.builder.reset_epoch) {
            entry.handle = try self.builder.identRaw(entry.escaped);
            entry.epoch = self.builder.reset_epoch;
        }
        return entry.handle;
    }
    const quoted_mod = try self.builder.externLib(module_name);
    const alloc = self.builder.allocator();
    const scope = &self.builder.scope;
    const fresh_cand: ?Identifier.NameScope.FreshCandidate = if (scope.reserved.contains(raw_alias))
        try scope.peekFresh(alloc, raw_alias)
    else
        null;
    const chosen_raw = if (fresh_cand) |cand| cand.raw else raw_alias;
    const escaped = try self.builder.escape(chosen_raw);
    const handle = try self.builder.identRaw(escaped);
    const key = try self.backing.dupe(u8, module_name);
    errdefer self.backing.free(key);
    const owned_escaped = try self.backing.dupe(u8, escaped);
    errdefer self.backing.free(owned_escaped);
    const need_name = !self.emitted_names.contains(chosen_raw);
    const owned_name: ?[]u8 = if (need_name) try self.backing.dupe(u8, chosen_raw) else null;
    errdefer if (owned_name) |bytes| self.backing.free(bytes);
    try self.imports.ensureUnusedCapacity(self.backing, 1);
    if (need_name) try self.emitted_names.ensureUnusedCapacity(self.backing, 1);

    const mod_arg = [1]Expression{.{ .string_literal = quoted_mod }};
    const desc: Declaration = .{
        .value = .{ .builtin_call = .{ .name = "@import", .arguments = &mod_arg } },
    };
    try self.context.emitChecked(self.backing, desc, escaped, .private);
    // From here `context` already holds the emitted declaration; poison on any scope OOM.
    errdefer self.context.state = .failed;
    if (fresh_cand) |cand|
        _ = try scope.commitFresh(alloc, raw_alias, cand)
    else
        _ = try scope.reserve(alloc, raw_alias);
    if (owned_name) |bytes| self.emitted_names.putAssumeCapacityNoClobber(bytes, {});
    self.imports.putAssumeCapacityNoClobber(key, .{
        .escaped = owned_escaped,
        .handle = handle,
        .epoch = self.builder.reset_epoch,
    });
    return handle;
}

/// Escape `raw_name`, emit any checked root `descriptor` (`Declaration`, `Container`,
/// `FunctionDeclaration`, or custom root emitter) via `AstContext.emitChecked`, and reserve
/// `raw_name` in `self.builder.scope` upon success.
pub fn emit(self: *Self, visibility: Vis, raw_name: []const u8, descriptor: anytype) !void {
    try self.context.validateReady();
    try self.syncScope();
    const alloc = self.builder.allocator();
    const scope = &self.builder.scope;
    const escaped = if (scope.reserved.get(raw_name)) |existing|
        existing
    else escape_blk: {
        const formatted = try Identifier.escape(alloc, raw_name, .{});
        try scope.reserved.ensureUnusedCapacity(alloc, 1);
        break :escape_blk formatted;
    };
    const need_name = !self.emitted_names.contains(raw_name);
    const owned_name: ?[]u8 = if (need_name) try self.backing.dupe(u8, raw_name) else null;
    var owns_name = owned_name != null;
    errdefer if (owns_name) self.backing.free(owned_name.?);
    if (need_name) try self.emitted_names.ensureUnusedCapacity(self.backing, 1);
    try self.context.emitChecked(self.backing, descriptor, escaped, visibility);
    errdefer self.context.state = .failed;
    if (owned_name) |bytes| {
        if (self.emitted_names.contains(bytes)) {
            owns_name = false;
            self.backing.free(bytes);
        } else {
            try self.emitted_names.putNoClobber(self.backing, bytes, {});
            owns_name = false;
        }
    }
    _ = try scope.reserve(alloc, raw_name);
}

/// Build and emit a checked global `const`/`var` declaration with full `Builder.DeclOptions`.
pub fn decl(
    self: *Self,
    visibility: Vis,
    raw_name: []const u8,
    type_expr: anytype,
    value: anytype,
    options: Builder.DeclOptions,
) FileError!void {
    try self.context.validateReady();
    const desc = try self.builder.decl(type_expr, value, options);
    return self.emit(visibility, raw_name, desc);
}

/// Build and emit a checked `[pub] const <escaped raw_name>[: type_expr] = <value>;` declaration.
pub fn constDecl(
    self: *Self,
    visibility: Vis,
    raw_name: []const u8,
    type_expr: anytype,
    value: anytype,
) FileError!void {
    return self.decl(visibility, raw_name, type_expr, value, .{});
}

/// Build and emit a checked `[pub] var <escaped raw_name>[: type_expr] = <value>;` declaration.
pub fn varDecl(
    self: *Self,
    visibility: Vis,
    raw_name: []const u8,
    type_expr: anytype,
    value: anytype,
) FileError!void {
    return self.decl(visibility, raw_name, type_expr, value, .{ .kind = .variable });
}

/// Build and emit a checked `[pub] fn <escaped raw_name>(...)` declaration with `FuncOptions`.
pub fn func(
    self: *Self,
    visibility: Vis,
    raw_name: []const u8,
    params: []const Param,
    return_type: anytype,
    statements: anytype,
    options: Builder.FuncOptions,
) FileError!void {
    try self.context.validateReady();
    const desc = try self.builder.func(params, return_type, statements, options);
    return self.emit(visibility, raw_name, desc);
}

/// Emit a checked `[pub] const <escaped raw_name> = struct/enum/union { ... };` declaration.
///
/// Accepts a `Container`, `*const Container`, `*Container`, `Builder.ContainerBuilder`,
/// `*Builder.ContainerBuilder`, or `*const Builder.ContainerBuilder`. Set `options.doc_comment`
/// to attach a `///` doc comment to the declaration without cloning into `builder`'s arena.
pub fn container(
    self: *Self,
    visibility: Vis,
    raw_name: []const u8,
    container_or_builder: anytype,
    options: ContainerDeclOptions,
) FileError!void {
    try self.context.validateReady();
    const TargetType = @TypeOf(container_or_builder);
    const ContBuilder = Builder.ContainerBuilder;
    const ptr: *const Container = switch (TargetType) {
        ContBuilder, *ContBuilder, *const ContBuilder => try container_or_builder.finish(),
        Container => &container_or_builder,
        *const Container, *Container => container_or_builder,
        else => @compileError(
            "FileBuilder.container expects Container, *const Container, or ContainerBuilder; " ++
                "found " ++ @typeName(TargetType),
        ),
    };
    if (options.doc_comment) |text| {
        const desc: Declaration = .{ .doc_comment = text, .value = .{ .container = ptr } };
        return self.emit(visibility, raw_name, desc);
    }
    return self.emit(visibility, raw_name, ptr);
}

/// Build and emit a checked file-scope `test ["name"] { ... }` declaration.
///
/// Non-null `raw_name` is quoted and escaped automatically into a Zig string literal.
pub fn testDecl(self: *Self, raw_name: ?[]const u8, statements: anytype) FileError!void {
    try self.context.validateReady();
    const desc = try self.builder.testDecl(raw_name, statements);
    return self.context.emitRoot(self.backing, .@"test", desc, .{});
}

/// Build and emit a checked file-scope `test <escaped raw_ident> { ... }` declaration.
pub fn testDeclIdent(self: *Self, raw_ident: []const u8, statements: anytype) FileError!void {
    try self.context.validateReady();
    const desc = try self.builder.testDeclIdent(raw_ident, statements);
    return self.context.emitRoot(self.backing, .@"test", desc, .{});
}

/// Finalize the underlying `AstContext` into a single-owner `AstContext.OwnedAst`.
///
/// Free the returned `OwnedAst` with `owned.deinit(backing_allocator)`.
pub fn finishOwned(self: *Self) InitError!AstContext.OwnedAst {
    return self.context.finishOwned(self.backing);
}

/// Finalize and render formatted Zig source using `self.backing`.
///
/// Free the returned buffer with `backing_allocator.free(rendered)`.
pub fn finishRenderAlloc(self: *Self) InitError![]u8 {
    return self.context.finishRenderAlloc(self.backing);
}
