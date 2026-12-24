//! An ordered, borrowed statement list enclosed in `{ ... }`.
//!
//! Used for function bodies and nested scopes; `Container` handles type members.
//! No allocator is stored and no deinit is needed on the description itself.
//! The supported statements are the `Block.Statement` variants defined below,
//! including control-flow statements (`if`, `for`, `inline for`, `while`,
//! `inline while`, `switch`), `comptime`, `defer`, `errdefer`, compound
//! assignments, labeled blocks, and labeled `break`/`continue`.
//!
//! ## Ownership and errors
//!
//! Descriptions borrow their strings and child descriptions until emission ends.
//! Emission copies spellings into an `AstContext` and allocates its nodes with the
//! supplied allocator. No description here needs its own `deinit`.
//!
//! Allocating emitters may leave partial syntax on failure; discard that output.
//! Spellings and semantic validity remain the caller's responsibility.
//!
//! ## Usage
//!
//! Import this struct with `const Block = @import("zast").Block;`.
//! Examples assume `AstContext = @import("zast").AstContext`, an `allocator`, and
//! `var context: AstContext = .{};` with node zero reserved as `.root`.
//! `AstContext` contains a complete example of finalizing and rendering it.
//!
//! ## Example
//!
//! ```zig
//! const statements = [_]Block.Statement{
//!     .{ .declaration = .{
//!         .name = "answer",
//!         .declaration = .{ .value = .{ .integer_literal = "42" } },
//!     } },
//!     .{ .return_value = .{ .identifier = "answer" } },
//! };
//! const body: Block = .{ .statements = &statements };
//! const body_node = try body.emit(allocator, &context);
//! // Attach body_node to a function declaration.
//! ```
//!
//! ## Expected output
//!
//! Formatted function body:
//!
//! ```zig
//! {
//!     const answer = 42;
//!     return answer;
//! }
//! ```

const std = @import("std");
const errors = @import("errors.zig");
const AstContext = @import("AstContext.zig");
const ChildNodes = @import("ChildNodes.zig");
const ControlFlow = @import("ControlFlow.zig");
const Declaration = @import("Declaration.zig");
const descriptor_check = @import("descriptor_check.zig");
const expr_mod = @import("Expression.zig");
const Expression = expr_mod.Expression;
const emitJump = expr_mod.emitJump;
/// Standard AST node and token definitions used by this emitter.
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const NodeIndex = Ast.Node.Index;
const NodeTag = Ast.Node.Tag;
const TokenTag = std.zig.Token.Tag;
/// This file is the component struct; descriptions own no allocations.
const Self = @This();

/// Compound assignment operator (`+=`, `-%=`, `|=`, etc.) for `Assignment`.
///
/// Variant names match `Expression.BinaryOperator` and map to
/// `std.zig.Ast.Node.Tag.assign_<name>` one-to-one.
pub const CompoundAssignOperator = enum {
    /// `target += value`.
    add,
    /// `target -= value`.
    sub,
    /// `target *= value`.
    mul,
    /// `target /= value`.
    div,
    /// `target %= value`.
    mod,
    /// `target +%= value` (wrapping addition).
    add_wrap,
    /// `target -%= value` (wrapping subtraction).
    sub_wrap,
    /// `target *%= value` (wrapping multiplication).
    mul_wrap,
    /// `target +|= value` (saturating addition).
    add_sat,
    /// `target -|= value` (saturating subtraction).
    sub_sat,
    /// `target *|= value` (saturating multiplication).
    mul_sat,
    /// `target &= value`.
    bit_and,
    /// `target |= value`.
    bit_or,
    /// `target ^= value`.
    bit_xor,
    /// `target <<= value`.
    shl,
    /// `target <<|= value` (saturating shift left).
    shl_sat,
    /// `target >>= value`.
    shr,

    fn tags(operator: CompoundAssignOperator) struct { TokenTag, NodeTag } {
        return switch (operator) {
            inline else => |tag| .{
                comptime @field(TokenTag, @tagName(expr_mod.binaryTokenTag(
                    @field(Expression.BinaryOperator, @tagName(tag)),
                )) ++ "_equal"),
                @field(NodeTag, "assign_" ++ @tagName(tag)),
            },
        };
    }
};

