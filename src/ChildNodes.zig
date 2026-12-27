//! Internal storage for an ordered list of AST child indexes.
//!
//! Up to two indexes fit inline; callers choose a limit of zero, one, or two
//! according to their node layout. Larger lists reserve a contiguous range
//! initialized to `Ast.Node.OptionalIndex.none` before recursive emission.
//!
//! Only indexes are retained, so buffer growth cannot invalidate this description.
//! `AstContext` owns all allocated storage. Tokens, node tags, and the final
//! `Node.Data` layout remain caller decisions. Callers append every child in order via
//! `appendAssumeCapacity` before reading `range`, `inline_nodes`, calling `appendRange`,
//! or finalizing with `finish`.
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
//! const out = context.emitter(allocator);
//! var children = try ChildNodes.init(out, 3, 2);
//! for ([_][]const u8{ "first", "second", "third" }) |name| {
//!     const node = try out.addNode(.identifier, try out.token(.identifier, name), undefined);
//!     children.appendAssumeCapacity(out, node);
//! }
//! const range_index = try children.appendRange(out);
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

/// `Ast.Node.Data` encoding layout selected when finalizing a `ChildNodes` list.
pub const Layout = union(enum) {
    /// Direct child list: `.opt_node_and_opt_node` inline or `.extra_range` out of line.
    direct,
    /// Lead node (`node`) followed by child list: `.node_and_node` (when `require_single`
    /// is `true` and `count != 0`, as required by typed `.array_init_one*`) or
    /// `.node_and_opt_node` inline, or `.node_and_extra` with `SubRange` out of line.
    lead: struct { node: Ast.Node.Index, require_single: bool = false },
    /// Child list followed by a trailing node: `.opt_node_and_node` inline or
    /// `.extra_and_node` with `SubRange` out of line (used by `switch` prongs).
    trailing: Ast.Node.Index,
};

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
pub fn init(out: AstContext.Emitter, count: usize, inline_capacity: usize) ResultError!Self {
    std.debug.assert(inline_capacity <= 2);
    if (out.context.state != .building) return error.InvalidLifecycle;
    const uses_extra = count > inline_capacity;
    const extra_len = out.context.extra_data.items.len;
    const max_words = AstContext.max_extra_words;
    const end = try AstContext.checkedEnd(extra_len, if (uses_extra) count else 0, max_words);
    if (uses_extra) try out.context.extra_data.appendNTimes(out.allocator, empty_slot, count);
    return .{
        .range = .{ .start = @fromBackingInt(@intCast(extra_len)), .end = @fromBackingInt(end) },
        .count = @intCast(count),
        .uses_extra = uses_extra,
    };
}

/// Store the next emitted child node in source order without allocating.
///
/// Reacquires `extra_data` by index after any recursive child buffer growth. Use an `out`
/// cursor for the same context passed to `init` with its reserved range intact. Asserts
/// `self.len < self.count` and that `node` does not alias `Ast.Node.OptionalIndex.none`
/// (via `toOptional()`). Callers must write all `count` children via `appendAssumeCapacity`
/// before reading `range`, `inline_nodes`, calling `appendRange`, or calling `finish`.
pub fn appendAssumeCapacity(self: *Self, out: AstContext.Emitter, node: Ast.Node.Index) void {
    std.debug.assert(self.len < self.count);
    const optional_node = node.toOptional();
    if (self.uses_extra)
        out.context.extra_data.items[@backingInt(self.range.start) + self.len] = @backingInt(node)
    else
        self.inline_nodes[self.len] = optional_node;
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
/// Delegates to `AstContext.Emitter.addExtraStruct`, returning `error.InvalidLifecycle` if
/// `out.context.state != .building`, `error.IndexOverflow` if `extra_data` would exceed
/// `AstContext.max_extra_words`, or `error.OutOfMemory`.
pub fn appendRange(self: Self, out: AstContext.Emitter) ResultError!Ast.ExtraIndex {
    std.debug.assert(self.len == self.count);
    std.debug.assert(self.uses_extra or self.count == 0);
    return out.addExtraStruct(self.range);
}

/// Emit `items` separated by `.comma` tokens via `emit_fn(item, out)`.
///
/// `items.len` must fit the remaining capacity reserved in `init`.
pub fn appendCommaSeparated(
    self: *Self,
    out: AstContext.Emitter,
    items: anytype,
    comptime emit_fn: anytype,
) errors.EmitError!void {
    for (items, 0..) |item, index| {
        if (index != 0) try out.syntax(.comma);
        self.appendAssumeCapacity(out, try emit_fn(item, out));
    }
}

/// Finalize a child-list node under `layout`, choosing `inline_tag` when `!uses_extra`
/// or `extra_tag` when `uses_extra`.
///
/// Appends a `SubRange` record automatically for `.lead` and `.trailing` out-of-line
/// layouts; `.direct` out-of-line layouts store `.extra_range = self.range` directly.
/// Asserts every reserved slot was filled via `appendAssumeCapacity`.
pub fn finish(
    self: Self,
    out: AstContext.Emitter,
    main_token: Ast.TokenIndex,
    inline_tag: Ast.Node.Tag,
    extra_tag: Ast.Node.Tag,
    layout: Layout,
) ResultError!Ast.Node.Index {
    std.debug.assert(self.len == self.count);
    const slots = self.inline_nodes;
    const data: Ast.Node.Data = if (!self.uses_extra) switch (layout) {
        .direct => .{ .opt_node_and_opt_node = .{ slots[0], slots[1] } },
        .lead => |lead| if (lead.require_single and self.count != 0)
            .{ .node_and_node = .{ lead.node, slots[0].unwrap().? } }
        else
            .{ .node_and_opt_node = .{ lead.node, slots[0] } },
        .trailing => |tail| .{ .opt_node_and_node = .{ slots[0], tail } },
    } else switch (layout) {
        .direct => .{ .extra_range = self.range },
        .lead => |lead| .{ .node_and_extra = .{ lead.node, try self.appendRange(out) } },
        .trailing => |tail| .{ .extra_and_node = .{ try self.appendRange(out), tail } },
    };
    return out.addNode(if (self.uses_extra) extra_tag else inline_tag, main_token, data);
}
