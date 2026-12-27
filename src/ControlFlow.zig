//! Borrowed control-flow descriptions for `if`, `for`, `inline for`, `while`,
//! `inline while`, and `switch` constructs (with optional labels on loops and
//! `switch`), plus value-producing `if` and `switch` expressions.
//!
//! Statement forms attach through `Block.Statement` (`.@"if"`, `.@"for"`,
//! `.@"while"`, and `.expression` for `Switch`). Value-producing forms attach
//! through `Expression.@"if"` (`IfExpression`) and `Expression.@"switch"` (`Switch`).
//! Emit any construct directly via `AstContext.emitChild` with `.node`.
//!
//! ## Ownership and errors
//!
//! Descriptions borrow their strings, slices, and child descriptions until
//! emission ends; no descriptor here stores an allocator or needs `deinit`.
//! Keep borrowed inputs alive and acyclic until emission returns.
//!
//! Structural preconditions (`DescriptorError`: empty `for` inputs, capture
//! count mismatch, empty `switch` prong items, or forbidden branch
//! statements) are checked before a construct writes its own syntax. Allocation
//! and child emission errors propagate and may leave partial output in the
//! `AstContext`; discard that context (or emit via `AstContext.emitChecked`).
//! Spellings, capture scopes, and runtime semantics remain the caller's
//! responsibility.
//!
//! ## Usage
//!
//! Import this namespace with `const ControlFlow = @import("zast").ControlFlow;`.
//! Examples assume `Block = @import("zast").Block`,
//! `Expression = @import("zast").Expression`,
//! `AstContext = @import("zast").AstContext`, an `allocator`, and a context
//! initialized with `AstContext.init(allocator)`. `AstContext` shows full
//! finalization and rendering.
//!
//! ## Example
//!
//! ```zig
//! const zero: Expression = .{ .integer_literal = "0" };
//! const limit: Expression = .{ .integer_literal = "8" };
//! const idx: Expression = .{ .identifier = "index" };
//! const out: Expression = .{ .identifier = "out" };
//! const slot: Expression = .{
//!     .postfix = .{ .base = &out, .operation = .{ .index = &idx } },
//! };
//! const loop_body = [_]Block.Statement{
//!     .{ .assignment = .{ .target = slot, .value = idx } },
//! };
//! const loop: ControlFlow.For = .{
//!     .is_inline = true,
//!     .inputs = &.{.{ .range = .{ .start = zero, .end = limit } }},
//!     .captures = &.{.{ .name = "index" }},
//!     .body = .{ .block = .{ .statements = &loop_body } },
//! };
//! const statements = [_]Block.Statement{.{ .@"for" = loop }};
//! const body_node = try context.emitChild(allocator, .node, Block{ .statements = &statements });
//! // Attach body_node to a FunctionDeclaration.
//! ```
//!
//! ## Expected output
//!
//! Formatted function body:
//!
//! ```zig
//! {
//!     inline for (0..8) |index| {
//!         out[index] = index;
//!     }
//! }
//! ```

const std = @import("std");
const AstContext = @import("AstContext.zig");
const Block = @import("Block.zig");
const ChildNodes = @import("ChildNodes.zig");
const descriptor_check = @import("descriptor_check.zig");
const errors = @import("errors.zig");
const expr_mod = @import("Expression.zig");
const Expression = expr_mod.Expression;
const Ast = std.zig.Ast;
const Emitter = AstContext.Emitter;
const NodeIndex = Ast.Node.Index;
const NodeTag = Ast.Node.Tag;
const OptNode = Ast.Node.OptionalIndex;
const TokenTag = std.zig.Token.Tag;

/// Control-flow descriptor validation error set (`errors.DescriptorError`).
pub const Error = errors.DescriptorError;

/// A single capture binding inside `|...|`, such as `item` or `*item`.
///
/// Used for `if` and `while` payload captures and each entry of a `for` loop's
/// capture list. Error captures after `else` never allow `*` and therefore use
/// plain `?[]const u8` fields instead of `Capture`.
pub const Capture = struct {
    /// Complete identifier spelling (or `_`); copied without validation or escaping.
    name: []const u8,
    /// When `true`, emit `*name` for a pointer capture.
    by_pointer: bool = false,
};

