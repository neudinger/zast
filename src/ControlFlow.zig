//! Borrowed control-flow descriptions for `if`, `for`, `inline for`, `while`,
//! and `inline while` statements, plus value-producing `if` expressions.
//!
//! Statement forms attach through `Block.Statement` (`.@"if"`, `.@"for"`,
//! `.@"while"`) and report whether their final branch ended with `;` so
//! `Block.emit` selects `.block*_semicolon` accurately. Value-producing
//! conditionals attach through `Expression.@"if"` (`IfExpression`) and require
//! both branches.
//!
//! Labels, `switch`, `defer`, `errdefer`, and compound assignments are not
//! represented here.
//!
//! ## Ownership and errors
//!
//! Descriptions borrow their strings, slices, and child descriptions until
//! emission ends; no descriptor here stores an allocator or needs `deinit`.
//! Keep borrowed inputs alive and acyclic until emission returns.
//!
//! Structural preconditions (`ControlFlowError`: empty `for` inputs, capture
//! count mismatch, `else_capture` without `else_body`, or forbidden branch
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

/// A statement-position branch body for `If`, `For`, or `While`.
///
/// Branch termination follows Zig's grammar: `.block` ends with `}` and adds no
/// `;`; `.statement` omits `;` before an `else` clause and emits normal
/// statement termination otherwise.
///
/// Local `.declaration` statements are rejected in all branches (forbidden by
/// Zig; wrap them in `.block`). Unbraced `.@"if"`, `.@"for"`, and `.@"while"`
/// statements are permitted in `else_body` (supporting `else if` chains), while
/// `zast` deliberately rejects them directly in `then_body` / loop `body` to
/// avoid dangling-`else` ambiguity and non-block termination pitfalls (wrap
/// them in `.block`).
pub const Body = union(enum) {
    /// A braced `{ ... }` statement block; never terminated by a trailing `;`.
    block: Block,
    /// A single borrowed statement (expression, assignment, `return`, `break`,
    /// `continue`, nested block, or—in `else_body` only—nested control flow).
    statement: *const Block.Statement,

    fn validate(body: Body, allow_control_flow: bool) Error!void {
        switch (body) {
            .block => {},
            .statement => |statement| switch (statement.*) {
                .declaration => return error.InvalidBranchStatement,
                .@"if", .@"for", .@"while" => if (!allow_control_flow) {
                    return error.InvalidBranchStatement;
                },
                else => {},
            },
        }
    }

    fn emitBranch(
        body: Body,
        allocator: std.mem.Allocator,
        context: *AstContext,
        terminate: bool,
    ) anyerror!Block.StatementEmitResult {
        return switch (body) {
            .block => |block| .{
                .node = try block.emit(allocator, context),
                .ends_with_semicolon = false,
            },
            .statement => |statement| statement.emitInternal(allocator, context, terminate),
        };
    }

    fn emitElse(
        else_body: Body,
        allocator: std.mem.Allocator,
        context: *AstContext,
        else_capture: ?[]const u8,
    ) anyerror!Block.StatementEmitResult {
        try emitElseHeader(allocator, context, else_capture);
        return else_body.emitBranch(allocator, context, true);
    }
};

/// The clause inside a `while` loop's `: (...)` continue header.
///
/// Zig parses `: (...)` with `parseAssignExpr`, accepting either an ordinary
/// expression (such as a function call or block expression) or an assignment
/// (such as `index = index + 1`).
pub const ContinueExpression = union(enum) {
    /// An ordinary expression inside `: (...)`, emitted at `Precedence.lowest`.
    expression: Expression,
    /// A simple assignment `target = value` inside `: (...)`, with no trailing `;`.
    assignment: Block.Assignment,

    /// Emit the continue clause without surrounding `: (...)` tokens and return its node.
    ///
    /// ### Errors
    ///
    /// Propagates allocation, context, and child validation errors; may leave partial output.
    pub fn emit(
        clause: ContinueExpression,
        allocator: std.mem.Allocator,
        context: *AstContext,
    ) anyerror!Ast.Node.Index {
        return switch (clause) {
            // expression, assignment
            inline else => |payload| payload.emit(allocator, context),
        };
    }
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

    /// Emit this value conditional and return its `.@"if"` node without a trailing `;`.
    ///
    /// ### Errors
    ///
    /// Propagates allocation, context, and child validation errors; may leave partial output.
    pub fn emit(
        self: IfExpression,
        allocator: std.mem.Allocator,
        context: *AstContext,
    ) anyerror!Ast.Node.Index {
        const header = try emitConditionHeader(
            allocator,
            context,
            .keyword_if,
            self.condition.*,
            self.payload_capture,
        );
        const then_node = try expression_module.emitAtPrecedence(
            self.then_expression.*,
            allocator,
            context,
            .bool_or,
        );
        try emitElseHeader(allocator, context, self.else_capture);
        const else_node = try self.else_expression.emit(allocator, context);
        return header.addExtraNode(allocator, context, .@"if", &.{
            @backingInt(then_node),
            @backingInt(else_node),
        });
    }
};

