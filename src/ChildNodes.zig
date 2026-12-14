//! Internal storage for an ordered list of AST child indexes.
//!
//! Up to two indexes fit inline; callers choose a limit of zero, one, or two
//! according to their node layout. Larger lists reserve a contiguous range
//! initialized to `Ast.Node.OptionalIndex.none` before recursive emission.
//!
//! Only indexes are retained, so buffer growth cannot invalidate this description.
//! `AstContext` owns all allocated storage. Tokens, node tags, and the final
//! `Node.Data` layout remain caller decisions. Callers append every child in order via
//! `appendAssumeCapacity` before reading `range`, `inline_nodes`, or calling `appendRange`.
//!
//! This helper is internal and is not exported by `@import("zast")`. Generator
//! implementations import it as `@import("ChildNodes.zig")`.
//!
//! ## Example
//!
//! With that import, `AstContext`, an allocator, and a fresh context initialized via
//! `AstContext.init(allocator)` (node zero reserved as `.root`):
//!
//! ```zig
//! var children = try ChildNodes.init(allocator, &context, 3, 2);
//! for ([_][]const u8{ "first", "second", "third" }) |name| {
//!     const node = try context.identifierExpression(allocator, name);
//!     children.appendAssumeCapacity(&context, node);
//! }
//! const range_index = try children.appendRange(allocator, &context);
//! // Attach range_index to a node whose layout expects a SubRange record.
//! ```
//!
//! ## Expected result
//!
//! No complete source file is emitted. With no earlier extra data, the first
//! three words contain the child node indexes; the final two encode `[0, 3)`:
//!
//! ```text
//! context.extra_data.items = { 1, 2, 3, 0, 3 }
//! range_index = 3
//! ```

const std = @import("std");
const errors = @import("errors.zig");
const AstContext = @import("AstContext.zig");
const Ast = std.zig.Ast;
const ResultError = std.mem.Allocator.Error || errors.ContextError;
const Self = @This();

// Sentinel written to newly reserved `extra_data` slots so unfilled slots after
// an early child emission error remain deterministic `.none` rather than `undefined`.
const empty_slot: u32 = @backingInt(Ast.Node.OptionalIndex.none);

/// Optional child slots for inline node layouts (`!uses_extra`); unused slots stay `.none`.
inline_nodes: [2]Ast.Node.OptionalIndex = @splat(.none),
/// Child range in `extra_data`; storage is reserved only when `uses_extra` is true.
/// Empty lists have a valid empty range; nonempty inline lists do not use it.
range: Ast.Node.SubRange,
/// Total number of child slots expected by this list.
count: u32,
/// Number of child nodes written via `appendAssumeCapacity`; reaches `count` when complete.
len: u32 = 0,
/// Whether children belong in the reserved `extra_data` range rather than `inline_nodes`.
uses_extra: bool,

/// Reserve out-of-line slots filled with `Ast.Node.OptionalIndex.none` before child emission.
///
/// `inline_capacity` may be runtime data, as typed and inferred initializers have different inline
/// capacities. Asserts `inline_capacity <= 2`, and reserves `count` slots in `extra_data` only when
/// `count > inline_capacity`. Counts and resulting extra-data offsets must fit `u32`.
///
/// ### Errors
///
/// Returns `error.InvalidLifecycle` if `context.state != .building`, `error.IndexOverflow` if
/// `extra_data` would exceed `AstContext.max_extra_words`, or `error.OutOfMemory` on allocation
/// failure. Discard and `deinit` the enclosing context after failure.
pub fn init(
    allocator: std.mem.Allocator,
    context: *AstContext,
    count: usize,
    inline_capacity: usize,
) ResultError!Self {
    std.debug.assert(inline_capacity <= 2);
    if (context.state != .building) return error.InvalidLifecycle;
    const uses_extra = count > inline_capacity;
    const end = try AstContext.checkedEnd(
        context.extra_data.items.len,
        if (uses_extra) count else 0,
        AstContext.max_extra_words,
    );
    const start: u32 = @intCast(context.extra_data.items.len);
    if (uses_extra) try context.extra_data.appendNTimes(allocator, empty_slot, count);
    return .{
        .range = .{ .start = @fromBackingInt(start), .end = @fromBackingInt(end) },
        .count = @intCast(count),
        .uses_extra = uses_extra,
    };
}

/// Store the next emitted child node in source order without allocating.
///
/// Reacquires `extra_data` by index after any recursive child buffer growth. Use the same
/// `context` passed to `init` with its reserved range intact. Asserts `self.len < self.count` and
/// that `node` does not alias `Ast.Node.OptionalIndex.none` (via `toOptional()`). Callers must
/// write all `count` children via `appendAssumeCapacity` before reading `range`, `inline_nodes`,
/// or calling `appendRange`.
pub fn appendAssumeCapacity(self: *Self, context: *AstContext, node: Ast.Node.Index) void {
    std.debug.assert(self.len < self.count);
    const optional_node = node.toOptional();
    if (self.uses_extra) {
        context.extra_data.items[@backingInt(self.range.start) + self.len] = @backingInt(node);
    } else {
        self.inline_nodes[self.len] = optional_node;
    }
    self.len += 1;
}

/// Append a `SubRange` record for layouts whose other slot holds another node.
///
/// Direct-range layouts read `range` instead; only ranged (`uses_extra == true`) or empty
/// (`count == 0`) lists have a valid extra-data range to append. Asserts `self.len == self.count`
/// and `self.uses_extra or self.count == 0`.
///
/// ### Errors
///
/// Delegates to `AstContext.addExtra`, returning `error.InvalidLifecycle` if `context.state !=
/// .building`, `error.IndexOverflow` if `extra_data` would exceed `AstContext.max_extra_words`, or
/// `error.OutOfMemory`.
pub fn appendRange(
    self: Self,
    allocator: std.mem.Allocator,
    context: *AstContext,
) ResultError!Ast.ExtraIndex {
    std.debug.assert(self.len == self.count);
    std.debug.assert(self.uses_extra or self.count == 0);
    return context.addExtra(
        allocator,
        &.{ @backingInt(self.range.start), @backingInt(self.range.end) },
    );
}