/// A statement-position branch body for `If`, `For`, `While`, `Switch`,
/// `comptime`, `defer`, or `errdefer`.
///
/// Branch termination follows Zig's grammar: `.block` ends with `}` and adds no
/// `;`; `.statement` omits `;` before an `else` clause or inside `switch`
/// prongs, emits `;` for non-block expressions inside `defer`/`errdefer`/
/// `comptime`/unbraced single branches (including `defer switch (...) { ... };`),
/// and follows block-level termination in `else` branches.
///
/// Local `.declaration`, `.@"defer"`, and `.@"errdefer"` statements are rejected
/// in all branches (forbidden by Zig; wrap them in `.block`). Unbraced `.@"if"`,
/// `.@"for"`, `.@"while"`, and `.@"comptime"` statements are permitted in `else`
/// branches (`ElseBranch.body` and `For.else_body`, supporting `else if` chains),
/// while `zast` deliberately rejects them directly in `then_body`, loop `body`,
/// `comptime`/`defer`/`errdefer`, or `switch` prong bodies (wrap them in `.block`,
/// or use an expression such as `Expression.@"switch"`).
pub const Body = union(enum) {
    /// A braced `{ ... }` statement block; never terminated by a trailing `;`.
    block: Block,
    /// A single borrowed statement (expression—including `return`, `break`,
    /// `continue`, nested `block`, or `switch`—assignment, or—in `else` branches
    /// only—nested control flow).
    statement: *const Block.Statement,
};

/// Optional `else [|err|] body` branch for statement-position `If` and `While`.
pub const ElseBranch = struct {
    /// Optional error capture identifier `|name|` after `else` (never by pointer).
    capture: ?[]const u8 = null,
    /// Fallback branch; permits nested control-flow statements (`else if`,
    /// `else for`, `else while`, `else switch` via `.expression`) but not local
    /// declarations.
    body: Body,
};

/// The clause inside a `while` loop's `: (...)` continue header.
///
/// Zig parses `: (...)` with `parseAssignExpr`, accepting either an ordinary
/// expression (such as a function call or block expression) or an assignment
/// (such as `index = index + 1`).
pub const ContinueExpression = union(enum) {
    /// An ordinary expression inside `: (...)`, emitted at `Precedence.lowest`.
    expression: Expression,
    /// A plain or compound assignment `target [op]= value` inside `: (...)`, with no `;`.
    assignment: Block.Assignment,
};

/// Value-producing conditional `if (condition) |val| then_expression else |err| else_expression`.
///
/// Attached through `Expression.@"if"`. Both branches are required; use `If`
/// inside `Block.Statement` for statement-position conditionals. Emits at
/// `Expression.Precedence.control_flow` (below `.bool_or`), grouping
/// automatically inside binary/unary operators, suffix chains, assignment
/// targets, and `TypeExpr` slots while leaving top-level initializers,
/// assignment values, and `else if` chains ungrouped.
pub const IfExpression = struct {
    /// Boolean, optional, or error-union condition expression inside `(...)`.
    condition: *const Expression,
    /// Optional payload capture `|name|` or `|*name|` after `)`.
    payload_capture: ?Capture = null,
    /// Value expression evaluated when the condition holds. Nested value `if`
    /// expressions in this slot are grouped automatically.
    then_expression: *const Expression,
    /// Optional error capture identifier `|name|` after `else` (never by pointer).
    else_capture: ?[]const u8 = null,
    /// Value expression evaluated when the condition is false, `null`, or an error.
    /// Nested value `if` expressions emit directly as `else if`.
    else_expression: *const Expression,
};

/// Statement-position conditional `if (condition) |val| then_body [else |err| else_body]`.
///
/// Emits `.if_simple` when `else_branch == null` and `.@"if"` (with `Ast.Node.If`)
/// when `else_branch` is present. Chain `else if` by setting `else_branch` to
/// `.{ .body = .{ .statement = &.{ .@"if" = next_if } } }`.
pub const If = struct {
    /// Boolean, optional, or error-union condition expression inside `(...)`.
    condition: *const Expression,
    /// Optional payload capture `|name|` or `|*name|` after `)`.
    payload_capture: ?Capture = null,
    /// Branch executed when the condition holds; unbraced control flow and
    /// local declarations are rejected.
    then_body: Body,
    /// Optional fallback `else [|err|] body` branch.
    else_branch: ?ElseBranch = null,
};

/// Generic operand representing either a single expression or a range.
///
/// Instantiated with `open_end = true` for `ForInput` (optional upper bound for
/// `start..[end]` ranges) and `open_end = false` for `SwitchCaseItem` (required
/// inclusive upper bound for `start...end` ranges).
pub fn RangeItem(comptime open_end: bool) type {
    return union(enum) {
        /// A single value expression (slice/array/tuple in `for`, or match value in `switch`).
        expression: Expression,
        /// A range (`start..[end]` for `for`, or inclusive `start...end` for `switch`).
        range: if (open_end) struct {
            /// Inclusive lower bound before `..`, emitted at `Precedence.lowest`.
            start: Expression,
            /// Optional exclusive upper bound after `..`; `null` emits `start..`.
            /// Dot-leading bounds are grouped automatically so `..` and `.` never
            /// render as `...`.
            end: ?Expression = null,
        } else struct {
            /// Inclusive lower bound before `...`.
            start: Expression,
            /// Inclusive upper bound after `...`.
            end: Expression,
        },
    };
}