/// `target = value` or `target op= value`, shared by `Block.Statement.assignment`
/// and `ControlFlow.ContinueExpression`.
///
/// Zig checks that `target` is writable, or `_` to discard a plain assignment.
/// Destructuring assignments are not represented here.
pub const Assignment = struct {
    /// Optional compound operator (`+=`, `+%=`, etc.); `null` emits plain `=`.
    operator: ?CompoundAssignOperator = null,
    /// Writable expression, such as a local variable, field access, array
    /// index, pointer dereference, or unwrapped optional. Lower-precedence
    /// expressions (such as value `if`) and block/switch-leading targets are
    /// grouped automatically so `=` cannot reparse into the target.
    target: Expression,
    /// New value, which can include a call, `try`, or value `if` expression.
    value: Expression,

    /// Emit `target = value` or `target op= value` without a trailing `;` and return its node.
    ///
    /// ### Errors
    ///
    /// Uses the supplied allocator; allocation, context, and child validation
    /// errors propagate and may leave partial output.
    pub fn emit(
        self: Assignment,
        allocator: Allocator,
        context: *AstContext,
    ) errors.EmitError!NodeIndex {
        const out = context.emitter(allocator);
        const group = self.target.precedence().below(.bool_or) or
            expr_mod.startsWithBlockOrSwitch(self.target);
        const target = try expr_mod.emitGroupedIf(self.target, allocator, context, group);
        const tok_tag, const node_tag = if (self.operator) |compound|
            compound.tags()
        else
            .{ TokenTag.equal, NodeTag.assign };
        const op_tok = try out.token(tok_tag, null);
        const val = try self.value.emit(allocator, context);
        return out.addNode(node_tag, op_tok, .{ .node_and_node = .{ target, val } });
    }
};

/// Optional target label and payload expression for `Expression.@"break"`,
/// `Expression.@"continue"`, `Block.Statement.@"break"`, and `Block.Statement.@"continue"`.
pub const Jump = struct {
    /// Optional target block, loop, or switch label without leading `:`.
    label: ?[]const u8 = null,
    /// Optional break value or labeled-switch continue target expression.
    value: ?Expression = null,
};

/// Grammar context controlling semicolon termination for `Statement.emitWithMode`.
///
/// - `block_statement`: block bodies and `else` branches (`expectStatement`).
/// - `single_branch`: `defer`, `errdefer`, `comptime`, and unbraced `if`/`for`/`while`
///   bodies without `else` (only `.block` omits `;`; other expressions end with `;`).
/// - `unterminated`: unbraced `then`/loop bodies before `else` and `switch` prongs.
pub const StatementMode = enum { block_statement, single_branch, unterminated };

