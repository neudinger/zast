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
//! (arena + `NameScope`) and unmanaged `AstContext`. All deduplicated import keys
//! and descriptor slices live in `builder`'s arena and are freed together by
//! `deinit()`. `deinit()` releases both `context` and `builder` and marks
//! `context.state = .finalized`, so repeated `deinit()` calls are safe no-ops and
//! post-`deinit` operations fail closed with `error.InvalidLifecycle` without
//! allocating.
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

/// Allocator passed to `AstContext` operations and backing `builder`'s arena.
backing: Allocator,
/// Arena-backed descriptor builder for expressions, blocks, containers, and switches.
builder: Builder,
/// Unmanaged `AstContext` receiving checked file-scope emissions.
context: AstContext,
/// Arena-owned map from module path to cached import identifier handle (`importDecl`).
imports: std.StringHashMapUnmanaged(ExprPtr) = .empty,

/// Initialize a `FileBuilder` with a fresh `.root`-initialized `AstContext` and `Builder`.
pub fn init(backing_allocator: Allocator) InitError!Self {
    return .{
        .backing = backing_allocator,
        .builder = Builder.init(backing_allocator),
        .context = try AstContext.init(backing_allocator),
    };
}

/// Release the underlying `AstContext` buffers and `Builder` arena.
///
/// Safe to call more than once; marks `context.state = .finalized` so post-`deinit` calls
/// fail closed with `error.InvalidLifecycle` without allocating, and invalidates all
/// arena-backed handles previously returned through `self.builder` or `self.importDecl`.
pub fn deinit(self: *Self) void {
    self.imports = .empty;
    self.context.deinit(self.backing);
    self.context = .{ .state = .finalized };
    self.builder.deinit();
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

fn ensureReady(self: *const Self) errors.ContextError!void {
    const tags = self.context.tokens.items(.tag);
    if (self.context.state != .building or (tags.len != 0 and tags[tags.len - 1] == .eof))
        return error.InvalidLifecycle;
    if (self.context.nodes.len == 0) return error.MissingRootNode;
    if (self.context.nodes.items(.tag)[0] != .root) return error.InvalidRootNode;
}

/// Deduplicate and emit `const <alias> = @import("<module_name>");`, returning its identifier
/// handle.
///
/// Repeated calls with the same `module_name` return the previously emitted identifier handle
/// without emitting a duplicate declaration. Rejects empty or NUL-containing `module_name`
/// with `error.InvalidLiteral`. If `raw_alias` is already reserved in `self.builder.scope`
/// (by an earlier import, top-level declaration, or `reserveName`), allocates the next
/// deterministic fresh alias (`{raw_alias}_{n}`) and commits it only after emission succeeds.
pub fn importDecl(self: *Self, raw_alias: []const u8, module_name: []const u8) FileError!ExprPtr {
    try self.ensureReady();
    try Identifier.validateRaw(raw_alias);
    if (self.imports.get(module_name)) |existing| return existing;
    const quoted_mod = try self.builder.externLib(module_name);
    const alloc = self.builder.allocator();
    const scope = &self.builder.scope;
    try self.imports.ensureUnusedCapacity(alloc, 1);
    try scope.reserved.ensureUnusedCapacity(alloc, 1);
    const key = try alloc.dupe(u8, module_name);
    var counter_ptr: ?*usize = null;
    var prefix_key: ?[]u8 = null;
    var next_counter: usize = 0;
    const raw_key: []u8 = if (!scope.reserved.contains(raw_alias))
        try alloc.dupe(u8, raw_alias)
    else fresh_blk: {
        counter_ptr = scope.counters.getPtr(raw_alias);
        if (counter_ptr == null) {
            try scope.counters.ensureUnusedCapacity(alloc, 1);
            prefix_key = try alloc.dupe(u8, raw_alias);
        }
        var counter: usize = if (counter_ptr) |ptr| ptr.* else 0;
        while (true) {
            const next = std.math.add(usize, counter, 1) catch return error.IndexOverflow;
            const cand = try std.fmt.allocPrint(alloc, "{s}_{d}", .{ raw_alias, counter });
            if (!scope.reserved.contains(cand)) {
                next_counter = next;
                break :fresh_blk cand;
            }
            counter = next;
        }
    };
    const escaped = try Identifier.escape(alloc, raw_key, .{});
    const handle = try self.builder.identRaw(escaped);
    const mod_arg = [1]Expression{.{ .string_literal = quoted_mod }};
    const desc: Declaration = .{
        .value = .{ .builtin_call = .{ .name = "@import", .arguments = &mod_arg } },
    };
    try self.context.emitChecked(self.backing, desc, escaped, .private);
    scope.reserved.putAssumeCapacityNoClobber(raw_key, escaped);
    if (counter_ptr) |ptr|
        ptr.* = next_counter
    else if (prefix_key) |pkey|
        scope.counters.putAssumeCapacityNoClobber(pkey, next_counter);
    self.imports.putAssumeCapacity(key, handle);
    return handle;
}

/// Escape `raw_name`, emit any checked root `descriptor` (`Declaration`, `Container`,
/// `FunctionDeclaration`, or custom root emitter) via `AstContext.emitChecked`, and reserve
/// `raw_name` in `self.builder.scope` upon success.
pub fn emit(self: *Self, visibility: Vis, raw_name: []const u8, descriptor: anytype) !void {
    try self.ensureReady();
    try Identifier.validateRaw(raw_name);
    const alloc = self.builder.allocator();
    const scope = &self.builder.scope;
    const existing = scope.reserved.get(raw_name);
    const raw_key = if (existing == null) try alloc.dupe(u8, raw_name) else &.{};
    const escaped = existing orelse escape_blk: {
        try scope.reserved.ensureUnusedCapacity(alloc, 1);
        break :escape_blk try Identifier.escape(alloc, raw_name, .{});
    };
    try self.context.emitChecked(self.backing, descriptor, escaped, visibility);
    if (existing == null) scope.reserved.putAssumeCapacityNoClobber(raw_key, escaped);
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
    try self.ensureReady();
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
    try self.ensureReady();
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
    try self.ensureReady();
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
    try self.ensureReady();
    const desc = try self.builder.testDecl(raw_name, statements);
    return self.context.emitRoot(self.backing, .@"test", desc, .{});
}

/// Build and emit a checked file-scope `test <escaped raw_ident> { ... }` declaration.
pub fn testDeclIdent(self: *Self, raw_ident: []const u8, statements: anytype) FileError!void {
    try self.ensureReady();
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