/// One operand inside a `for (...)` input list: an expression or a `start..[end]` range.
///
/// Ranges (`0..8`, `0..`) are dedicated `for`-loop input syntax (`.for_range`),
/// not general Zig value expressions.
pub const ForInput = RangeItem(true);

/// Statement-position `[label:] [inline] for (inputs...) |captures...| body [else else_body]`.
///
/// Emits `.for_simple` for a single input without `else`, and `.@"for"` (with
/// bit-packed `Ast.Node.For` and pre-reserved contiguous `extra_data` slots
/// `[inputs..., body, (else_body)]`) for multiple inputs or an `else` branch.
pub const For = struct {
    /// Optional loop label (`label: [inline] for ...`) without trailing `:`.
    label: ?[]const u8 = null,
    /// When `true`, emit `inline` immediately before `for`.
    is_inline: bool = false,
    /// Non-empty borrowed slice of loop inputs (`inputs.len >= 1`).
    inputs: []const ForInput,
    /// Borrowed capture bindings; `captures.len` must equal `inputs.len`.
    captures: []const Capture,
    /// Loop body; unbraced control flow and local declarations are rejected.
    body: Body,
    /// Optional fallback branch executed when the loop completes without `break`.
    /// Zig `for ... else` has no error capture.
    else_body: ?Body = null,
};

/// Statement `[label:] [inline] while (cond) [|val|] [: (cont)] body [else [|err|] else_body]`.
///
/// Emits `.while_simple` (no continue clause or `else`), `.while_cont` (with
/// `Ast.Node.WhileCont` when only `continue_expression` is set), or `.@"while"`
/// (with `Ast.Node.While` whenever `else_branch` is present).
pub const While = struct {
    /// Optional loop label (`label: [inline] while ...`) without trailing `:`.
    label: ?[]const u8 = null,
    /// When `true`, emit `inline` immediately before `while`.
    is_inline: bool = false,
    /// Boolean, optional, or error-union loop condition expression inside `(...)`.
    condition: *const Expression,
    /// Optional payload capture `|name|` or `|*name|` after `)`.
    payload_capture: ?Capture = null,
    /// Optional `: (...)` continue expression or assignment evaluated after each iteration.
    continue_expression: ?*const ContinueExpression = null,
    /// Loop body; unbraced control flow and local declarations are rejected.
    body: Body,
    /// Optional fallback `else [|err|] body` branch.
    else_branch: ?ElseBranch = null,
};

/// One item in a `switch` prong header: a value expression or inclusive `start...end` range.
pub const SwitchCaseItem = RangeItem(false);

/// One prong inside a `switch` (`[inline] items... => [|[*]val|] body` or `[inline] else => ...`).
///
/// `items == null` emits `else`; a non-null empty slice `&.{}` returns
/// `error.InvalidSwitchProng`.
pub const SwitchProng = struct {
    /// Emit `inline` before `else` or the case items.
    is_inline: bool = false,
    /// Ordered match expressions/ranges, or `null` to emit `else`.
    items: ?[]const SwitchCaseItem = null,
    /// Optional payload capture `|name|` or `|*name|` after `=>`.
    capture: ?Capture = null,
    /// Prong target (`{ ... }` block or single statement emitted without `;`).
    body: Body,
};

/// Expression- or statement-position `[label:] switch (condition) { prongs... }`.
///
/// Emits `.switch_comma` when `trailing_comma` is `true` and `prongs.len != 0`,
/// and `.@"switch"` otherwise. Following Zig `0.17.0`'s parser, `main_token` is
/// the label identifier when labeled and `.keyword_switch` when unlabeled.
pub const Switch = struct {
    /// Optional switch label (`label: switch (cond) { ... }`) without trailing `:`.
    label: ?[]const u8 = null,
    /// Switched discriminant expression inside `(...)`.
    condition: *const Expression,
    /// Ordered switch prongs (empty emits `switch (cond) {}`).
    prongs: []const SwitchProng,
    /// Emit a comma after the final prong when `prongs.len != 0`.
    trailing_comma: bool = true,
};