/// A borrowed statement description for a `Block`, not a container field.
///
/// Expressions, declarations, assignments, returns, `break`, and `continue`
/// end with `;`; nested blocks end with `}` without `;`; control-flow
/// statements (`if`, `for`, `while`) inherit termination from their final branch.
/// Child descriptions must remain valid until emission finishes and be acyclic.
pub const Statement = union(enum) {
    /// An expression used as a statement; Zig must permit its result to be ignored.
    expression: Expression,
    /// A named local `const`/`var`. Its initializer and annotation reuse `Declaration`.
    declaration: struct {
        /// Complete identifier spelling for the local binding.
        name: []const u8,
        /// Binding kind, optional type annotation, and required initializer.
        declaration: Declaration,
    },
    /// `target = value;` or `target op= value;`. Assignment is a statement, not a value expression.
    ///
    /// Zig checks that `target` is writable, or `_` to discard a plain assignment.
    /// Set `Assignment.operator` for compound assignments (`+=`, `+%=`, `|=`, etc.);
    /// destructuring assignments are not represented here.
    ///
    /// Example: `.{ .assignment = .{ .target = .{ .identifier = "count" },
    /// .value = .{ .integer_literal = "42" } } }` emits `count = 42;`.
    assignment: Assignment,
    /// `return expression;`, or `return;` when the payload is null.
    return_value: ?Expression,
    /// A borrowed nested statement block. It is not registered as a root member.
    block: *const Self,
    /// Statement conditional `if (cond) [|val|] then_body [else [|err|] else_body]`.
    @"if": ControlFlow.If,
    /// Loop `[inline] for (inputs...) |captures...| body [else else_body]`.
    @"for": ControlFlow.For,
    /// Loop `[inline] while (cond) [|val|] [: (cont)] body [else [|err|] else_body]`.
    @"while": ControlFlow.While,
    /// Statement `[label:] switch (cond) { prongs... }`.
    @"switch": ControlFlow.Switch,
    /// Compile-time statement `comptime { ... }` or `comptime expr;`.
    @"comptime": ControlFlow.Body,
    /// Scope-exit cleanup `defer { ... }` or `defer expr;` (block-level only).
    @"defer": ControlFlow.Body,
    /// Error-path cleanup `errdefer { ... }` or `errdefer expr;` (block-level only).
    @"errdefer": ControlFlow.Body,
    /// `break [:label] [value];` targeting an enclosing block, loop, or switch.
    @"break": Jump,
    /// `continue [:label] [value];` targeting an enclosing loop or labeled switch.
    @"continue": Jump,

    /// Emit this statement for `mode` and return its node index.
    ///
    /// Rejects statement kinds disallowed outside `.block_statement` with
    /// `error.InvalidBranchStatement` before writing syntax.
    pub fn emitWithMode(
        statement: Statement,
        allocator: Allocator,
        context: *AstContext,
        mode: StatementMode,
    ) errors.EmitError!Ast.Node.Index {
        const fast = descriptor_check.fast_sink;
        if (mode != .block_statement)
            try descriptor_check.branchStatement(.{ .statement = &statement }, false, fast);
        const out = context.emitter(allocator);
        const node = switch (statement) {
            .block => |body| return body.emit(allocator, context),
            .declaration => |binding| return binding.declaration.emitNode(
                allocator,
                context,
                binding.name,
                .private,
            ),
            inline .@"if", .@"for", .@"while", .@"switch" => |control| return ControlFlow.emit(
                control,
                allocator,
                context,
            ),
            inline .@"comptime", .@"defer", .@"errdefer" => |body, kind| {
                try descriptor_check.branchStatement(body, false, fast);
                const tok = try out.token(@field(TokenTag, "keyword_" ++ @tagName(kind)), null);
                const inner = try ControlFlow.emitBody(body, out, .single_branch);
                return out.addNode(@field(NodeTag, @tagName(kind)), tok, .{ .node = inner });
            },
            .expression => |expr| expr_blk: {
                const grouped = expr_mod.needsStatementGrouping(expr);
                const inner = try expr_mod.emitGroupedIf(expr, allocator, context, grouped);
                const omit_semi = mode == .unterminated or (!grouped and switch (mode) {
                    .block_statement => expr_mod.endsWithBlock(expr),
                    .single_branch => expr == .block,
                    .unterminated => unreachable,
                });
                if (omit_semi) return inner;
                break :expr_blk inner;
            },
            .assignment => |payload| try payload.emit(allocator, context),
            .return_value => |val| try emitJump(allocator, context, .@"return", null, val),
            inline .@"break", .@"continue" => |jmp, kind| try emitJump(
                allocator,
                context,
                @field(expr_mod.JumpKind, @tagName(kind)),
                jmp.label,
                jmp.value,
            ),
        };
        if (mode != .unterminated) try out.syntax(.semicolon);
        return node;
    }

    /// Append this statement in `.block_statement` mode and return its node.
    ///
    /// Performs no name resolution, return-type checks, or reachability checks.
    ///
    /// ### Errors
    ///
    /// Uses the supplied allocator. Allocation, context, and child validation
    /// errors propagate and may leave partial output.
    pub fn emit(
        self: Statement,
        allocator: Allocator,
        context: *AstContext,
    ) errors.EmitError!NodeIndex {
        return self.emitWithMode(allocator, context, .block_statement);
    }
};

/// Optional block label (`label: { ... }`) without trailing `:`.
label: ?[]const u8 = null,
/// Borrowed statements in source order, including nested child descriptions.
statements: []const Statement = &.{},

/// Emit optional `label:`, braces, and statements, returning a block node without registration.
///
/// The caller supplies the function prototype, enclosing statement list, or
/// expression slot and attaches this node there. A block is not a container
/// member or root declaration.
///
/// Zero through two statements use inline node slots; longer blocks reserve
/// a contiguous `extra_data` range before children can grow that buffer.
/// The last statement determines the AST's trailing-semicolon variant.
///
/// ### Errors
///
/// Uses the supplied allocator; allocation and child type errors propagate
/// and may leave partial output.
pub fn emit(body: Self, allocator: Allocator, context: *AstContext) errors.EmitError!NodeIndex {
    const out = context.emitter(allocator);
    var children = try ChildNodes.init(allocator, context, body.statements.len, 2);
    _ = try out.optLabel(body.label);
    const open = try out.token(.l_brace, null);
    for (body.statements) |stmt| {
        children.appendAssumeCapacity(context, try stmt.emit(allocator, context));
    }
    const semi = body.statements.len != 0 and
        context.tokens.items(.tag)[context.tokens.len - 1] == .semicolon;
    try out.syntax(.r_brace);
    const two: NodeTag = if (semi) .block_two_semicolon else .block_two;
    const multi: NodeTag = if (semi) .block_semicolon else .block;
    return children.finishDirect(out, open, two, multi);
}
