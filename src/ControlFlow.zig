//! Borrowed control-flow descriptions for `if`, `for`, `inline for`, `while`,
//! `inline while`, and `switch` statements (with optional labels on loops and
//! `switch`), plus value-producing `if` and `switch` expressions.
//!
//! Statement forms attach through `Block.Statement` (`.@"if"`, `.@"for"`,
//! `.@"while"`, `.@"switch"`). Value-producing forms attach through
//! `Expression.@"if"` (`IfExpression`) and `Expression.@"switch"` (`Switch`).
//! Emit any construct directly via `ControlFlow.emit(item, allocator, context)`.
//!
//! ## Ownership and errors
//!
//! Descriptions borrow their strings, slices, and child descriptions until
//! emission ends; no descriptor here stores an allocator or needs `deinit`.
//! Keep borrowed inputs alive and acyclic until emission returns.
//!
//! Structural preconditions (`ControlFlowError`: empty `for` inputs, capture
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
//! const slot: Expression = .{ .array_access = .{ .base = &out, .index = &idx } };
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
//! const body_node = try (Block{ .statements = &statements }).emit(allocator, &context);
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
const expression_module = @import("Expression.zig");
const Expression = expression_module.Expression;
const Ast = std.zig.Ast;
const Token = std.zig.Token;

/// Control-flow descriptor validation error set (`errors.ControlFlowError`).
pub const Error = errors.ControlFlowError;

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
/// `.@"for"`, `.@"while"`, `.@"switch"`, and `.@"comptime"` statements are
/// permitted in `else_body` (supporting `else if` / `else switch` chains), while
/// `zast` deliberately rejects them directly in `then_body`, loop `body`,
/// `comptime`/`defer`/`errdefer`, or `switch` prong bodies (wrap them in `.block`,
/// or use an expression such as `Expression.@"switch"`).
pub const Body = union(enum) {
    /// A braced `{ ... }` statement block; never terminated by a trailing `;`.
    block: Block,
    /// A single borrowed statement (expression, assignment, `return`, `break`,
    /// `continue`, nested block, or—in `else_body` only—nested control flow).
    statement: *const Block.Statement,
};