/// Emit any control-flow descriptor (`IfExpression`, `If`, `For`, `While`, `Switch`,
/// `ContinueExpression`, `ForInput`, `SwitchCaseItem`, or `SwitchProng`)
/// and return its node index.
///
/// ### Errors
///
/// Validates structural preconditions (`DescriptorError`) before writing syntax.
/// Allocation, context, and child validation errors propagate and may leave partial output.
pub fn emit(item: anytype, out: Emitter) errors.EmitError!NodeIndex {
    return switch (@TypeOf(item)) {
        IfExpression, If, While => emitConditional(item, out),
        For => emitFor(item, out),
        Switch => emitSwitch(item, out),
        ContinueExpression => switch (item) {
            .expression => |expr| expr_mod.emit(expr, out),
            .assignment => |assign| assign.emit(out),
        },
        ForInput, SwitchCaseItem => emitRangeItem(item, out),
        SwitchProng => emitSwitchProng(item, out),
        else => @compileError("unsupported ControlFlow.emit type: " ++ @typeName(@TypeOf(item))),
    };
}

/// Package-internal helper shared with `Block` for emitting a `Body` under `mode`.
pub fn emitBody(body: Body, out: Emitter, mode: Block.StatementMode) errors.EmitError!NodeIndex {
    return switch (body) {
        .block => |block| block.emit(out),
        .statement => |stmt| stmt.emit(out, mode),
    };
}

fn emitFor(self: For, out: Emitter) errors.EmitError!NodeIndex {
    const fast = descriptor_check.fast_sink;
    try descriptor_check.forHeader(self.inputs.len, self.captures.len, fast);
    try descriptor_check.controlBranches("for", "body", self.body, self.else_body, fast);

    const has_else = self.else_body != null;
    const uses_full = self.inputs.len > 1 or has_else;
    // Pre-reserve contiguous [inputs..., body, (else_body)] before child emission.
    const total = self.inputs.len + 1 + @intFromBool(has_else);
    var children = try ChildNodes.init(out, total, if (uses_full) 0 else 2);

    try emitLoopPrefix(out, self.label, self.is_inline);
    const for_tok = try out.token(.keyword_for, null);
    try out.syntax(.l_paren);
    try children.appendCommaSeparated(out, self.inputs, emit);
    try out.syntax(.r_paren);
    try out.captures(self.captures);

    const body_node, const else_node = try emitBranches(out, self.body, self.else_body, null);
    children.appendAssumeCapacity(out, body_node);
    if (else_node) |fallback| children.appendAssumeCapacity(out, fallback);

    if (!uses_full) return out.addNode(.for_simple, for_tok, .{ .node_and_node = .{
        children.inline_nodes[0].unwrap().?, children.inline_nodes[1].unwrap().?,
    } });
    return out.addNode(.@"for", for_tok, .{ .@"for" = .{
        children.range.start, .{ .inputs = @intCast(self.inputs.len), .has_else = has_else },
    } });
}

fn emitSwitchProng(prong: SwitchProng, out: Emitter) errors.EmitError!NodeIndex {
    const count = if (prong.items) |items| items.len else 0;
    var nodes = try ChildNodes.init(out, count, 1);
    if (prong.is_inline) try out.syntax(.keyword_inline);
    if (prong.items) |items|
        try nodes.appendCommaSeparated(out, items, emit)
    else
        try out.syntax(.keyword_else);
    const arrow = try out.token(.equal_angle_bracket_right, null);
    try out.optCapture(prong.capture);
    const target = try emitBody(prong.body, out, .unterminated);
    const inline_tag: NodeTag = if (prong.is_inline) .switch_case_inline_one else .switch_case_one;
    const extra_tag: NodeTag = if (prong.is_inline) .switch_case_inline else .switch_case;
    return nodes.finish(out, arrow, inline_tag, extra_tag, .{ .trailing = target });
}

fn emitSwitch(self: Switch, out: Emitter) errors.EmitError!NodeIndex {
    try descriptor_check.switchProngs(self.prongs, descriptor_check.fast_sink);
    var nodes = try ChildNodes.init(out, self.prongs.len, 0);
    const label_tok = try out.optLabel(self.label);
    const tok, const cond = try emitConditionHeader(out, .keyword_switch, self.condition.*, null);
    try out.syntax(.l_brace);
    try nodes.appendCommaSeparated(out, self.prongs, emit);
    const trailing = self.trailing_comma and self.prongs.len != 0;
    if (trailing) try out.syntax(.comma);
    try out.syntax(.r_brace);
    const range_idx = try nodes.appendRange(out);
    const tag: NodeTag = if (trailing) .switch_comma else .@"switch";
    return out.addNode(tag, label_tok orelse tok, .{ .node_and_extra = .{ cond, range_idx } });
}