/// Statement-position conditional `if (condition) |val| then_body [else |err| else_body]`.
///
/// Emits `.if_simple` when `else_body == null` and `.@"if"` (with `Ast.Node.If`)
/// when `else_body` is present. Chain `else if` by setting `else_body` to
/// `.{ .statement = &.{ .@"if" = next_if } }`.
pub const If = struct {
    /// Boolean, optional, or error-union condition expression inside `(...)`.
    condition: *const Expression,
    /// Optional payload capture `|name|` or `|*name|` after `)`.
    payload_capture: ?Capture = null,
    /// Branch executed when the condition holds; unbraced control flow and
    /// local declarations are rejected.
    then_body: Body,
    /// Optional error capture identifier `|name|` after `else` (never by pointer).
    /// Must be `null` when `else_body == null`.
    else_capture: ?[]const u8 = null,
    /// Optional fallback branch after `else`; permits nested control-flow
    /// statements (`else if`, `else for`, `else while`) but not local declarations.
    else_body: ?Body = null,

    /// Validate structural preconditions, emit the `if` statement, and report termination.
    ///
    /// ### Errors
    ///
    /// Returns `error.UnexpectedElseCapture` if `else_capture != null` when
    /// `else_body == null`, or `error.InvalidBranchStatement` for disallowed
    /// branch statements, before writing any syntax for this `if`. Allocation,
    /// context, and child validation errors propagate and may leave partial output.
    pub fn emitStatement(
        self: If,
        allocator: std.mem.Allocator,
        context: *AstContext,
    ) anyerror!Block.StatementEmitResult {
        try validateBranches(self.then_body, self.else_body, self.else_capture);
        const header = try emitConditionHeader(
            allocator,
            context,
            .keyword_if,
            self.condition.*,
            self.payload_capture,
        );
        const then_res = try self.then_body.emitBranch(allocator, context, self.else_body == null);
        if (self.else_body) |else_body| {
            const else_res = try else_body.emitElse(allocator, context, self.else_capture);
            const words = [_]u32{ @backingInt(then_res.node), @backingInt(else_res.node) };
            return .{
                .node = try header.addExtraNode(allocator, context, .@"if", &words),
                .ends_with_semicolon = else_res.ends_with_semicolon,
            };
        }
        return .{
            .node = try header.addSimpleNode(allocator, context, .if_simple, then_res.node),
            .ends_with_semicolon = then_res.ends_with_semicolon,
        };
    }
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

    fn emit(
        input: ForInput,
        allocator: std.mem.Allocator,
        context: *AstContext,
    ) anyerror!Ast.Node.Index {
        return switch (input) {
            .expression => |expression| expression.emit(allocator, context),
            .range => |range| {
                const start_node = try range.start.emit(allocator, context);
                const ellipsis_token = try context.token(allocator, .ellipsis2, null);
                const end_node: Ast.Node.OptionalIndex = if (range.end) |end|
                    (try expression_module.emitRangeBound(end, allocator, context)).toOptional()
                else
                    .none;
                return context.addNode(allocator, .for_range, ellipsis_token, .{
                    .node_and_opt_node = .{ start_node, end_node },
                });
            },
        };
    }
};