/// Optional `else [|err|] body` branch for statement-position `If` and `While`.
pub const ElseBranch = struct {
    /// Optional error capture identifier `|name|` after `else` (never by pointer).
    capture: ?[]const u8 = null,
    /// Fallback branch; permits nested control-flow statements (`else if`,
    /// `else for`, `else while`, `else switch`) but not local declarations.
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

/// One operand inside a `for (...)` input list: an expression or a `start..[end]` range.
///
/// Ranges (`0..8`, `0..`) are dedicated `for`-loop input syntax (`.for_range`),
/// not general Zig value expressions.
pub const ForInput = union(enum) {
    /// A slice, array, or tuple expression iterated by the loop.
    expression: Expression,
    /// A bounded (`start..end`) or open (`start..`) integer range.
    range: struct {
        /// Inclusive lower bound before `..`, emitted at `Precedence.lowest`.
        start: Expression,
        /// Optional exclusive upper bound after `..`; `null` emits `start..`.
        /// Dot-leading bounds are grouped automatically so `..` and `.` never
        /// render as `...`.
        end: ?Expression = null,
    },
};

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
pub const SwitchCaseItem = union(enum) {
    /// A single match expression such as `0` or `.add`.
    expression: Expression,
    /// An inclusive range `start...end` (`.switch_range` with `.ellipsis3`).
    range: struct {
        /// Inclusive lower bound before `...`.
        start: Expression,
        /// Inclusive upper bound after `...`.
        end: Expression,
    },
};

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
/// or internal `ContinueExpression`, `ForInput`, `SwitchCaseItem`, `SwitchProng`)
/// and return its node index.
///
/// ### Errors
///
/// Validates structural preconditions (`ControlFlowError`) before writing syntax.
/// Allocation, context, and child validation errors propagate and may leave partial output.
pub fn emit(
    item: anytype,
    allocator: std.mem.Allocator,
    context: *AstContext,
) anyerror!Ast.Node.Index {
    const out = context.emitter(allocator);
    return switch (@TypeOf(item)) {
        IfExpression, If, While => emitConditional(item, out),
        For => emitFor(item, out),
        Switch => emitSwitch(item, out),
        ContinueExpression => switch (item) {
            inline else => |payload| payload.emit(allocator, context),
        },
        ForInput => emitRangeItem(item, out, .ellipsis2, .for_range, true),
        SwitchCaseItem => emitRangeItem(item, out, .ellipsis3, .switch_range, false),
        SwitchProng => emitSwitchProng(item, out),
        else => @compileError("unsupported ControlFlow.emit type: " ++ @typeName(@TypeOf(item))),
    };
}

/// Package-internal helper shared with `Block` for emitting a `Body` under `mode`.
pub fn emitBody(
    body: Body,
    out: AstContext.Emitter,
    mode: Block.StatementMode,
) anyerror!Ast.Node.Index {
    return switch (body) {
        .block => |block| block.emit(out.allocator, out.context),
        .statement => |stmt| stmt.emitWithMode(out.allocator, out.context, mode),
    };
}

fn emitFor(self: For, out: AstContext.Emitter) anyerror!Ast.Node.Index {
    const fast = descriptor_check.fast_sink;
    try descriptor_check.forHeader(self.inputs.len, self.captures.len, fast);
    try descriptor_check.controlBranches("for", "body", self.body, self.else_body, fast);

    const has_else = self.else_body != null;
    const uses_full = self.inputs.len > 1 or has_else;
    // Pre-reserve contiguous [inputs..., body, (else_body)] before child emission.
    var children = try ChildNodes.init(
        out.allocator,
        out.context,
        self.inputs.len + 1 + @intFromBool(has_else),
        if (uses_full) 0 else 2,
    );

    try emitLoopPrefix(out, self.label, self.is_inline);
    const for_token = try out.token(.keyword_for, null);
    try out.syntax(.l_paren);
    try children.appendCommaSeparated(out, self.inputs, emit);
    try out.syntax(.r_paren);
    try out.captures(self.captures);

    const body_node, const else_node = try emitBranches(out, self.body, self.else_body, null);
    children.appendAssumeCapacity(out.context, body_node);
    if (else_node) |fallback| children.appendAssumeCapacity(out.context, fallback);

    if (!uses_full) return out.addNode(.for_simple, for_token, .{
        .node_and_node = .{
            children.inline_nodes[0].unwrap().?,
            children.inline_nodes[1].unwrap().?,
        },
    });
    return out.addNode(.@"for", for_token, .{
        .@"for" = .{
            children.range.start,
            .{ .inputs = @intCast(self.inputs.len), .has_else = has_else },
        },
    });
}

fn emitSwitchProng(prong: SwitchProng, out: AstContext.Emitter) anyerror!Ast.Node.Index {
    const item_count = if (prong.items) |items| items.len else 0;
    var item_nodes = try ChildNodes.init(out.allocator, out.context, item_count, 1);
    if (prong.is_inline) try out.syntax(.keyword_inline);
    if (prong.items) |items|
        try item_nodes.appendCommaSeparated(out, items, emit)
    else
        try out.syntax(.keyword_else);
    const arrow = try out.token(.equal_angle_bracket_right, null);
    try out.optCapture(prong.capture);
    const target = try emitBody(prong.body, out, .unterminated);
    if (!item_nodes.uses_extra) {
        const tag: Ast.Node.Tag =
            if (prong.is_inline) .switch_case_inline_one else .switch_case_one;
        return out.addNode(tag, arrow, .{
            .opt_node_and_node = .{ item_nodes.inline_nodes[0], target },
        });
    }
    const range = try item_nodes.appendRange(out.allocator, out.context);
    const tag: Ast.Node.Tag = if (prong.is_inline) .switch_case_inline else .switch_case;
    return out.addNode(tag, arrow, .{ .extra_and_node = .{ range, target } });
}

fn emitSwitch(self: Switch, out: AstContext.Emitter) anyerror!Ast.Node.Index {
    for (self.prongs) |prong| try descriptor_check.switchProng(prong, descriptor_check.fast_sink);
    var prong_nodes = try ChildNodes.init(out.allocator, out.context, self.prongs.len, 0);
    const label_token = try out.optLabel(self.label);
    const keyword_token, const cond_node = try emitConditionHeader(
        out,
        .keyword_switch,
        self.condition.*,
        null,
    );
    try out.syntax(.l_brace);
    try prong_nodes.appendCommaSeparated(out, self.prongs, emit);
    const trailing = self.trailing_comma and self.prongs.len != 0;
    if (trailing) try out.syntax(.comma);
    try out.syntax(.r_brace);
    const range_index = try prong_nodes.appendRange(out.allocator, out.context);
    return out.addNode(
        if (trailing) .switch_comma else .@"switch",
        label_token orelse keyword_token,
        .{ .node_and_extra = .{ cond_node, range_index } },
    );
}

fn emitConditional(stmt: anytype, out: AstContext.Emitter) anyerror!Ast.Node.Index {
    const is_expr = @TypeOf(stmt) == IfExpression;
    const is_while = @TypeOf(stmt) == While;
    const else_body: ?Body = if (!is_expr and stmt.else_branch != null)
        stmt.else_branch.?.body
    else
        null;
    const else_capture: ?[]const u8 = if (is_expr)
        stmt.else_capture
    else if (stmt.else_branch) |branch|
        branch.capture
    else
        null;
    if (!is_expr) {
        const body = if (is_while) stmt.body else stmt.then_body;
        try descriptor_check.controlBranches(
            if (is_while) "while" else "if",
            if (is_while) "body" else "then_body",
            body,
            else_body,
            descriptor_check.fast_sink,
        );
        if (is_while) try emitLoopPrefix(out, stmt.label, stmt.is_inline);
    }
    const keyword, const cond = try emitConditionHeader(
        out,
        if (is_while) .keyword_while else .keyword_if,
        stmt.condition.*,
        stmt.payload_capture,
    );
    if (is_expr) {
        const then_node = try expression_module.emitAtPrecedence(
            stmt.then_expression.*,
            out.allocator,
            out.context,
            .bool_or,
        );
        try emitElseHeader(out, else_capture);
        const else_node = try stmt.else_expression.emit(out.allocator, out.context);
        const data: Ast.Node.If = .{ .then_expr = then_node, .else_expr = else_node };
        return out.addNodeWithExtra(.@"if", keyword, cond, data, .node_and_extra);
    }
    const cont: Ast.Node.OptionalIndex = if (is_while)
        if (stmt.continue_expression) |clause| cont_blk: {
            try out.syntax(.colon);
            try out.syntax(.l_paren);
            const node = try emit(clause.*, out.allocator, out.context);
            try out.syntax(.r_paren);
            break :cont_blk node.toOptional();
        } else .none
    else
        .none;
    const body = if (is_while) stmt.body else stmt.then_body;
    const body_node, const else_node = try emitBranches(out, body, else_body, else_capture);
    if (else_node) |fallback| {
        if (is_while) return out.addNodeWithExtra(.@"while", keyword, cond, Ast.Node.While{
            .cont_expr = cont,
            .then_expr = body_node,
            .else_expr = fallback,
        }, .node_and_extra);
        return out.addNodeWithExtra(.@"if", keyword, cond, Ast.Node.If{
            .then_expr = body_node,
            .else_expr = fallback,
        }, .node_and_extra);
    }
    if (is_while and cont != .none) {
        return out.addNodeWithExtra(.while_cont, keyword, cond, Ast.Node.WhileCont{
            .cont_expr = cont.unwrap().?,
            .then_expr = body_node,
        }, .node_and_extra);
    }
    return out.addNode(if (is_while) .while_simple else .if_simple, keyword, .{
        .node_and_node = .{ cond, body_node },
    });
}

fn emitRangeItem(
    item: anytype,
    emitter: AstContext.Emitter,
    comptime dot_tag: Token.Tag,
    comptime range_tag: Ast.Node.Tag,
    comptime open_end: bool,
) anyerror!Ast.Node.Index {
    return switch (item) {
        .expression => |expr| expr.emit(emitter.allocator, emitter.context),
        .range => |range| {
            const start_node = try range.start.emit(emitter.allocator, emitter.context);
            const ellipsis_token = try emitter.token(dot_tag, null);
            if (open_end) {
                const end_node: Ast.Node.OptionalIndex = if (range.end) |end|
                    (try expression_module.emitRangeBound(
                        end,
                        emitter.allocator,
                        emitter.context,
                    )).toOptional()
                else
                    .none;
                return emitter.addNode(range_tag, ellipsis_token, .{
                    .node_and_opt_node = .{ start_node, end_node },
                });
            }
            const end_node = try range.end.emit(emitter.allocator, emitter.context);
            return emitter.addNode(range_tag, ellipsis_token, .{
                .node_and_node = .{ start_node, end_node },
            });
        },
    };
}

fn emitLoopPrefix(
    emitter: AstContext.Emitter,
    label: ?[]const u8,
    is_inline: bool,
) anyerror!void {
    _ = try emitter.optLabel(label);
    if (is_inline) try emitter.syntax(.keyword_inline);
}

fn emitBranches(
    emitter: AstContext.Emitter,
    body: Body,
    else_body: ?Body,
    else_capture: ?[]const u8,
) anyerror!struct { Ast.Node.Index, ?Ast.Node.Index } {
    const body_node = try emitBody(
        body,
        emitter,
        if (else_body != null) .unterminated else .single_branch,
    );
    if (else_body) |fallback| {
        try emitElseHeader(emitter, else_capture);
        return .{ body_node, try emitBody(fallback, emitter, .block_statement) };
    }
    return .{ body_node, null };
}

fn emitConditionHeader(
    emitter: AstContext.Emitter,
    keyword: Token.Tag,
    condition: Expression,
    payload_capture: ?Capture,
) anyerror!struct { Ast.TokenIndex, Ast.Node.Index } {
    const keyword_token = try emitter.token(keyword, null);
    try emitter.syntax(.l_paren);
    const condition_node = try condition.emit(emitter.allocator, emitter.context);
    try emitter.syntax(.r_paren);
    try emitter.optCapture(payload_capture);
    return .{ keyword_token, condition_node };
}

fn emitElseHeader(emitter: AstContext.Emitter, else_capture: ?[]const u8) anyerror!void {
    try emitter.syntax(.keyword_else);
    try emitter.optCapture(else_capture);
}