fn emitConditional(stmt: anytype, out: Emitter) errors.EmitError!NodeIndex {
    const is_expr = @TypeOf(stmt) == IfExpression;
    const is_while = @TypeOf(stmt) == While;
    const branch: ?ElseBranch = if (is_expr) null else stmt.else_branch;
    const else_body: ?Body = if (branch) |else_item| else_item.body else null;
    const else_cap: ?[]const u8 = if (is_expr) stmt.else_capture else if (branch) |else_item|
        else_item.capture
    else
        null;
    if (!is_expr) {
        const body = if (is_while) stmt.body else stmt.then_body;
        const fast = descriptor_check.fast_sink;
        if (is_while) {
            try descriptor_check.controlBranches("while", "body", body, else_body, fast);
            try emitLoopPrefix(out, stmt.label, stmt.is_inline);
        } else try descriptor_check.controlBranches("if", "then_body", body, else_body, fast);
    }
    const keyword, const cond = try emitConditionHeader(
        out,
        if (is_while) .keyword_while else .keyword_if,
        stmt.condition.*,
        stmt.payload_capture,
    );
    const cont: OptNode = if (is_while and stmt.continue_expression != null) cont_blk: {
        try out.syntaxList(&.{ .colon, .l_paren });
        const node = try emit(stmt.continue_expression.?.*, out);
        try out.syntax(.r_paren);
        break :cont_blk node.toOptional();
    } else .none;
    const then_node, const else_node: ?NodeIndex = if (is_expr) expr_blk: {
        const then_expr = try expr_mod.emitAtPrecedence(stmt.then_expression.*, out, .bool_or);
        try out.syntax(.keyword_else);
        try out.optCapture(else_cap);
        break :expr_blk .{ then_expr, try expr_mod.emit(stmt.else_expression.*, out) };
    } else try emitBranches(out, if (is_while) stmt.body else stmt.then_body, else_body, else_cap);
    const else_opt: OptNode = .fromOptional(else_node);
    if (else_opt == .none and cont == .none) {
        const tag: NodeTag = if (is_while) .while_simple else .if_simple;
        return out.addNode(tag, keyword, .{ .node_and_node = .{ cond, then_node } });
    }
    const words: [3]u32 = @bitCast([3]OptNode{ cont, then_node.toOptional(), else_opt });
    const slice = words[@intFromBool(!is_while)..if (else_opt != .none) 3 else 2];
    const tag: NodeTag = if (!is_while) .@"if" else if (else_opt != .none)
        .@"while"
    else
        .while_cont;
    return out.addNode(tag, keyword, .{ .node_and_extra = .{ cond, try out.addExtra(slice) } });
}

fn emitRangeItem(item: anytype, out: Emitter) errors.EmitError!NodeIndex {
    const is_for = @TypeOf(item) == ForInput;
    const range = switch (item) {
        .expression => |expr| return expr_mod.emit(expr, out),
        .range => |rng| rng,
    };
    const start = try expr_mod.emit(range.start, out);
    const dots = try out.token(if (is_for) .ellipsis2 else .ellipsis3, null);
    if (!is_for) return out.addNode(.switch_range, dots, .{
        .node_and_node = .{ start, try expr_mod.emit(range.end, out) },
    });
    const end = try expr_mod.emitRangeBound(range.end, out);
    return out.addNode(.for_range, dots, .{ .node_and_opt_node = .{ start, end } });
}

fn emitLoopPrefix(out: Emitter, label: ?[]const u8, is_inline: bool) errors.EmitError!void {
    _ = try out.optLabel(label);
    if (is_inline) try out.syntax(.keyword_inline);
}

fn emitBranches(
    out: Emitter,
    body: Body,
    else_body: ?Body,
    else_cap: ?[]const u8,
) errors.EmitError!struct { NodeIndex, ?NodeIndex } {
    const mode: Block.StatementMode = if (else_body != null) .unterminated else .single_branch;
    const body_node = try emitBody(body, out, mode);
    const fallback = else_body orelse return .{ body_node, null };
    try out.syntax(.keyword_else);
    try out.optCapture(else_cap);
    return .{ body_node, try emitBody(fallback, out, .block_statement) };
}

fn emitConditionHeader(
    out: Emitter,
    keyword: TokenTag,
    condition: Expression,
    payload_capture: ?Capture,
) errors.EmitError!struct { Ast.TokenIndex, NodeIndex } {
    const tok = try out.token(keyword, null);
    try out.syntax(.l_paren);
    const cond = try expr_mod.emit(condition, out);
    try out.syntax(.r_paren);
    try out.optCapture(payload_capture);
    return .{ tok, cond };
}