/// Statement-position `[inline] for (inputs...) |captures...| body [else else_body]`.
///
/// Emits `.for_simple` for a single input without `else`, and `.@"for"` (with
/// bit-packed `Ast.Node.For` and pre-reserved contiguous `extra_data` slots
/// `[inputs..., body, (else_body)]`) for multiple inputs or an `else` branch.
pub const For = struct {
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

    /// Validate structural preconditions, emit the `for` statement, and report termination.
    ///
    /// ### Errors
    ///
    /// Returns `error.EmptyForInputs` when `inputs.len == 0`,
    /// `error.CaptureCountMismatch` when `captures.len != inputs.len`,
    /// `error.IndexOverflow` when `inputs.len > std.math.maxInt(u31)` or extra
    /// storage overflows, or `error.InvalidBranchStatement` for disallowed
    /// branch statements, before writing any tokens for this `for`. Allocation,
    /// context, and child validation errors propagate and may leave partial output.
    pub fn emitStatement(
        self: For,
        allocator: std.mem.Allocator,
        context: *AstContext,
    ) anyerror!Block.StatementEmitResult {
        if (self.inputs.len == 0) return error.EmptyForInputs;
        if (self.captures.len != self.inputs.len) return error.CaptureCountMismatch;
        if (self.inputs.len > std.math.maxInt(u31)) return error.IndexOverflow;
        try validateBranches(self.body, self.else_body, null);

        const has_else = self.else_body != null;
        const uses_full = self.inputs.len > 1 or has_else;
        // Pre-reserve contiguous [inputs..., body, (else_body)] before child emission.
        var children = try ChildNodes.init(
            allocator,
            context,
            self.inputs.len + 1 + @intFromBool(has_else),
            if (uses_full) 0 else 2,
        );

        if (self.is_inline) _ = try context.token(allocator, .keyword_inline, null);
        const for_token = try context.token(allocator, .keyword_for, null);
        _ = try context.token(allocator, .l_paren, null);
        for (self.inputs, 0..) |input, index| {
            if (index != 0) _ = try context.token(allocator, .comma, null);
            children.appendAssumeCapacity(context, try input.emit(allocator, context));
        }
        _ = try context.token(allocator, .r_paren, null);
        try emitCaptures(allocator, context, self.captures);

        const body_result = try self.body.emitBranch(allocator, context, !has_else);
        children.appendAssumeCapacity(context, body_result.node);
        var ends_with_semicolon = body_result.ends_with_semicolon;
        if (self.else_body) |else_body| {
            const else_result = try else_body.emitElse(allocator, context, null);
            children.appendAssumeCapacity(context, else_result.node);
            ends_with_semicolon = else_result.ends_with_semicolon;
        }

        const node = if (!uses_full)
            try context.addNode(allocator, .for_simple, for_token, .{
                .node_and_node = .{
                    children.inline_nodes[0].unwrap().?,
                    children.inline_nodes[1].unwrap().?,
                },
            })
        else
            try context.addNode(allocator, .@"for", for_token, .{
                .@"for" = .{
                    children.range.start,
                    .{ .inputs = @intCast(self.inputs.len), .has_else = has_else },
                },
            });
        return .{ .node = node, .ends_with_semicolon = ends_with_semicolon };
    }
};

/// Statement-position `[inline] while (cond) [|val|] [: (cont)] body [else [|err|] else_body]`.
///
/// Emits `.while_simple` (no continue clause or `else`), `.while_cont` (with
/// `Ast.Node.WhileCont` when only `continue_expression` is set), or `.@"while"`
/// (with `Ast.Node.While` whenever `else_body` is present).
pub const While = struct {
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
    /// Optional error capture identifier `|name|` after `else` (never by pointer).
    /// Must be `null` when `else_body == null`.
    else_capture: ?[]const u8 = null,
    /// Optional fallback branch executed when the loop condition becomes false, `null`, or error.
    else_body: ?Body = null,

    /// Validate structural preconditions, emit the `while` statement, and report termination.
    ///
    /// ### Errors
    ///
    /// Returns `error.UnexpectedElseCapture` if `else_capture != null` when
    /// `else_body == null`, or `error.InvalidBranchStatement` for disallowed
    /// branch statements, before writing any syntax for this `while`. Allocation,
    /// context, and child validation errors propagate and may leave partial output.
    pub fn emitStatement(
        self: While,
        allocator: std.mem.Allocator,
        context: *AstContext,
    ) anyerror!Block.StatementEmitResult {
        try validateBranches(self.body, self.else_body, self.else_capture);
        if (self.is_inline) _ = try context.token(allocator, .keyword_inline, null);
        const header = try emitConditionHeader(
            allocator,
            context,
            .keyword_while,
            self.condition.*,
            self.payload_capture,
        );
        var continue_node: Ast.Node.OptionalIndex = .none;
        if (self.continue_expression) |clause| {
            _ = try context.token(allocator, .colon, null);
            _ = try context.token(allocator, .l_paren, null);
            const clause_node = try clause.emit(allocator, context);
            _ = try context.token(allocator, .r_paren, null);
            continue_node = clause_node.toOptional();
        }

        const body_res = try self.body.emitBranch(allocator, context, self.else_body == null);
        if (self.else_body) |else_body| {
            const else_res = try else_body.emitElse(allocator, context, self.else_capture);
            const words = [_]u32{
                @backingInt(continue_node),
                @backingInt(body_res.node),
                @backingInt(else_res.node),
            };
            return .{
                .node = try header.addExtraNode(allocator, context, .@"while", &words),
                .ends_with_semicolon = else_res.ends_with_semicolon,
            };
        }
        const node = if (continue_node.unwrap()) |clause_node|
            try header.addExtraNode(allocator, context, .while_cont, &.{
                @backingInt(clause_node),
                @backingInt(body_res.node),
            })
        else
            try header.addSimpleNode(allocator, context, .while_simple, body_res.node);
        return .{ .node = node, .ends_with_semicolon = body_res.ends_with_semicolon };
    }
};

const ConditionHeader = struct {
    keyword_token: Ast.TokenIndex,
    condition_node: Ast.Node.Index,

    fn addSimpleNode(
        header: ConditionHeader,
        allocator: std.mem.Allocator,
        context: *AstContext,
        tag: Ast.Node.Tag,
        body_node: Ast.Node.Index,
    ) anyerror!Ast.Node.Index {
        return context.addNode(allocator, tag, header.keyword_token, .{
            .node_and_node = .{ header.condition_node, body_node },
        });
    }

    fn addExtraNode(
        header: ConditionHeader,
        allocator: std.mem.Allocator,
        context: *AstContext,
        tag: Ast.Node.Tag,
        extra_words: []const u32,
    ) anyerror!Ast.Node.Index {
        const extra_index = try context.addExtra(allocator, extra_words);
        return context.addNode(allocator, tag, header.keyword_token, .{
            .node_and_extra = .{ header.condition_node, extra_index },
        });
    }
};

fn validateBranches(body: Body, else_body: ?Body, else_capture: ?[]const u8) Error!void {
    if (else_capture != null and else_body == null) return error.UnexpectedElseCapture;
    try body.validate(false);
    if (else_body) |fallback| try fallback.validate(true);
}

fn emitConditionHeader(
    allocator: std.mem.Allocator,
    context: *AstContext,
    keyword: Token.Tag,
    condition: Expression,
    payload_capture: ?Capture,
) anyerror!ConditionHeader {
    const keyword_token = try context.token(allocator, keyword, null);
    _ = try context.token(allocator, .l_paren, null);
    const condition_node = try condition.emit(allocator, context);
    _ = try context.token(allocator, .r_paren, null);
    if (payload_capture) |capture| try emitCaptures(allocator, context, &.{capture});
    return .{ .keyword_token = keyword_token, .condition_node = condition_node };
}

fn emitElseHeader(
    allocator: std.mem.Allocator,
    context: *AstContext,
    else_capture: ?[]const u8,
) anyerror!void {
    _ = try context.token(allocator, .keyword_else, null);
    if (else_capture) |name| try emitCaptures(allocator, context, &.{.{ .name = name }});
}

fn emitCaptures(
    allocator: std.mem.Allocator,
    context: *AstContext,
    captures: []const Capture,
) anyerror!void {
    _ = try context.token(allocator, .pipe, null);
    for (captures, 0..) |capture, index| {
        if (index != 0) _ = try context.token(allocator, .comma, null);
        if (capture.by_pointer) _ = try context.token(allocator, .asterisk, null);
        _ = try context.token(allocator, .identifier, capture.name);
    }
    _ = try context.token(allocator, .pipe, null);
}
